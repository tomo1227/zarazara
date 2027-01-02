//! Blind denoising of Bayer mosaics before demosaicing, after "YOND: Practical
//! Blind Raw Image Denoising Free from Camera-Specific Data Dependency"
//! (Feng et al., TPAMI 2026, arXiv:2506.03645).
//!
//! Written from the equations in the paper: the authors publish the network,
//! but only an obfuscated build of the noise estimation and the transform.
//!
//! The noise estimate also serves networks that take a map of the noise, such
//! as "Learned Nonlocal Feature Matching and Filtering for RAW Image
//! Denoising" (Sánchez-Beeckman and Buades, 2026, arXiv:2604.17453).

use crate::Error;
use crate::network::{NetworkFn, TILE_SIDE};
use crate::protect::{ProtectionMap, RELIEF};
use rayon::prelude::*;

/// Context around the part of a tile that is kept.
const MARGIN: usize = 64;
/// Side of the tiles handed to a [`MapNetwork`]. Small, since the nonlocal
/// network needs hundreds of values per cell.
pub const MAP_TILE_SIDE: usize = 256;
/// Leaves seams of about a thousandth of the noise.
const MAP_MARGIN: usize = 32;
/// Smallest mosaic side: the noise estimate needs room for its windows.
const MIN_SIDE: usize = 128;
/// Windows of the noise estimate, from the paper.
const WINDOW: usize = 29;
const PRE_WINDOW: usize = 19;
/// Distance between the windows that are evaluated. Neighbors overlap, so
/// evaluating every pixel would add time but hardly any information.
const STEP: usize = 4;
/// Brightness bins used to judge how much of the range a selection covers.
const BINS: usize = 256;
const MIN_BINS: usize = 8;
/// Makes up for the noise added by correcting the bias with noisy values.
const BIAS_NOISE: f32 = 1.03;

/// Layout and levels of a Bayer mosaic.
#[derive(Clone, Copy, Debug)]
pub struct Bayer {
    pub width: usize,
    pub height: usize,
    /// Column and row, 0 or 1, of the red pixel in each 2x2 block.
    pub red: (usize, usize),
    /// Black level of the 2x2 block in row-major order.
    pub black: [f32; 4],
    pub white: f32,
}

/// Variance of a pixel with expected value `x`: `gain * x + read`, for values
/// scaled to 0 at the black and 1 at the white level.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Noise {
    pub gain: f64,
    pub read: f64,
}

/// A network that filters 8-channel tiles of [`MAP_TILE_SIDE`] squared cells:
/// red, green in red rows, blue and green in blue rows, scaled to 0 at the
/// black and 1 at the white level, then the noise sigma of each. It writes
/// four values per cell to the start of the tile and ignores its sigma.
pub type MapNetwork<'a> = NetworkFn<'a>;

/// Denoise sensor values in place. `infer` receives interleaved RGGB tiles of
/// [`TILE_SIDE`] squared cells with a maximum of 1, and the sigma of their
/// noise. Raising `detail_preservation` above 0.7 assumes less noise than
/// estimated, lowering it assumes more. `protect_edges` filters edges less, and
/// returns to them what was still removed. With `mapped`, that network makes the
/// result, and `infer` only helps to estimate the noise. `mosaic` is unchanged
/// on errors.
pub fn denoise_bayer(
    mosaic: &mut [u16],
    bayer: &Bayer,
    detail_preservation: f32,
    protect_edges: bool,
    infer: NetworkFn<'_>,
    mapped: Option<MapNetwork<'_>>,
    progress: &dyn Fn(f32),
) -> Result<(), Error> {
    validate(mosaic, bayer, detail_preservation)?;
    let cells = Cells::pack(mosaic, bayer);
    let coarse = estimate(&cells, None)
        .ok_or_else(|| Error("the noise of the mosaic could not be estimated".into()))?;
    // The first result only serves to tell noise, texture and edges apart. A
    // mapped network takes several times longer than this pass.
    let share = match (mapped.is_some(), protect_edges) {
        (true, _) => 0.15,
        (false, true) => 0.34,
        (false, false) => 0.5,
    };
    let guide = run_stabilized(&cells, coarse, false, 1.0, infer, &|f| progress(share * f))?;
    let noise = estimate(&cells, Some(&guide))
        .filter(|fine| (0.25..4.0).contains(&(fine.gain / coarse.gain)))
        .unwrap_or(coarse);
    let edges = protect_edges.then(|| ProtectionMap::new(&guide, noise));
    drop(guide);
    let strength = 1.7 - detail_preservation;
    let report = |f: f32| progress(share + (1.0 - share) * f);
    let mut result = match mapped {
        Some(mapped) => run_mapped(&cells, noise, strength, edges.as_ref(), mapped, &report)?,
        None => {
            let passes = if protect_edges { 2.0 } else { 1.0 };
            let run = |strength: f32, done: f32| {
                run_stabilized(&cells, noise, true, BIAS_NOISE * strength, infer, &|f| {
                    report((done + f) / passes);
                })
            };
            let mut result = run(strength, 0.0)?;
            // This network takes one noise level per tile, so the filtering of
            // edges and the rest are blended.
            if let Some(edges) = &edges {
                result.blend(&run(strength * (1.0 - RELIEF), 1.0)?, &edges.confidence);
            }
            result
        }
    };
    if let Some(edges) = &edges {
        edges.restore(&mut result, &cells, noise);
    }
    result.unpack(mosaic, bayer);
    Ok(())
}

fn validate(mosaic: &[u16], bayer: &Bayer, detail_preservation: f32) -> Result<(), Error> {
    if bayer.width.checked_mul(bayer.height) != Some(mosaic.len())
        || bayer.width.min(bayer.height) < MIN_SIDE
    {
        return Err(Error("invalid or too small mosaic dimensions".into()));
    }
    if bayer.red.0 > 1
        || bayer.red.1 > 1
        || !(1.0..=65535.0).contains(&bayer.white)
        || bayer.black.iter().any(|b| !(0.0..bayer.white).contains(b))
    {
        return Err(Error("invalid mosaic layout or levels".into()));
    }
    if !(0.0..=1.0).contains(&detail_preservation) {
        return Err(Error(
            "detail preservation must be in the range 0..=1".into(),
        ));
    }
    Ok(())
}

/// Mirrors a coordinate at the first and last position without repeating
/// them, which keeps its parity and so its color in a mosaic.
fn reflect(position: isize, length: usize) -> usize {
    let last = length as isize - 1;
    let folded = position.rem_euclid(2 * last);
    folded.min(2 * last - folded) as usize
}

/// One plane per color, in the order red, green, green, blue.
pub(crate) struct Cells {
    pub width: usize,
    pub height: usize,
    pub planes: [Vec<f32>; 4],
}

impl Cells {
    /// Mean of the four colors of a cell.
    pub fn brightness(&self, i: usize) -> f32 {
        self.planes.iter().map(|plane| plane[i]).sum::<f32>() * 0.25
    }

    /// Starts at a red pixel, up to one pixel outside of the mosaic: the
    /// network was trained on this order only.
    fn pack(mosaic: &[u16], bayer: &Bayer) -> Self {
        let (width, height) = (
            (bayer.width + bayer.red.0).div_ceil(2),
            (bayer.height + bayer.red.1).div_ceil(2),
        );
        let planes = [0, 1, 2, 3].map(|c| {
            let mut plane = vec![0.0; width * height];
            plane
                .par_chunks_mut(width)
                .enumerate()
                .for_each(|(cy, row)| {
                    let y = reflect(
                        (2 * cy + c / 2) as isize - bayer.red.1 as isize,
                        bayer.height,
                    );
                    for (cx, value) in row.iter_mut().enumerate() {
                        let x = reflect(
                            (2 * cx + c % 2) as isize - bayer.red.0 as isize,
                            bayer.width,
                        );
                        let black = bayer.black[y % 2 * 2 + x % 2];
                        *value = (f32::from(mosaic[y * bayer.width + x]) - black)
                            / (bayer.white - black);
                    }
                });
            plane
        });
        Self {
            width,
            height,
            planes,
        }
    }

    /// Replaces a share of every cell by that of `other`.
    fn blend(&mut self, other: &Self, shares: &[f32]) {
        for (plane, other) in self.planes.iter_mut().zip(&other.planes) {
            plane
                .par_iter_mut()
                .zip(other)
                .zip(shares)
                .for_each(|((value, other), share)| *value += (other - *value) * share);
        }
    }

    fn unpack(&self, mosaic: &mut [u16], bayer: &Bayer) {
        mosaic
            .par_chunks_mut(bayer.width)
            .enumerate()
            .for_each(|(y, row)| {
                let cy = y + bayer.red.1;
                for (x, value) in row.iter_mut().enumerate() {
                    let cx = x + bayer.red.0;
                    let black = bayer.black[y % 2 * 2 + x % 2];
                    let plane = &self.planes[cy % 2 * 2 + cx % 2];
                    let level = plane[cy / 2 * self.width + cx / 2] * (bayer.white - black) + black;
                    *value = level.round().clamp(0.0, bayer.white) as u16;
                }
            });
    }
}

// MARK: Noise estimation

/// What the windows around one position say about the noise.
#[derive(Clone, Copy)]
struct Window {
    mean: f64,
    variance: f64,
    /// Spatial variation that is not noise.
    texture: f64,
}

/// Fits variance to brightness over the flattest windows. With a denoised
/// `guide`, the variance of the scene itself is subtracted first.
fn estimate(cells: &Cells, guide: Option<&Cells>) -> Option<Noise> {
    let mut windows = Vec::new();
    for c in 0..4 {
        collect_windows(
            cells,
            c,
            guide.map(|g| g.planes[c].as_slice()),
            &mut windows,
        );
    }
    // Areas clipped to black or to a constant have no texture and no noise.
    windows.retain(|w| w.texture > 1e-7);
    if windows.len() < 100 {
        return None;
    }
    windows.par_sort_unstable_by(|a, b| a.texture.total_cmp(&b.texture));
    fit(&windows[..select(&windows)?])
}

fn collect_windows(cells: &Cells, c: usize, guide: Option<&[f32]>, windows: &mut Vec<Window>) {
    let (width, height) = (cells.width, cells.height);
    let blur = |values: &[f64], size: usize| box_mean(values, width, height, size);
    let moments = |values: &[f64]| {
        let squares: Vec<f64> = values.par_iter().map(|v| v * v).collect();
        (blur(values, WINDOW), blur(&squares, WINDOW))
    };
    let widen = |plane: &[f32], limit: f64| -> Vec<f64> {
        plane
            .par_iter()
            .map(|v| f64::from(*v).clamp(-1.0, limit))
            .collect()
    };
    let noisy = widen(&cells.planes[c], 1.0);
    let clipped: Vec<f64> = noisy.par_iter().map(|v| f64::from(*v > 0.98)).collect();
    let clipped = blur(&clipped, WINDOW);
    let (mean, square) = moments(&noisy);
    let (scene_mean, scene_square) = match guide {
        Some(guide) => moments(&widen(guide, 1.0)),
        None => moments(&blur(&noisy, PRE_WINDOW)),
    };
    for y in (WINDOW / 2..height - WINDOW / 2).step_by(STEP) {
        for x in (WINDOW / 2..width - WINDOW / 2).step_by(STEP) {
            let i = y * width + x;
            if clipped[i] > 1e-9 {
                continue;
            }
            let scene = (scene_square[i] - scene_mean[i] * scene_mean[i]).max(0.0);
            let total = (square[i] - mean[i] * mean[i]).max(0.0);
            windows.push(if guide.is_some() {
                Window {
                    mean: scene_mean[i],
                    variance: total - scene,
                    texture: scene.sqrt(),
                }
            } else {
                Window {
                    mean: mean[i],
                    variance: total,
                    texture: scene.sqrt(),
                }
            });
        }
    }
}

/// Mean over a square window, cut off at the borders.
fn box_mean(values: &[f64], width: usize, height: usize, size: usize) -> Vec<f64> {
    let radius = size / 2;
    let mut rows = vec![0.0; values.len()];
    rows.par_chunks_mut(width)
        .zip(values.par_chunks(width))
        .for_each(|(output, input)| {
            let mut sum: f64 = input[..radius.min(width)].iter().sum();
            for x in 0..width {
                if x + radius < width {
                    sum += input[x + radius];
                }
                if x > radius {
                    sum -= input[x - radius - 1];
                }
                output[x] = sum / ((x + radius + 1).min(width) - x.saturating_sub(radius)) as f64;
            }
        });
    const BAND: usize = 128;
    let mut result = vec![0.0; values.len()];
    result
        .par_chunks_mut(width * BAND)
        .enumerate()
        .for_each(|(band, output)| {
            let top = band * BAND;
            let mut sums = vec![0.0; width];
            let add = |y: usize, sign: f64, sums: &mut Vec<f64>| {
                for (sum, value) in sums.iter_mut().zip(&rows[y * width..]) {
                    *sum += sign * value;
                }
            };
            for y in top.saturating_sub(radius)..(top + radius).min(height) {
                add(y, 1.0, &mut sums);
            }
            for (row, output) in output.chunks_mut(width).enumerate() {
                let y = top + row;
                if y + radius < height {
                    add(y + radius, 1.0, &mut sums);
                }
                if y > radius && row > 0 {
                    add(y - radius - 1, -1.0, &mut sums);
                }
                let count = (y + radius + 1).min(height) - y.saturating_sub(radius);
                for (value, sum) in output.iter_mut().zip(&sums) {
                    *value = sum / count as f64;
                }
            }
        });
    result
}

/// How many of the windows, sorted by texture, count as flat: little texture,
/// but many windows that cover many brightness levels.
fn select(windows: &[Window]) -> Option<usize> {
    let mut means: Vec<f64> = windows.iter().map(|w| w.mean).collect();
    means.par_sort_unstable_by(f64::total_cmp);
    let low = means[means.len() / 10_000];
    let high = means[means.len() - 1 - means.len() / 10_000];
    if high <= low {
        return None;
    }
    let mut used = [false; BINS];
    let mut start = 0;
    let mut best: Option<(f64, usize)> = None;
    for step in 1..=20 {
        let count = windows.len() * step / 20;
        for window in &windows[start..count] {
            let bin = (window.mean - low) / (high - low) * BINS as f64;
            used[(bin.max(0.0) as usize).min(BINS - 1)] = true;
        }
        start = count;
        let bins = used.iter().filter(|used| **used).count();
        let cost = windows[count - 1].texture / (step as f64 * bins as f64);
        if bins >= MIN_BINS && best.is_none_or(|(least, _)| cost < least) {
            best = Some((cost, count));
        }
    }
    best.map(|(_, count)| count)
}

/// Least-squares line through variance over brightness.
fn fit(windows: &[Window]) -> Option<Noise> {
    let count = windows.len() as f64;
    let mean = windows.iter().map(|w| w.mean).sum::<f64>() / count;
    let variance = windows.iter().map(|w| w.variance).sum::<f64>() / count;
    let (mut covariance, mut spread) = (0.0, 0.0);
    for window in windows {
        covariance += (window.mean - mean) * (window.variance - variance);
        spread += (window.mean - mean).powi(2);
    }
    let gain = covariance / spread;
    if !gain.is_finite() || gain <= 0.0 {
        return None;
    }
    // Read noise below one photoelectron cannot be told from a fitting error.
    let read = variance - gain * mean;
    let read = if read < 0.0 { gain * gain } else { read };
    Some(Noise { gain, read })
}

// MARK: Variance stabilization

/// Largest brightness, in photoelectrons, with a tabulated bias.
const TABLE_LIMIT: f64 = 64.0;
const TABLE_SIZE: usize = 512;

/// Generalized Anscombe transform, after which noise has a sigma of 1.
struct Transform {
    gain: f32,
    offset: f32,
    read: f32,
    /// Bias over the square root of the brightness.
    bias: Vec<f32>,
}

impl Transform {
    fn new(noise: Noise) -> Self {
        let read = noise.read / (noise.gain * noise.gain);
        let step = TABLE_LIMIT.sqrt() / (TABLE_SIZE - 1) as f64;
        Self {
            gain: noise.gain as f32,
            offset: (0.375 + read) as f32,
            read: read as f32,
            bias: (0..TABLE_SIZE)
                .into_par_iter()
                .map(|i| bias((i as f64 * step).powi(2), read) as f32)
                .collect(),
        }
    }

    fn forward(&self, value: f32) -> f32 {
        2.0 * (value / self.gain + self.offset).max(0.0).sqrt()
    }

    /// [`Self::forward`] minus the expected difference between the transform
    /// of a noisy value and that of the clean one. The clean value is not
    /// known, but the noisy one gives the same correction on average.
    fn matched(&self, value: f32) -> f32 {
        let x = (value / self.gain).max(0.0);
        let bias = if x < TABLE_LIMIT as f32 {
            let position = x.sqrt() / (TABLE_LIMIT as f32).sqrt() * (TABLE_SIZE - 1) as f32;
            let i = (position as usize).min(TABLE_SIZE - 2);
            let t = position - i as f32;
            self.bias[i] * (1.0 - t) + self.bias[i + 1] * t
        } else {
            // Second-order Taylor expansion.
            -0.25 * (x + self.read) / (x + self.offset).powf(1.5)
        };
        self.forward(value) - bias
    }

    fn inverse(&self, value: f32) -> f32 {
        ((0.5 * value.max(0.0)).powi(2) - self.offset) * self.gain
    }
}

/// Expected transform of `x` photoelectrons with Poisson noise and Gaussian
/// noise of variance `read`, minus the transform of `x` itself.
fn bias(x: f64, read: f64) -> f64 {
    let transform = |z: f64| 2.0 * (z + 0.375 + read).max(0.0).sqrt();
    let sigma = read.sqrt();
    const HALF: i32 = 60;
    let gaussian: Vec<(f64, f64)> = (-HALF..=HALF)
        .map(|i| {
            let g = f64::from(i) * 0.1;
            (g * sigma, (-0.5 * g * g).exp())
        })
        .collect();
    let total: f64 = gaussian.iter().map(|(_, weight)| weight).sum();
    let mut probability = (-x).exp();
    let mut expected = 0.0;
    for k in 0..(x + 12.0 * x.sqrt() + 30.0) as usize {
        if k > 0 {
            probability *= x / k as f64;
        }
        let inner: f64 = gaussian
            .iter()
            .map(|(shift, weight)| weight * transform(k as f64 + shift))
            .sum();
        expected += probability * inner / total;
    }
    expected - transform(x)
}

// MARK: Network

/// How an image is cut into tiles for a network.
struct Tiling {
    side: usize,
    /// Context around the part of a tile that is kept.
    margin: usize,
    /// Values per cell given to the network; it returns four.
    channels: usize,
}

/// Filters all tiles once. `read` fills the network input for one cell from
/// its index and its four colors, `infer` filters a tile and returns the scale of its
/// result, and `write` turns a scaled result back into a sensor value.
fn run(
    cells: &Cells,
    tiling: &Tiling,
    read: impl Fn(usize, [f32; 4], &mut [f32]) + Sync,
    infer: impl Fn(&mut [f32]) -> Result<f32, Error>,
    write: impl Fn(f32) -> f32,
    progress: &dyn Fn(f32),
) -> Result<Cells, Error> {
    let &Tiling {
        side,
        margin,
        channels,
    } = tiling;
    let core = side - 2 * margin;
    let (width, height) = (cells.width, cells.height);
    let (columns, rows) = (width.div_ceil(core), height.div_ceil(core));
    let mut output = Cells {
        width,
        height,
        planes: [0; 4].map(|_| vec![0.0; width * height]),
    };
    let mut tile = vec![0.0_f32; side * side * channels];
    for index in 0..columns * rows {
        let (left, top) = (index % columns * core, index / columns * core);
        tile.par_chunks_mut(side * channels)
            .enumerate()
            .for_each(|(ty, row)| {
                let y = reflect((top + ty) as isize - margin as isize, height);
                for (tx, cell) in row.chunks_mut(channels).enumerate() {
                    let i = y * width + reflect((left + tx) as isize - margin as isize, width);
                    read(i, [0, 1, 2, 3].map(|c| cells.planes[c][i]), cell);
                }
            });
        let scale = infer(&mut tile)?;
        let result = &tile[..side * side * 4];
        if result.par_iter().any(|value| !value.is_finite()) {
            return Err(Error("the network returned a non-finite value".into()));
        }
        for y in top..(top + core).min(height) {
            for x in left..(left + core).min(width) {
                let t = ((y - top + margin) * side + x - left + margin) * 4;
                for (plane, value) in output.planes.iter_mut().zip(&result[t..t + 4]) {
                    plane[y * width + x] = write(value * scale);
                }
            }
        }
        progress((index + 1) as f32 / (columns * rows) as f32);
    }
    Ok(output)
}

/// Filters with a network trained on noise of the same strength everywhere,
/// assuming `strength` times the given noise.
fn run_stabilized(
    cells: &Cells,
    noise: Noise,
    match_expectation: bool,
    strength: f32,
    infer: NetworkFn<'_>,
    progress: &dyn Fn(f32),
) -> Result<Cells, Error> {
    let transform = Transform::new(noise);
    // The scale the network was trained on: 0 is black, 1 is white. The noise
    // sigma is 1 before scaling.
    let low = transform.forward(0.0);
    let range = transform.forward(1.0) - low;
    run(
        cells,
        &Tiling {
            side: TILE_SIDE,
            margin: MARGIN,
            channels: 4,
        },
        |_, colors, cell| {
            for (value, color) in cell.iter_mut().zip(colors) {
                let stabilized = if match_expectation {
                    transform.matched(color)
                } else {
                    transform.forward(color)
                };
                *value = ((stabilized - low) / range).min(2.0);
            }
        },
        |tile| {
            // Dark tiles are brightened, like in training.
            let peak = tile.par_iter().copied().reduce(|| 0.0, f32::max).max(1e-6);
            tile.par_iter_mut().for_each(|value| *value /= peak);
            infer(tile, strength / (range * peak))?;
            Ok(peak)
        },
        |value| transform.inverse(value.max(0.0) * range + low),
        progress,
    )
}

/// Filters with a network that is told the noise of every pixel.
fn run_mapped(
    cells: &Cells,
    noise: Noise,
    strength: f32,
    edges: Option<&ProtectionMap>,
    infer: NetworkFn<'_>,
    progress: &dyn Fn(f32),
) -> Result<Cells, Error> {
    let (gain, read) = (noise.gain as f32, noise.read as f32);
    let mut result = run(
        cells,
        &Tiling {
            side: MAP_TILE_SIDE,
            margin: MAP_MARGIN,
            channels: 8,
        },
        |i, [red, green, other_green, blue], cell| {
            let confidence = edges.map_or(0.0, |edges| edges.confidence[i]);
            let strength = strength * (1.0 - RELIEF * confidence);
            let (values, sigmas) = cell.split_at_mut(4);
            let colors = [red, green, blue, other_green];
            for ((value, sigma), color) in values.iter_mut().zip(sigmas).zip(colors) {
                *value = color.clamp(0.0, 1.0);
                *sigma = strength * (gain * *value + read).sqrt();
            }
        },
        |tile| infer(tile, 0.0).map(|()| 1.0),
        |value| value.clamp(0.0, 1.0),
        progress,
    )?;
    result.planes.swap(2, 3);
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Random(u64);

    impl Random {
        fn uniform(&mut self) -> f64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            (self.0.wrapping_mul(2_685_821_657_736_338_717) >> 11) as f64 / (1_u64 << 53) as f64
        }

        fn gaussian(&mut self) -> f64 {
            let radius = (-2.0 * (1.0 - self.uniform()).ln()).sqrt();
            radius * (std::f64::consts::TAU * self.uniform()).cos()
        }

        fn poisson(&mut self, mean: f64) -> f64 {
            let limit = (-mean).exp();
            let (mut count, mut product) = (0.0, self.uniform());
            while product > limit {
                count += 1.0;
                product *= self.uniform();
            }
            count
        }
    }

    const GAIN: f64 = 80.0;
    const READ: f64 = 120.0;

    /// Photographs `scene`, given in photoelectrons, with a noisy sensor.
    fn expose(bayer: &Bayer, scene: impl Fn(usize, usize) -> f64) -> Vec<u16> {
        let mut random = Random(0x9e37_79b9_7f4a_7c15);
        (0..bayer.width * bayer.height)
            .map(|i| {
                let electrons = random.poisson(scene(i % bayer.width, i / bayer.width));
                (electrons * GAIN + READ * random.gaussian() + 512.0).round() as u16
            })
            .collect()
    }

    fn bayer(red: (usize, usize)) -> Bayer {
        Bayer {
            width: 700,
            height: 500,
            red,
            black: [512.0; 4],
            white: 16383.0,
        }
    }

    /// The best denoiser for flat areas: every channel becomes its mean.
    fn average(tile: &mut [f32], _: f32) -> Result<(), Error> {
        for c in 0..4 {
            let sum: f64 = tile.iter().skip(c).step_by(4).map(|v| f64::from(*v)).sum();
            let mean = sum / (tile.len() / 4) as f64;
            tile.iter_mut()
                .skip(c)
                .step_by(4)
                .for_each(|v| *v = mean as f32);
        }
        Ok(())
    }

    #[test]
    fn estimate_finds_gain_and_read_noise() {
        let bayer = bayer((0, 0));
        let scale = 16383.0 - 512.0;
        // Gentle, since a slope within a window counts as noise as well.
        let smooth = |x: usize, _: usize| 2.0 + 20.0 * x as f64 / 700.0;
        // Texture that the first estimate mistakes for noise.
        let striped = |x: usize, y: usize| {
            let stripe = y > 330 && y % 16 < 8;
            smooth(x, y) * if stripe { 1.5 } else { 1.0 }
        };
        let check = |noise: Option<Noise>| {
            let noise = noise.unwrap();
            let (gain, read) = (noise.gain * scale, noise.read.sqrt() * scale);
            assert!((gain / GAIN - 1.0).abs() < 0.1, "gain {gain}");
            assert!((read / READ - 1.0).abs() < 0.4, "read {read}");
        };
        check(estimate(
            &Cells::pack(&expose(&bayer, smooth), &bayer),
            None,
        ));
        let clean: Vec<u16> = (0..700 * 500)
            .map(|i| (striped(i % 700, i / 700) * GAIN + 512.0).round() as u16)
            .collect();
        check(estimate(
            &Cells::pack(&expose(&bayer, striped), &bayer),
            Some(&Cells::pack(&clean, &bayer)),
        ));
    }

    #[test]
    fn low_light_keeps_its_brightness_and_colors_for_every_layout() {
        for red in [(0, 0), (1, 0), (0, 1), (1, 1)] {
            let bayer = bayer(red);
            let level = |x: usize, y: usize| match (x % 2 == red.0, y % 2 == red.1) {
                (true, true) => 1.0,
                (false, false) => 8.0,
                _ => 3.0,
            };
            let mut mosaic = expose(&bayer, level);
            denoise_bayer(&mut mosaic, &bayer, 0.7, true, &average, None, &|_| {}).unwrap();
            for (x, y) in [(100, 100), (101, 100), (100, 101), (101, 101)] {
                let electrons = (f64::from(mosaic[y * 700 + x]) - 512.0) / GAIN;
                let expected = level(x, y);
                assert!(
                    (electrons - expected).abs() < 0.1 + 0.03 * expected,
                    "{electrons} instead of {expected} for red at {red:?}"
                );
            }
        }
    }

    #[test]
    fn bias_table_meets_its_approximation() {
        let transform = Transform::new(Noise {
            gain: 0.005,
            read: 0.005_f64.powi(2) * 2.0,
        });
        let at = |x: f32| transform.matched(x * 0.005) - transform.forward(x * 0.005);
        assert!((at(63.99) - at(64.01)).abs() < 1e-3);
        assert!(at(0.5) > at(63.0));
    }

    #[test]
    fn invalid_mosaics_and_failing_networks_leave_the_input_alone() {
        let layout = bayer((0, 0));
        let mosaic = expose(&layout, |x, _| 2.0 + x as f64 / 20.0);
        let mut copy = mosaic.clone();
        let fail = |_: &mut [f32], _: f32| Err(Error("no".into()));
        assert!(denoise_bayer(&mut copy, &layout, 0.7, true, &fail, None, &|_| {}).is_err());
        assert!(denoise_bayer(&mut copy, &layout, 1.5, true, &average, None, &|_| {}).is_err());
        let wrong = Bayer {
            width: 701,
            ..layout
        };
        assert!(denoise_bayer(&mut copy, &wrong, 0.7, true, &average, None, &|_| {}).is_err());
        assert_eq!(copy, mosaic);
        // A blank frame has no noise to estimate.
        let mut blank = vec![512; 700 * 500];
        assert!(denoise_bayer(&mut blank, &layout, 0.7, true, &average, None, &|_| {}).is_err());
    }

    #[test]
    fn detail_preservation_lowers_the_noise_given_to_the_network() {
        let layout = bayer((0, 0));
        let mosaic = expose(&layout, |x, _| 2.0 + x as f64 / 20.0);
        let last_sigma = |detail: f32| {
            let last = std::cell::Cell::new(0.0);
            let infer = |_: &mut [f32], sigma: f32| {
                last.set(sigma);
                Ok(())
            };
            denoise_bayer(
                &mut mosaic.clone(),
                &layout,
                detail,
                true,
                &infer,
                None,
                &|_| {},
            )
            .unwrap();
            last.get()
        };
        assert!(last_sigma(1.0) < last_sigma(0.7) && last_sigma(0.7) < last_sigma(0.0));
    }

    #[test]
    fn mapped_networks_get_colors_and_noise_in_their_own_order() {
        for red in [(0, 0), (1, 1)] {
            let layout = bayer(red);
            // The two kinds of green differ, to tell them apart.
            let level = |x: usize, y: usize| match (x % 2 == red.0, y % 2 == red.1) {
                (true, true) => 10.0,
                (false, true) => 20.0,
                (true, false) => 30.0,
                (false, false) => 40.0,
            };
            let mut mosaic = expose(&layout, level);
            let mapped = |tile: &mut [f32], _: f32| {
                assert_eq!(tile.len(), MAP_TILE_SIDE * MAP_TILE_SIDE * 8);
                let mut means = [0.0_f64; 8];
                for cell in tile.as_chunks::<8>().0 {
                    for (mean, value) in means.iter_mut().zip(cell) {
                        *mean += f64::from(*value) / (tile.len() / 8) as f64;
                    }
                }
                for (c, electrons) in [10.0, 20.0, 40.0, 30.0].into_iter().enumerate() {
                    let (value, sigma) = (means[c] * 15871.0, means[c + 4] * 15871.0);
                    assert!(
                        (value / (electrons * GAIN) - 1.0).abs() < 0.03,
                        "{c}: {value}"
                    );
                    let expected = (electrons * GAIN * GAIN + READ * READ).sqrt();
                    assert!((sigma / expected - 1.0).abs() < 0.15, "{c}: {sigma}");
                }
                for cell in tile[..MAP_TILE_SIDE * MAP_TILE_SIDE * 4]
                    .as_chunks_mut::<4>()
                    .0
                {
                    *cell = [0, 1, 2, 3].map(|c| means[c] as f32);
                }
                Ok(())
            };
            denoise_bayer(
                &mut mosaic,
                &layout,
                0.7,
                true,
                &average,
                Some(&mapped),
                &|_| {},
            )
            .unwrap();
            for (x, y) in [(100, 100), (101, 100), (100, 101), (101, 101)] {
                let electrons = (f64::from(mosaic[y * 700 + x]) - 512.0) / GAIN;
                assert!((electrons / level(x, y) - 1.0).abs() < 0.03, "{electrons}");
            }
        }
    }
}
