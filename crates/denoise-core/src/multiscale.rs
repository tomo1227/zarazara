//! Coarse-to-fine driver shared by every algorithm.
//!
//! Demosaiced high-ISO noise is spatially correlated: chroma blotches span many
//! pixels, out of reach of a small window at full resolution. The image is
//! therefore filtered from the coarsest level of a pyramid to the finest, and
//! each level inherits the correction found at the level below it.

use crate::{Error, Image, Settings, components, estimate_sigma, rgb};
use rayon::prelude::*;

/// Pyramid levels including full resolution.
const MAX_LEVELS: usize = 6;
/// Luma is filtered at the finest levels only, so broad shading is untouched.
const LUMA_LEVELS: usize = 3;
/// Largest chroma sigma accepted at a coarse level, relative to the finest one.
/// Keeps colorful texture in clean photos from being mistaken for noise.
const CHROMA_GROWTH: f32 = 4.0;
const BAND_ROWS: usize = 32;
const START: f32 = 0.05;
const END: f32 = 0.95;

/// Luma, blue and red difference, and alpha.
pub(super) type Sample = [f32; 4];

/// Filters one pyramid level.
pub(super) trait Kernel {
    /// Shortest image side the kernel accepts at a coarse level.
    const MIN_SIDE: usize = 4;
    /// Whether to measure noise in every direction. Demosaicing smooths noise
    /// most along diagonals, where the plain estimate looks.
    const DIRECTIONAL_NOISE: bool = false;

    /// Return `finish(index, original, filtered)` for every pixel.
    fn filter<S, T, F>(
        &self,
        input: &Input<'_, S>,
        scale: &Scale<'_>,
        finish: F,
    ) -> Result<Vec<T>, Error>
    where
        S: Fn(usize) -> Sample + Sync,
        T: Copy + Default + Send,
        F: Fn(usize, Sample, [f32; 3]) -> T + Sync;
}

/// One level, with the correction inherited from the next coarser one.
pub(super) struct Input<'a, S> {
    pub width: usize,
    pub height: usize,
    sample: S,
    coarse: Option<&'a Correction>,
}

impl<S: Fn(usize) -> Sample + Sync> Input<'_, S> {
    pub fn original(&self, i: usize) -> Sample {
        (self.sample)(i)
    }

    pub fn corrected(&self, i: usize) -> Sample {
        let mut p = self.original(i);
        if let Some(coarse) = self.coarse {
            let delta = coarse.at(i % self.width, i / self.width);
            for c in 0..3 {
                p[c] += delta[c];
            }
        }
        p
    }

    /// Run a kernel that sees `radius` pixels around each output pixel.
    /// Bands keep the corrected copy of the level small at full resolution.
    pub fn bands<T: Copy + Default + Send>(
        &self,
        radius: usize,
        kernel: impl Fn(&Band, &mut [[f32; 3]]) + Sync,
        finish: impl Fn(usize, Sample, [f32; 3]) -> T + Sync,
    ) -> Vec<T> {
        let (width, height) = (self.width, self.height);
        let mut output = vec![T::default(); width * height];
        output
            .par_chunks_mut(width * BAND_ROWS)
            .enumerate()
            .for_each(|(index, out)| {
                let first = index * BAND_ROWS;
                let rows = out.len() / width;
                let top = first.saturating_sub(radius);
                let bottom = (first + rows + radius).min(height);
                let band = Band {
                    width,
                    height,
                    first,
                    rows,
                    top,
                    samples: (top * width..bottom * width)
                        .map(|i| self.corrected(i))
                        .collect(),
                };
                let mut filtered = vec![[0.0; 3]; out.len()];
                kernel(&band, &mut filtered);
                for (offset, (out, filtered)) in out.iter_mut().zip(filtered).enumerate() {
                    let i = first * width + offset;
                    *out = finish(i, self.original(i), filtered);
                }
            });
        output
    }

    /// As [`Self::bands`], for kernels that compute pixels independently.
    pub fn pixels<T: Copy + Default + Send>(
        &self,
        radius: usize,
        kernel: impl Fn(&Band, usize, usize) -> [f32; 3] + Sync,
        finish: impl Fn(usize, Sample, [f32; 3]) -> T + Sync,
    ) -> Vec<T> {
        self.bands(
            radius,
            |band, out| {
                for (offset, out) in out.iter_mut().enumerate() {
                    *out = kernel(band, offset % band.width, band.first + offset / band.width);
                }
            },
            finish,
        )
    }
}

/// Corrected samples for the output rows `first..first + rows` and their margin.
pub(super) struct Band {
    pub width: usize,
    pub height: usize,
    pub first: usize,
    pub rows: usize,
    top: usize,
    samples: Vec<Sample>,
}

impl Band {
    pub fn at(&self, x: usize, y: usize) -> Sample {
        self.samples[(y - self.top) * self.width + x]
    }

    /// Pixels at most `radius` away, clipped to the image.
    pub fn window(
        &self,
        x: usize,
        y: usize,
        radius: usize,
    ) -> impl Iterator<Item = (usize, usize, Sample)> + '_ {
        let columns = x.saturating_sub(radius)..(x + radius + 1).min(self.width);
        (y.saturating_sub(radius)..(y + radius + 1).min(self.height))
            .flat_map(move |ny| columns.clone().map(move |nx| (nx, ny, self.at(nx, ny))))
    }
}

/// Noise and scope of the level being filtered.
pub(super) struct Scale<'a> {
    /// 0 is full resolution.
    pub level: usize,
    pub sigma: [f32; 3],
    /// Whether each component contributes to the result at this level.
    pub active: [bool; 3],
    /// Reports the fraction of this level already done.
    pub progress: &'a dyn Fn(f32),
}

struct Level {
    width: usize,
    height: usize,
    samples: Vec<Sample>,
}

struct Correction {
    width: usize,
    height: usize,
    values: Vec<[f32; 3]>,
}

impl Correction {
    /// Bilinear upsampling by two at fine pixel (`x`, `y`).
    fn at(&self, x: usize, y: usize) -> [f32; 3] {
        let neighbor = |v: usize, len: usize| {
            let near = v / 2;
            let far = if v.is_multiple_of(2) {
                near.saturating_sub(1)
            } else {
                (near + 1).min(len - 1)
            };
            (near, far)
        };
        let (x0, x1) = neighbor(x, self.width);
        let (y0, y1) = neighbor(y, self.height);
        let [a, b, c, d] =
            [(x0, y0), (x1, y0), (x0, y1), (x1, y1)].map(|(x, y)| self.values[y * self.width + x]);
        std::array::from_fn(|i| 0.5625 * a[i] + 0.1875 * (b[i] + c[i]) + 0.0625 * d[i])
    }
}

/// Halve the resolution with alpha-weighted averages.
fn downsample(width: usize, height: usize, sample: impl Fn(usize) -> Sample + Sync) -> Level {
    let (half_width, half_height) = (width.div_ceil(2), height.div_ceil(2));
    let samples = (0..half_width * half_height)
        .into_par_iter()
        .map(|i| {
            let (x, y) = (i % half_width * 2, i / half_width * 2);
            let mut sum = [0.0; 4];
            let mut count = 0.0;
            for ny in y..(y + 2).min(height) {
                for nx in x..(x + 2).min(width) {
                    let p = sample(ny * width + nx);
                    for c in 0..3 {
                        sum[c] += p[c] * p[3];
                    }
                    sum[3] += p[3];
                    count += 1.0;
                }
            }
            let alpha = sum[3];
            if alpha > 0.0 {
                [
                    sum[0] / alpha,
                    sum[1] / alpha,
                    sum[2] / alpha,
                    alpha / count,
                ]
            } else {
                [0.0; 4]
            }
        })
        .collect();
    Level {
        width: half_width,
        height: half_height,
        samples,
    }
}

/// Noise sigma per component: the strongest of the horizontal, vertical and
/// diagonal 2x2 Haar bands within a tile, then the median over tiles.
/// `None` if the image is too small or no sampled tile is opaque.
fn directional_sigma(
    width: usize,
    height: usize,
    sample: impl Fn(usize) -> Sample + Sync,
) -> Option<[f32; 3]> {
    const TILE: usize = 16;
    const BLOCKS: usize = TILE / 2;
    const MIN_TILES: usize = 4;
    const MAX_TILES: usize = 8192;
    let (columns, rows) = (width / TILE, height / TILE);
    if columns * rows < MIN_TILES {
        return None;
    }
    let tiles: Vec<[f32; 3]> = (0..columns * rows)
        .into_par_iter()
        .step_by((columns * rows).div_ceil(MAX_TILES))
        .filter_map(|tile| {
            let origin = tile / columns * TILE * width + tile % columns * TILE;
            let mut bands = [[[0.0_f32; BLOCKS * BLOCKS]; 3]; 3];
            for block in 0..BLOCKS * BLOCKS {
                let i = origin + block / BLOCKS * 2 * width + block % BLOCKS * 2;
                let pixels = [i, i + 1, i + width, i + width + 1].map(&sample);
                if pixels.iter().any(|p| p[3] != 1.0) {
                    return None;
                }
                for (c, bands) in bands.iter_mut().enumerate() {
                    for (band, value) in bands.iter_mut().zip(haar_details(pixels.map(|p| p[c]))) {
                        band[block] = value.abs();
                    }
                }
            }
            Some(bands.map(|bands| {
                bands
                    .map(|mut band| median(&mut band) / 0.674_489_8)
                    .into_iter()
                    .fold(0.0, f32::max)
            }))
        })
        .collect();
    if tiles.is_empty() {
        return None;
    }
    Some(std::array::from_fn(|c| {
        let mut values: Vec<f32> = tiles.iter().map(|tile| tile[c]).collect();
        median(&mut values)
    }))
}

/// Horizontal, vertical and diagonal details of an orthonormal 2x2 Haar block.
pub(super) fn haar_details([a, b, c, d]: [f32; 4]) -> [f32; 3] {
    [
        (a - b + c - d) * 0.5,
        (a + b - c - d) * 0.5,
        (a - b - c + d) * 0.5,
    ]
}

pub(super) fn median(values: &mut [f32]) -> f32 {
    let middle = values.len() / 2;
    *values.select_nth_unstable_by(middle, f32::total_cmp).1
}

/// Filter every level with `kernel` and blend by the strength settings.
/// `finest` is the noise sigma at full resolution.
pub(super) fn denoise<K: Kernel>(
    image: &Image,
    settings: &Settings,
    finest: [f32; 3],
    kernel: &K,
    progress: &dyn Fn(f32),
) -> Result<Image, Error> {
    let full = |i: usize| -> Sample {
        let [y, cb, cr] = components(image.pixels[i]);
        [y, cb, cr, image.pixels[i][3]]
    };
    let finest = (K::DIRECTIONAL_NOISE && settings.noise_sigma.is_none())
        .then(|| directional_sigma(image.width, image.height, full))
        .flatten()
        .unwrap_or(finest);
    let mut levels: Vec<Level> = Vec::new();
    let (mut width, mut height) = (image.width, image.height);
    while levels.len() + 1 < MAX_LEVELS && width.min(height).div_ceil(2) >= K::MIN_SIDE {
        let next = match levels.last() {
            Some(level) => downsample(width, height, |i| level.samples[i]),
            None => downsample(width, height, full),
        };
        (width, height) = (next.width, next.height);
        levels.push(next);
    }
    progress(START);

    let strength = [
        settings.luminance_strength,
        settings.chroma_strength,
        settings.chroma_strength,
    ];
    let active = |level: usize| {
        [
            strength[0] > 0.0 && level < LUMA_LEVELS,
            strength[1] > 0.0,
            strength[2] > 0.0,
        ]
    };
    let total = image.pixels.len() + levels.iter().map(|l| l.samples.len()).sum::<usize>();
    let mut done = 0;
    let report = |done: usize, size: usize, fraction: f32| {
        let fraction = (done as f32 + size as f32 * fraction) / total as f32;
        progress(START + (END - START) * fraction);
    };
    let chroma_limit = finest[0].max(finest[1]).max(finest[2]) * CHROMA_GROWTH;
    let mut coarse: Option<Correction> = None;
    while let Some(level) = levels.pop() {
        let index = levels.len() + 1;
        let size = level.samples.len();
        // White noise halves per level; use that where no opaque block exists.
        let white = 0.5_f32.powi(index as i32);
        let estimate = K::DIRECTIONAL_NOISE
            .then(|| directional_sigma(level.width, level.height, |i| level.samples[i]))
            .flatten()
            .or_else(|| estimate_sigma(level.width, level.height, 3, |i| level.samples[i]))
            .unwrap_or(finest.map(|sigma| sigma * white));
        let values = kernel.filter(
            &Input {
                width: level.width,
                height: level.height,
                sample: |i: usize| level.samples[i],
                coarse: coarse.as_ref(),
            },
            &Scale {
                level: index,
                sigma: [
                    estimate[0].min(finest[0]),
                    estimate[1].min(chroma_limit),
                    estimate[2].min(chroma_limit),
                ],
                active: active(index),
                progress: &|fraction| report(done, size, fraction),
            },
            |_, original, filtered| std::array::from_fn(|c| filtered[c] - original[c]),
        )?;
        done += size;
        report(done, 0, 0.0);
        coarse = Some(Correction {
            width: level.width,
            height: level.height,
            values,
        });
    }

    let pixels = kernel.filter(
        &Input {
            width: image.width,
            height: image.height,
            sample: full,
            coarse: coarse.as_ref(),
        },
        &Scale {
            level: 0,
            sigma: finest,
            active: active(0),
            progress: &|fraction| report(done, image.pixels.len(), fraction),
        },
        |i, original, filtered| {
            if original[3] == 0.0 {
                return image.pixels[i];
            }
            let result =
                std::array::from_fn(|c| original[c] + (filtered[c] - original[c]) * strength[c]);
            rgb(result, original[3])
        },
    )?;
    progress(END);
    Ok(Image {
        width: image.width,
        height: image.height,
        pixels,
    })
}
