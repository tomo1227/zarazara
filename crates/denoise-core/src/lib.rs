//! CPU-based denoising of display-referred RGB images, and of Bayer mosaics
//! with a network evaluated by the caller.

use protect::Restoration;
use rayon::prelude::*;
use std::borrow::Cow;
use std::fmt;

mod bayer;
mod bilateral;
mod bm3d;
mod median;
mod multiscale;
mod network;
mod non_local_means;
mod protect;
mod sharpen;
mod total_variation;
mod wavelet;

pub use bayer::{Bayer, MAP_TILE_SIDE, MapNetwork, denoise_bayer};
pub use network::{NetworkFn, NoiseInput, TILE_MARGIN, TILE_SIDE};
pub use sharpen::sharpen;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Algorithm {
    Bilateral,
    Median,
    NonLocalMeans,
    Wavelet,
    Bm3d,
    TotalVariation,
}
#[derive(Clone, Copy, Debug)]
pub struct Settings {
    pub algorithm: Algorithm,
    pub luminance_strength: f32,
    pub chroma_strength: f32,
    pub detail_preservation: f32,
    /// Standard deviation in normalized image values; `None` estimates it from the image.
    /// A manual value applies to each component at full resolution; median ignores it.
    pub noise_sigma: Option<f32>,
    /// Whether to return to edges what denoising removed from them.
    pub protect_edges: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            algorithm: Algorithm::Bilateral,
            luminance_strength: 0.8,
            chroma_strength: 0.9,
            detail_preservation: 0.7,
            noise_sigma: None,
            protect_edges: false,
        }
    }
}

#[derive(Debug)]
pub struct Error(pub Cow<'static, str>);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

/// RGBA pixels in display-referred, normalized RGB. Alpha is never filtered.
#[derive(Clone, Debug)]
pub struct Image {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<[f32; 4]>,
}

fn components(pixel: [f32; 4]) -> [f32; 3] {
    let [r, g, b, _] = pixel;
    let y = 0.299 * r + 0.587 * g + 0.114 * b;
    [y, b - y, r - y]
}

fn rgb([y, cb, cr]: [f32; 3], alpha: f32) -> [f32; 4] {
    let r = y + cr;
    let b = y + cb;
    let g = (y - 0.299 * r - 0.114 * b) / 0.587;
    [
        r.clamp(0.0, 1.0),
        g.clamp(0.0, 1.0),
        b.clamp(0.0, 1.0),
        alpha,
    ]
}

fn validate(image: &Image, settings: &Settings) -> Result<(), Error> {
    if image.width == 0
        || image.height == 0
        || image.width.checked_mul(image.height) != Some(image.pixels.len())
    {
        return Err(Error("invalid image dimensions or pixel count".into()));
    }
    if image
        .pixels
        .iter()
        .flatten()
        .any(|v| !v.is_finite() || !(0.0..=1.0).contains(v))
    {
        return Err(Error("pixels must be finite and in the range 0..=1".into()));
    }
    for v in [
        settings.luminance_strength,
        settings.chroma_strength,
        settings.detail_preservation,
    ] {
        if !v.is_finite() || !(0.0..=1.0).contains(&v) {
            return Err(Error(
                "strength and detail values must be finite and in the range 0..=1".into(),
            ));
        }
    }
    if settings
        .noise_sigma
        .is_some_and(|v| !v.is_finite() || !(0.0..=1.0).contains(&v))
    {
        return Err(Error(
            "noise sigma must be finite and in the range 0..=1".into(),
        ));
    }
    Ok(())
}

/// Estimate luma noise using the median absolute 2x2 Haar HH coefficient.
/// A bounded, deterministic reservoir samples opaque blocks across the entire image.
/// Textured, compressed, or clipped images may produce a biased estimate.
pub fn estimate_noise(image: &Image) -> Result<f32, Error> {
    validate(image, &Settings::default())?;
    Ok(estimate_noise_components(image, 1)?[0])
}

fn estimate_noise_components(image: &Image, channels: usize) -> Result<[f32; 3], Error> {
    estimate_sigma(image.width, image.height, channels, |i| {
        let [y, cb, cr] = components(image.pixels[i]);
        [y, cb, cr, image.pixels[i][3]]
    })
    .ok_or_else(|| {
        Error("noise estimation requires at least one opaque 2x2 block; specify noise sigma".into())
    })
}

/// `sample_at` returns three components and alpha. `None` if no 2x2 block is opaque.
fn estimate_sigma(
    width: usize,
    height: usize,
    channels: usize,
    sample_at: impl Fn(usize) -> [f32; 4],
) -> Option<[f32; 3]> {
    const MAX_SAMPLES: usize = 262_144;
    let mut samples = Vec::new();
    let mut seen = 0_u64;
    let mut random = 0x9e37_79b9_7f4a_7c15_u64;
    for y in (0..height.saturating_sub(1)).step_by(2) {
        for x in (0..width.saturating_sub(1)).step_by(2) {
            let i = y * width + x;
            let indices = [i, i + 1, i + width, i + width + 1];
            let block = indices.map(&sample_at);
            if block.iter().all(|p| p[3] == 1.0) {
                seen += 1;
                let slot = if samples.len() < MAX_SAMPLES {
                    samples.len()
                } else {
                    random ^= random >> 12;
                    random ^= random << 25;
                    random ^= random >> 27;
                    (random.wrapping_mul(2_685_821_657_736_338_717) % seen) as usize
                };
                if slot >= MAX_SAMPLES {
                    continue;
                }
                let [a, b, c, d] = block;
                let mut sample = [0.0; 3];
                for channel in 0..channels {
                    sample[channel] =
                        ((a[channel] - b[channel] - c[channel] + d[channel]) * 0.5).abs();
                }
                if slot == samples.len() {
                    samples.push(sample);
                } else {
                    samples[slot] = sample;
                }
            }
        }
    }
    if samples.is_empty() {
        return None;
    }
    let middle = samples.len() / 2;
    let mut sigma = [0.0; 3];
    for channel in 0..channels {
        samples.select_nth_unstable_by(middle, |a, b| a[channel].total_cmp(&b[channel]));
        sigma[channel] = (samples[middle][channel] / 0.674_489_8).clamp(0.0, 1.0);
    }
    Some(sigma)
}

/// Denoises with `run`, and protects edges if the settings say so.
fn protected(
    image: &Image,
    settings: &Settings,
    restoration: Restoration,
    run: impl Fn(&Settings) -> Result<Image, Error>,
) -> Result<Image, Error> {
    if !settings.protect_edges || settings.luminance_strength == 0.0 {
        return run(settings);
    }
    // The edges are found in the fully denoised photo, so that is mixed with
    // the original only afterwards. Components without strength stay as is.
    let mut result = run(&Settings {
        luminance_strength: 1.0,
        chroma_strength: settings.chroma_strength.ceil(),
        ..*settings
    })?;
    let changes = restoration.changes(&result, image);
    let strength = [
        settings.luminance_strength,
        settings.chroma_strength,
        settings.chroma_strength,
    ];
    result
        .pixels
        .par_iter_mut()
        .zip(&image.pixels)
        .zip(changes)
        .for_each(|((pixel, original), change)| {
            if original[3] == 0.0 {
                return;
            }
            let before = components(*original);
            let mut after = components(*pixel);
            after[0] += change;
            let mixed = std::array::from_fn(|c| before[c] + (after[c] - before[c]) * strength[c]);
            *pixel = rgb(mixed, original[3]);
        });
    Ok(result)
}

/// Denoise a single image deterministically using a CPU spatial filter.
pub fn denoise(image: &Image, settings: &Settings) -> Result<Image, Error> {
    denoise_with_progress(image, settings, &|_| {})
}

/// As [`denoise`], but reports progress as a fraction in `0.0..=1.0` through
/// `progress`. The callback may be invoked from any thread and must not call
/// back into the denoiser. Reporting is coarse: preparing, filtering rows or
/// passes, and finishing.
pub fn denoise_with_progress(
    image: &Image,
    settings: &Settings,
    progress: &dyn Fn(f32),
) -> Result<Image, Error> {
    validate(image, settings)?;
    if settings.luminance_strength == 0.0 && settings.chroma_strength == 0.0 {
        return Ok(image.clone());
    }
    let detail_preservation = settings.detail_preservation;
    if settings.algorithm == Algorithm::Median {
        // Only coarse levels use the estimate; without one they are left alone.
        let sigma = estimate_noise_components(image, 3).unwrap_or_default();
        return protected(image, settings, Restoration::FULL, |settings| {
            multiscale::denoise(image, settings, sigma, &median::Median, progress)
        });
    }
    let sigma = match settings.noise_sigma {
        Some(sigma) => [sigma; 3],
        None => estimate_noise_components(image, 3)?,
    };
    if let Algorithm::Wavelet | Algorithm::Bm3d | Algorithm::TotalVariation = settings.algorithm {
        if image.pixels.iter().any(|pixel| pixel[3] != 1.0) {
            return Err(Error("this algorithm requires an opaque image".into()));
        }
        if sigma == [0.0; 3] {
            return Ok(image.clone());
        }
    }
    let restoration = match settings.algorithm {
        Algorithm::Bm3d => Restoration::PARTIAL,
        _ => Restoration::FULL,
    };
    protected(image, settings, restoration, |settings| {
        match settings.algorithm {
            Algorithm::Median => unreachable!("handled above"),
            Algorithm::Bilateral => {
                let kernel = bilateral::Bilateral {
                    detail_preservation,
                };
                multiscale::denoise(image, settings, sigma, &kernel, progress)
            }
            Algorithm::NonLocalMeans => {
                let kernel = non_local_means::NonLocalMeans {
                    detail_preservation,
                };
                multiscale::denoise(image, settings, sigma, &kernel, progress)
            }
            Algorithm::Wavelet => {
                let kernel = wavelet::Wavelet {
                    detail_preservation,
                };
                multiscale::denoise(image, settings, sigma, &kernel, progress)
            }
            Algorithm::Bm3d => {
                if image.width < 8 || image.height < 8 {
                    return Err(Error(
                        "BM3D requires an image at least 8 by 8 pixels".into(),
                    ));
                }
                let kernel = bm3d::Bm3d {
                    detail_preservation,
                };
                multiscale::denoise(image, settings, sigma, &kernel, progress)
            }
            Algorithm::TotalVariation => {
                let kernel = total_variation::TotalVariation {
                    detail_preservation,
                };
                multiscale::denoise(image, settings, sigma, &kernel, progress)
            }
        }
    })
}

/// Denoise with a neural network evaluated by the caller, for example on a GPU.
/// `settings.algorithm` is ignored, and a blind network also ignores
/// `settings.detail_preservation`.
pub fn denoise_with_network(
    image: &Image,
    settings: &Settings,
    infer: NetworkFn<'_>,
    noise_input: NoiseInput,
    progress: &dyn Fn(f32),
) -> Result<Image, Error> {
    validate(image, settings)?;
    if settings.luminance_strength == 0.0 && settings.chroma_strength == 0.0 {
        return Ok(image.clone());
    }
    if image.pixels.iter().any(|pixel| pixel[3] != 1.0) {
        return Err(Error("this algorithm requires an opaque image".into()));
    }
    let sigma = match settings.noise_sigma {
        Some(sigma) => [sigma; 3],
        None => estimate_noise_components(image, 3)?,
    };
    if sigma == [0.0; 3] {
        return Ok(image.clone());
    }
    let kernel = network::Network {
        infer,
        noise_input,
        detail_preservation: settings.detail_preservation,
    };
    protected(image, settings, Restoration::PARTIAL, |settings| {
        multiscale::denoise(image, settings, sigma, &kernel, progress)
    })
}
