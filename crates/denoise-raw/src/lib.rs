//! RAW decoding through LibRaw.

mod dng;
mod linear;

pub use dng::to_dng;
pub use linear::becomes_linear;

use rayon::prelude::*;
use std::error::Error;
use std::path::Path;

/// Experimental same-CFA-phase filter. Sigma, when supplied, is expressed in
/// 16-bit sensor code values divided by 65535, not in rendered RGB values.
#[derive(Clone, Copy)]
pub struct RawDenoise {
    pub strength: f32,
    pub noise_sigma: Option<f32>,
}

pub struct DecodedRaw {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<[u16; 3]>,
}

pub fn decode(path: &Path) -> Result<DecodedRaw, Box<dyn Error>> {
    decode_with_raw_denoise(path, None)
}

pub fn decode_with_raw_denoise(
    path: &Path,
    settings: Option<RawDenoise>,
) -> Result<DecodedRaw, Box<dyn Error>> {
    // LibRaw retains a pointer to the input buffer until the RAW handle is closed.
    let bytes = std::fs::read(path)?;
    let mut raw = rsraw::RawImage::open(&bytes)?;
    raw.set_use_camera_wb(true);
    raw.unpack()?;
    if let Some(settings) = settings {
        filter_unpacked(&mut raw, settings)?;
    }
    let image = raw.process::<{ rsraw::BIT_DEPTH_16 }>()?;
    if image.image_format() != rsraw::ImageFormat::Bitmap
        || image.colors() != 3
        || image.bits() != 16
    {
        return Err("unsupported LibRaw output pixel format".into());
    }
    let width = image.width();
    let height = image.height();
    let expected = (width as usize)
        .checked_mul(height as usize)
        .and_then(|n| n.checked_mul(3))
        .ok_or("RAW dimensions overflow")?;
    if image.len() != expected {
        return Err("invalid LibRaw output dimensions".into());
    }
    let pixels = image.as_chunks::<3>().0.to_vec();
    drop(image);
    drop(raw);
    drop(bytes);
    Ok(DecodedRaw {
        width,
        height,
        pixels,
    })
}

fn filter_unpacked(raw: &mut rsraw::RawImage, settings: RawDenoise) -> Result<(), Box<dyn Error>> {
    if !settings.strength.is_finite()
        || !(0.0..=1.0).contains(&settings.strength)
        || settings
            .noise_sigma
            .is_some_and(|v| !v.is_finite() || !(0.0..=1.0).contains(&v))
    {
        return Err("RAW strength and noise sigma must be finite values between 0 and 1".into());
    }
    if settings.strength == 0.0 || settings.noise_sigma == Some(0.0) {
        return Ok(());
    }

    let data = raw.as_mut();
    let sizes = data.rawdata.sizes;
    let filters = data.rawdata.iparams.filters;
    let period = if filters == 9 {
        if data
            .rawdata
            .iparams
            .xtrans_abs
            .iter()
            .flatten()
            .any(|&v| !(0..=2).contains(&v))
        {
            return Err("unsupported X-Trans CFA pattern".into());
        }
        let mut counts = [0; 3];
        for &color in data.rawdata.iparams.xtrans_abs.iter().flatten() {
            counts[color as usize] += 1;
        }
        if counts != [8, 20, 8] {
            return Err("unsupported X-Trans CFA pattern".into());
        }
        6_usize
    } else if filters > 1000 {
        let color = |y: usize, x: usize| (filters >> ((((y * 2) & 14) + (x & 1)) * 2)) & 3;
        if (0..8).any(|y| (0..2).any(|x| color(y, x) != color(y % 2, x))) {
            return Err("unsupported non-Bayer CFA pattern".into());
        }
        let mut colors = [color(0, 0), color(0, 1), color(1, 0), color(1, 1)];
        if !((colors[0] == 0 && colors[3] == 2)
            || (colors[0] == 2 && colors[3] == 0)
            || (colors[1] == 0 && colors[2] == 2)
            || (colors[1] == 2 && colors[2] == 0))
        {
            return Err("unsupported non-Bayer CFA pattern".into());
        }
        colors.sort_unstable();
        if colors != [0, 1, 1, 2] && colors != [0, 1, 2, 3] {
            return Err("unsupported non-Bayer CFA pattern".into());
        }
        2
    } else {
        return Err("RAW denoising requires a Bayer or X-Trans mosaic".into());
    };
    if data.rawdata.ioparams.fuji_width != 0 {
        return Err("rotated Fuji sensor geometry is not supported for RAW denoising".into());
    }
    if !data.rawdata.ph1_cblack.is_null() || !data.rawdata.ph1_rblack.is_null() {
        return Err("RAW denoising does not support row or column black-level corrections".into());
    }
    let black_h = data.rawdata.color.cblack[4] as usize;
    let black_w = data.rawdata.color.cblack[5] as usize;
    if (black_h == 0) != (black_w == 0)
        || (black_h != 0 && (period % black_h != 0 || period % black_w != 0))
    {
        return Err("unsupported spatial black-level pattern for RAW denoising".into());
    }
    let width = sizes.width as usize;
    let height = sizes.height as usize;
    let left = sizes.left_margin as usize;
    let top = sizes.top_margin as usize;
    let pitch = sizes.raw_pitch as usize;
    let raw_height = sizes.raw_height as usize;
    if data.rawdata.raw_image.is_null()
        || !pitch.is_multiple_of(2)
        || width == 0
        || height == 0
        || left
            .checked_add(width)
            .is_none_or(|v| v > sizes.raw_width as usize)
        || top.checked_add(height).is_none_or(|v| v > raw_height)
        || pitch / 2 < sizes.raw_width as usize
        || data.rawdata.color.maximum == 0
        || data.rawdata.color.maximum > u16::MAX as u32
    {
        return Err("unsupported RAW buffer, dimensions, or white level".into());
    }
    let len = (pitch / 2)
        .checked_mul(raw_height)
        .filter(|&n| n <= isize::MAX as usize / 2)
        .ok_or("RAW buffer size overflow")?;
    // LibRaw owns this writable unpacked buffer until its handle is dropped.
    let buffer = unsafe { std::slice::from_raw_parts_mut(data.rawdata.raw_image, len) };
    let stride = pitch / 2;
    let count = width.checked_mul(height).ok_or("RAW image size overflow")?;
    let mut source = Vec::with_capacity(count);
    for row in 0..height {
        let start = (top + row) * stride + left;
        source.extend_from_slice(&buffer[start..start + width]);
    }
    let sigma = match settings.noise_sigma {
        Some(sigma) => f64::from(sigma) * 65535.0,
        None => estimate_mosaic_noise(&source, width, period, data.rawdata.color.maximum as u16)?,
    };
    if sigma == 0.0 {
        return Ok(());
    }
    let filtered = filter_mosaic(
        &source,
        width,
        height,
        period,
        data.rawdata.color.maximum as u16,
        settings,
        sigma,
    );
    for (row, values) in filtered.chunks_exact(width).enumerate() {
        let start = (top + row) * stride + left;
        buffer[start..start + width].copy_from_slice(values);
    }
    Ok(())
}

fn estimate_mosaic_noise(
    source: &[u16],
    width: usize,
    period: usize,
    white: u16,
) -> Result<f64, Box<dyn Error>> {
    let step = source.len().div_ceil(262_144).max(1);
    let mut differences = Vec::new();
    let mut random = 0x9e37_79b9_7f4a_7c15_u64;
    for (chunk, values) in source.chunks(step).enumerate() {
        random ^= random >> 12;
        random ^= random << 25;
        random ^= random >> 27;
        let offset =
            (random.wrapping_mul(2_685_821_657_736_338_717) % values.len() as u64) as usize;
        let i = chunk * step + offset;
        let x = i % width;
        if x + period >= width {
            continue;
        }
        let a = source[i];
        let b = source[i + period];
        if a == 0 || b == 0 || a >= white || b >= white {
            continue;
        }
        differences.push(a.abs_diff(b));
    }
    if differences.len() < 64 {
        return Err("RAW noise estimation requires at least 64 valid same-phase pixel pairs; specify --raw-noise-sigma".into());
    }
    let middle = differences.len() / 2;
    differences.select_nth_unstable(middle);
    Ok(f64::from(differences[middle]) / 0.953_872_552_4)
}

fn filter_mosaic(
    source: &[u16],
    width: usize,
    height: usize,
    period: usize,
    white: u16,
    settings: RawDenoise,
    sigma: f64,
) -> Vec<u16> {
    let mut filtered = vec![0_u16; source.len()];
    filtered
        .par_chunks_mut(width)
        .enumerate()
        .for_each(|(y, row)| {
            for (x, pixel) in row.iter_mut().enumerate() {
                let original = source[y * width + x];
                if original >= white {
                    *pixel = original;
                    continue;
                }
                let mut sum = f64::from(original);
                let mut weights = 1.0_f64;
                for dy in [-1_isize, 0, 1] {
                    for dx in [-1_isize, 0, 1] {
                        if dx == 0 && dy == 0 {
                            continue;
                        }
                        let Some(nx) = x
                            .checked_add_signed(dx * period as isize)
                            .filter(|&v| v < width)
                        else {
                            continue;
                        };
                        let Some(ny) = y
                            .checked_add_signed(dy * period as isize)
                            .filter(|&v| v < height)
                        else {
                            continue;
                        };
                        let neighbor = source[ny * width + nx];
                        if neighbor >= white {
                            continue;
                        }
                        let difference = f64::from(neighbor) - f64::from(original);
                        let spatial = if dx == 0 || dy == 0 {
                            0.606_530_67
                        } else {
                            0.367_879_45
                        };
                        let weight =
                            spatial * (-difference * difference / (8.0 * sigma * sigma)).exp();
                        sum += f64::from(neighbor) * weight;
                        weights += weight;
                    }
                }
                *pixel = (f64::from(original)
                    + f64::from(settings.strength) * (sum / weights - f64::from(original)))
                .round()
                .clamp(0.0, f64::from(u16::MAX)) as u16;
            }
        });
    filtered
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filtering_respects_cfa_phase_and_reduces_flat_field_noise() {
        for period in [2, 6] {
            let width = 48;
            let height = 48;
            let expected: Vec<u16> = (0..width * height)
                .map(|i| 3000 + ((i / width % period) * period + i % width % period) as u16 * 200)
                .collect();
            let mut input: Vec<u16> = expected
                .iter()
                .enumerate()
                .map(|(i, &v)| {
                    (i32::from(v)
                        + if (i / period + i / width / period) % 2 == 0 {
                            100
                        } else {
                            -100
                        }) as u16
                })
                .collect();
            input[0] = 16000;
            let output = filter_mosaic(
                &input,
                width,
                height,
                period,
                16000,
                RawDenoise {
                    strength: 1.0,
                    noise_sigma: Some(200.0 / 65535.0),
                },
                200.0,
            );
            assert_eq!(output[0], 16000);
            let error = |pixels: &[u16]| -> u64 {
                pixels
                    .iter()
                    .zip(&expected)
                    .skip(1)
                    .map(|(&actual, &reference)| {
                        i64::from(actual).abs_diff(i64::from(reference)).pow(2)
                    })
                    .sum()
            };
            assert!(error(&output) < error(&input));
        }
    }

    #[test]
    fn tiny_positive_sigma_does_not_corrupt_identical_samples() {
        let input = vec![3000; 100];
        let output = filter_mosaic(
            &input,
            10,
            10,
            2,
            16000,
            RawDenoise {
                strength: 1.0,
                noise_sigma: Some(f32::from_bits(1)),
            },
            f64::from(f32::from_bits(1)) * 65535.0,
        );
        assert_eq!(input, output);
    }

    #[test]
    fn raw_filter_preserves_high_contrast_edges() {
        let width = 32;
        let input: Vec<u16> = (0..width * width)
            .map(|i| if i % width < width / 2 { 1000 } else { 8000 })
            .collect();
        let output = filter_mosaic(
            &input,
            width,
            width,
            2,
            16000,
            RawDenoise {
                strength: 1.0,
                noise_sigma: Some(100.0 / 65535.0),
            },
            100.0,
        );
        assert_eq!(input, output);
    }

    #[test]
    fn raw_noise_estimation_uses_same_phase_and_requires_enough_samples() {
        let width = 32;
        let input: Vec<u16> = (0..width * width)
            .map(|i| {
                let phase_level = 1000 + ((i % width) % 2) * 4000 + ((i / width) % 2) * 2000;
                let noise = if (i % width) / 2 % 2 == 0 { 0 } else { 200 };
                (phase_level + noise) as u16
            })
            .collect();
        let sigma = estimate_mosaic_noise(&input, width, 2, 16000).unwrap();
        assert!((200.0..220.0).contains(&sigma));
        assert!(estimate_mosaic_noise(&input[..16], 4, 2, 16000).is_err());
    }

    #[test]
    fn raw_noise_sampling_does_not_lock_to_one_column_phase() {
        let width = 1024;
        let height = 2048;
        let mut seed = 41_u32;
        let input: Vec<u16> = (0..width * height)
            .map(|i| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let noise = if i % width % 8 <= 2 && i % 2 == 0 {
                    0
                } else {
                    (seed >> 23) as i32 - 256
                };
                (8000 + noise) as u16
            })
            .collect();
        let sigma = estimate_mosaic_noise(&input, width, 2, 16000).unwrap();
        assert!((50.0..400.0).contains(&sigma), "sigma={sigma}");
        assert_eq!(
            sigma,
            estimate_mosaic_noise(&input, width, 2, 16000).unwrap()
        );
    }
}
