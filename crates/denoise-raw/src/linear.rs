//! Interpolation of X-Trans photos to three linear colors in every pixel.

use rayon::prelude::*;
use rsraw::RawImage;
use std::error::Error;
use std::ops::Range;

/// The filter pattern value of LibRaw for X-Trans sensors.
pub const XTRANS: u32 = 9;

/// Whether [`crate::to_dng`] makes a linear DNG file of a RAW file.
pub fn becomes_linear(bytes: &[u8]) -> bool {
    denoise_dng::is_linear(bytes)
        || RawImage::open(bytes).is_ok_and(|raw| raw.as_ref().idata.filters == XTRANS)
}

pub struct Interpolated {
    /// Not white-balanced, and up to 65535 in every color.
    pub pixels: Vec<[u16; 3]>,
    pub black: u32,
}

/// Rows of an X-Trans photo that are interpolated at once, and more in the last
/// band, as LibRaw rejects less than 512. Both are multiples of the height of
/// the pattern.
const BAND_HEIGHT: usize = 768;
/// What a band needs of its neighbors to look the same as without bands.
const BAND_MARGIN: usize = 36;

/// Interpolates the contents of an X-Trans file, which has `height` rows.
/// `balance` are the multipliers of the colors that make gray neutral.
pub fn interpolate(
    bytes: &[u8],
    height: usize,
    balance: [f32; 3],
) -> Result<Interpolated, Box<dyn Error>> {
    // LibRaw only uses one thread, which takes a while.
    let count = (height / BAND_HEIGHT).max(1);
    let bands = (0..count)
        .into_par_iter()
        .map(|index| {
            let top = index * BAND_HEIGHT;
            let end = if index + 1 < count {
                top + BAND_HEIGHT
            } else {
                height
            };
            interpolate_band(bytes, top..end, balance).map_err(|error| error.to_string())
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Interpolated {
        black: bands.first().ok_or("invalid RAW dimensions")?.black,
        pixels: bands.into_iter().flat_map(|band| band.pixels).collect(),
    })
}

fn interpolate_band(
    bytes: &[u8],
    rows: Range<usize>,
    balance: [f32; 3],
) -> Result<Interpolated, Box<dyn Error>> {
    let mut raw = RawImage::open(bytes)?;
    raw.unpack()?;
    let data = raw.as_mut();
    let (color, sizes) = (&data.rawdata.color, data.rawdata.sizes);
    let pattern = data.rawdata.iparams.xtrans;
    let (width, height) = (sizes.width as usize, sizes.height as usize);
    let (left, top) = (sizes.left_margin as usize, sizes.top_margin as usize);
    let stride = sizes.raw_pitch as usize / 2;
    let black_size = (color.cblack[4] as usize, color.cblack[5] as usize);
    if pattern.iter().flatten().any(|v| !(0..=2).contains(v))
        || (black_size.0 == 0) != (black_size.1 == 0)
        || black_size.0 * black_size.1 > color.cblack.len() - 6
    {
        return Err("unsupported X-Trans pattern".into());
    }
    let black_at = |y: usize, x: usize| {
        let local = if black_size.0 > 0 {
            color.cblack[6 + y % black_size.0 * black_size.1 + x % black_size.1]
        } else {
            0
        };
        color.black + color.cblack[pattern[y % 6][x % 6] as usize] + local
    };
    let blacks = || (0..height.min(48)).flat_map(|y| (0..width.min(48)).map(move |x| (y, x)));
    let lowest = blacks().map(|(y, x)| black_at(y, x)).min().unwrap_or(0);
    let white = color.maximum;
    if white > u32::from(u16::MAX) || blacks().any(|(y, x)| black_at(y, x) >= white) {
        return Err("unsupported black or white level".into());
    }

    // LibRaw cuts off what is below black, which would brighten dark areas
    // once the noise is averaged. So the black level stays in the values.
    // It owns this buffer until its handle is dropped.
    let values = unsafe {
        std::slice::from_raw_parts_mut(data.rawdata.raw_image, stride * sizes.raw_height as usize)
    };
    for (y, row) in values
        .chunks_exact_mut(stride)
        .skip(top)
        .take(height)
        .enumerate()
    {
        for (x, value) in row[left..left + width].iter_mut().enumerate() {
            *value = (u32::from(*value) + lowest).saturating_sub(black_at(y, x)) as u16;
        }
    }

    let start = rows.start.saturating_sub(BAND_MARGIN);
    let end = height.min(rows.end + BAND_MARGIN);

    // The interpolation works best on balanced colors. Multipliers up to 1
    // keep the highlights.
    let strongest = balance.iter().copied().fold(f32::MIN, f32::max);
    let balance = balance.map(|v| v / strongest);
    let params = &mut data.params;
    params.cropbox = [0, start as u32, width as u32, (end - start) as u32];
    params.user_black = 0;
    params.user_cblack = [0; 4];
    params.user_sat = white as i32;
    params.adjust_maximum_thr = 0.0;
    params.user_mul = [balance[0], balance[1], balance[2], balance[1]];
    params.use_camera_wb = 0;
    params.use_auto_wb = 0;
    params.highlight = 1;
    params.output_color = 0;
    params.gamm[0] = 1.0;
    params.gamm[1] = 1.0;
    params.no_auto_bright = 1;
    params.user_flip = 0;
    let image = raw.process::<{ rsraw::BIT_DEPTH_16 }>()?;
    if image.colors() != 3
        || (image.width() as usize, image.height() as usize) != (width, end - start)
        || image.len() != width * (end - start) * 3
    {
        return Err("invalid LibRaw output".into());
    }
    let band = (rows.start - start) * width..(rows.end - start) * width;
    let pixels = image.as_chunks::<3>().0[band]
        .iter()
        .map(|pixel| [0, 1, 2].map(|i| (f32::from(pixel[i]) / balance[i]).round() as u16))
        .collect();
    let black = (f64::from(lowest) / f64::from(white) * 65535.0).round() as u32;
    Ok(Interpolated { pixels, black })
}
