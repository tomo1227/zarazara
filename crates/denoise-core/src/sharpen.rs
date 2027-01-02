//! Edge sharpening for denoised photos.
//!
//! Denoising leaves edges soft and flat areas clean. To sharpen only the edges,
//! the remaining noise is measured for every brightness, and a structure tensor
//! finds where the gradients exceed it and agree on a direction. A difference of
//! Gaussians then steepens those places, across the edge only.

use crate::Error;
use rayon::prelude::*;

pub(crate) const BAND_ROWS: usize = 64;
/// Rows that the filters of a band reach beyond it.
pub(crate) const MARGIN: usize = 24;
/// Blur before the gradients, in pixels. The finer one places edges well, the
/// coarser one finds soft edges.
const SCALES: [f32; 2] = [1.0, 2.0];
/// Blur of the structure tensor.
const TENSOR_BLUR: f32 = 2.0;
/// Blurs of the difference of Gaussians. The inner one leaves out the finest
/// detail, where demosaicing leaves a pattern that repeats every two pixels.
const INNER_BLUR: f32 = 0.8;
const OUTER_BLUR: f32 = 1.83;
const REACH: usize = 5;
/// Share of the difference of Gaussians added at full strength.
const GAIN: f32 = 5.0;
/// Largest change, and how far it may leave the range of the nearby values.
/// More would draw bright and dark lines along edges.
const MAX_CHANGE: f32 = 0.1;
const OVERSHOOT: f32 = 0.015;
/// Strict, since sharpening noise by mistake is worse than missing an edge.
const THRESHOLDS: Thresholds = Thresholds {
    noise: (2.5, 6.0),
    coherence: (0.4, 0.8),
};
const BRIGHTNESS_BINS: usize = 16;
const NOISE_TILE: usize = 16;
/// Bounds of the gradient noise. Without the upper one, a photo full of texture
/// would count as noise.
const MIN_NOISE: f32 = 0.3 / 255.0;
const MAX_NOISE: f32 = 3.0 / 255.0;

/// Sharpen the edges of interleaved RGBA16 pixels in place. `amount` ranges
/// from 0 (no change) to 1. Alpha and fully transparent pixels stay unchanged.
pub fn sharpen(
    pixels: &mut [[u16; 4]],
    width: usize,
    height: usize,
    amount: f32,
) -> Result<(), Error> {
    if width == 0 || height == 0 || width.checked_mul(height) != Some(pixels.len()) {
        return Err(Error("invalid image dimensions or pixel count".into()));
    }
    if !(0.0..=1.0).contains(&amount) {
        return Err(Error("sharpness must be in the range 0..=1".into()));
    }
    if amount == 0.0 {
        return Ok(());
    }
    let luma: Vec<f32> = pixels
        .par_iter()
        .map(|&[r, g, b, _]| {
            (0.299 * f32::from(r) + 0.587 * f32::from(g) + 0.114 * f32::from(b)) / 65535.0
        })
        .collect();
    let noise = measure_noise(&luma, width, height);
    pixels
        .par_chunks_mut(width * BAND_ROWS)
        .enumerate()
        .for_each(|(index, out)| {
            let first = index * BAND_ROWS;
            let top = first.saturating_sub(MARGIN);
            let bottom = (first + out.len() / width + MARGIN).min(height);
            let band = Plane {
                width,
                values: luma[top * width..bottom * width].to_vec(),
            };
            let edges = EdgeMap::new(&band, &noise, &THRESHOLDS);
            let soft = band.filtered(&kernel(INNER_BLUR), &kernel(INNER_BLUR), Border::Continue);
            for (offset, pixel) in out.iter_mut().enumerate() {
                let i = (first - top) * width + offset;
                let confidence = edges.confidence.values[i];
                if confidence <= 0.0 || pixel[3] == 0 {
                    continue;
                }
                let change = across(&soft, i, edges.normal(i)) * amount * confidence * 65535.0;
                for value in &mut pixel[..3] {
                    *value = (f32::from(*value) + change).round().clamp(0.0, 65535.0) as u16;
                }
            }
        });
    Ok(())
}

/// Change at pixel `i` that steepens an edge with this normal, at full strength.
fn across(soft: &Plane, i: usize, normal: (f32, f32)) -> f32 {
    let (x, y) = ((i % soft.width) as f32, (i / soft.width) as f32);
    let center = soft.values[i];
    let (mut low, mut high) = (center, center);
    let (mut sum, mut total) = (center, 1.0);
    for step in 1..=REACH {
        let distance = step as f32;
        let weight = gaussian(distance, OUTER_BLUR);
        let (dx, dy) = (normal.0 * distance, normal.1 * distance);
        // One side alone would turn a smooth ramp at the border into an edge.
        if !soft.contains(x - dx, y - dy) || !soft.contains(x + dx, y + dy) {
            break;
        }
        for value in [soft.sample(x - dx, y - dy), soft.sample(x + dx, y + dy)] {
            low = low.min(value);
            high = high.max(value);
            sum += weight * value;
            total += weight;
        }
    }
    let change = ((center - sum / total) * GAIN).clamp(-MAX_CHANGE, MAX_CHANGE);
    (center + change).clamp(low - OVERSHOOT, high + OVERSHOOT) - center
}

/// Where confidence in an edge starts and is full.
pub(crate) struct Thresholds {
    /// Gradients, in multiples of the noise.
    pub noise: (f32, f32),
    /// Agreement of the gradient directions.
    pub coherence: (f32, f32),
}

pub(crate) type NoiseTables = [NoiseTable; SCALES.len()];

pub(crate) fn measure_noise(luma: &[f32], width: usize, height: usize) -> NoiseTables {
    SCALES.map(|scale| NoiseTable::measure(luma, width, height, scale))
}

/// Strength, direction and reliability of the edges in a band.
pub(crate) struct EdgeMap {
    pub confidence: Plane,
    /// Structure tensor summed over the scales: xx, yy and xy.
    tensor: [Plane; 3],
}

impl EdgeMap {
    pub fn new(band: &Plane, noise: &NoiseTables, thresholds: &Thresholds) -> Self {
        let empty = || Plane {
            width: band.width,
            values: vec![0.0; band.values.len()],
        };
        let mut confidence = empty();
        let mut tensor = [empty(), empty(), empty()];
        for (scale, noise) in SCALES.into_iter().zip(noise) {
            let smooth = band.blurred(scale);
            let (gx, gy) = smooth.scharr();
            let product = |a: &Plane, b: &Plane| {
                Plane {
                    width: band.width,
                    values: a.values.iter().zip(&b.values).map(|(a, b)| a * b).collect(),
                }
                .blurred(TENSOR_BLUR)
            };
            let parts = [product(&gx, &gx), product(&gy, &gy), product(&gx, &gy)];
            for (i, confidence) in confidence.values.iter_mut().enumerate() {
                let [xx, yy, xy] = [0, 1, 2].map(|part| parts[part].values[i]);
                let energy = xx + yy;
                let difference = ((xx - yy).powi(2) + 4.0 * xy * xy).sqrt();
                let strength = ((energy + difference) * 0.5).sqrt();
                let level = strength / noise.at(smooth.values[i]);
                let coherence = difference / energy.max(1e-12);
                *confidence = confidence.max(
                    ramp(level, thresholds.noise.0, thresholds.noise.1)
                        * ramp(coherence, thresholds.coherence.0, thresholds.coherence.1),
                );
            }
            for (sum, part) in tensor.iter_mut().zip(&parts) {
                for (sum, part) in sum.values.iter_mut().zip(&part.values) {
                    *sum += part;
                }
            }
        }
        Self {
            confidence: confidence.blurred(1.0),
            tensor,
        }
    }

    /// Unit vector across the edge.
    pub fn normal(&self, i: usize) -> (f32, f32) {
        let [xx, yy, xy] = [0, 1, 2].map(|part| self.tensor[part].values[i]);
        let angle = 0.5 * (2.0 * xy).atan2(xx - yy);
        (angle.cos(), angle.sin())
    }
}

/// Standard deviation of the gradients that noise alone causes, by brightness.
pub(crate) struct NoiseTable([f32; BRIGHTNESS_BINS]);

impl NoiseTable {
    /// Takes the variance of the gradients within small tiles, where a smooth
    /// ramp does not count, and for each brightness the median of the flatter
    /// half of the tiles. Measuring gradients instead of pixels accounts for
    /// noise that neighboring pixels share.
    fn measure(luma: &[f32], width: usize, height: usize, scale: f32) -> Self {
        const SIDE: usize = NOISE_TILE + 2 * NOISE_MARGIN;
        const NOISE_MARGIN: usize = 8;
        const MAX_TILES: usize = 16_384;
        const MIN_TILES: usize = 16;
        let (columns, rows) = (width / SIDE, height / SIDE);
        let tiles: Vec<(f32, f32)> = (0..columns * rows)
            .into_par_iter()
            .step_by((columns * rows).div_ceil(MAX_TILES).max(1))
            .map(|tile| {
                let (left, top) = (tile % columns * SIDE, tile / columns * SIDE);
                let values = (top..top + SIDE)
                    .flat_map(|y| &luma[y * width + left..][..SIDE])
                    .copied()
                    .collect();
                let smooth = Plane {
                    width: SIDE,
                    values,
                }
                .blurred(scale);
                let (gx, gy) = smooth.scharr();
                let inner = |plane: &Plane| -> (f32, f32) {
                    let range = NOISE_MARGIN..NOISE_MARGIN + NOISE_TILE;
                    let (mut sum, mut squares) = (0.0, 0.0);
                    for y in range.clone() {
                        for value in &plane.values[y * SIDE..][range.clone()] {
                            sum += value;
                            squares += value * value;
                        }
                    }
                    let count = (NOISE_TILE * NOISE_TILE) as f32;
                    let mean = sum / count;
                    (mean, (squares / count - mean * mean).max(0.0))
                };
                let variance = (inner(&gx).1 + inner(&gy).1) * 0.5;
                (inner(&smooth).0, variance.sqrt())
            })
            .collect();
        let mut bins: [Vec<f32>; BRIGHTNESS_BINS] = std::array::from_fn(|_| Vec::new());
        for &(brightness, noise) in &tiles {
            let bin = (brightness * BRIGHTNESS_BINS as f32) as usize;
            bins[bin.min(BRIGHTNESS_BINS - 1)].push(noise);
        }
        let quartile = |values: &mut Vec<f32>| {
            let middle = values.len() / 4;
            *values.select_nth_unstable_by(middle, f32::total_cmp).1
        };
        let mut all: Vec<f32> = tiles.iter().map(|tile| tile.1).collect();
        let overall = if all.is_empty() {
            MIN_NOISE
        } else {
            quartile(&mut all)
        };
        let known: Vec<(usize, f32)> = bins
            .iter_mut()
            .enumerate()
            .filter(|(_, values)| values.len() >= MIN_TILES)
            .map(|(bin, values)| (bin, quartile(values)))
            .collect();
        // Brightness levels that are rare in the photo use the nearest other one.
        Self(std::array::from_fn(|bin| {
            known
                .iter()
                .min_by_key(|(other, _)| other.abs_diff(bin))
                .map_or(overall, |(_, noise)| *noise)
                .clamp(MIN_NOISE, MAX_NOISE)
        }))
    }

    fn at(&self, brightness: f32) -> f32 {
        let last = BRIGHTNESS_BINS - 1;
        let position = (brightness * BRIGHTNESS_BINS as f32 - 0.5).clamp(0.0, last as f32);
        let bin = (position as usize).min(last - 1);
        let share = position - bin as f32;
        self.0[bin] * (1.0 - share) + self.0[bin + 1] * share
    }
}

/// What a filter sees beyond the borders.
#[derive(Clone, Copy)]
enum Border {
    /// The outermost value.
    Repeat,
    /// The values inside, turned around the outermost one. Keeps ramps straight.
    Continue,
}

impl Border {
    /// Position of the value to use, and of the one to turn around it.
    fn source(self, position: isize, length: usize) -> (usize, Option<usize>) {
        let last = length as isize - 1;
        let edge = position.clamp(0, last);
        let mirrored = (2 * edge - position).clamp(0, last) as usize;
        let turned = matches!(self, Self::Continue) && edge != position;
        (edge as usize, turned.then_some(mirrored))
    }
}

/// One value per pixel.
pub(crate) struct Plane {
    pub width: usize,
    pub values: Vec<f32>,
}

impl Plane {
    fn height(&self) -> usize {
        self.values.len() / self.width
    }

    pub fn blurred(&self, sigma: f32) -> Self {
        let weights = kernel(sigma);
        self.filtered(&weights, &weights, Border::Repeat)
    }

    /// Horizontal and vertical change per pixel, by the Scharr operator.
    pub fn scharr(&self) -> (Self, Self) {
        const SMOOTH: [f32; 3] = [3.0 / 16.0, 10.0 / 16.0, 3.0 / 16.0];
        const CHANGE: [f32; 3] = [-0.5, 0.0, 0.5];
        (
            self.filtered(&CHANGE, &SMOOTH, Border::Repeat),
            self.filtered(&SMOOTH, &CHANGE, Border::Repeat),
        )
    }

    /// Applies one kernel of odd length along rows and one along columns.
    fn filtered(&self, along_rows: &[f32], along_columns: &[f32], border: Border) -> Self {
        let (width, height) = (self.width, self.height());
        let radius = along_rows.len() / 2;
        let mut rows = vec![0.0; self.values.len()];
        let mut padded = vec![0.0; width + 2 * radius];
        for (input, out) in self
            .values
            .chunks_exact(width)
            .zip(rows.chunks_exact_mut(width))
        {
            for (i, value) in padded.iter_mut().enumerate() {
                let (edge, mirrored) = border.source(i as isize - radius as isize, width);
                *value = match mirrored {
                    Some(mirrored) => 2.0 * input[edge] - input[mirrored],
                    None => input[edge],
                };
            }
            for (shift, weight) in along_rows.iter().enumerate() {
                add_scaled(out, &padded[shift..shift + width], *weight);
            }
        }
        let radius = along_columns.len() / 2;
        let mut values = vec![0.0; self.values.len()];
        for (y, out) in values.chunks_exact_mut(width).enumerate() {
            for (shift, weight) in along_columns.iter().enumerate() {
                let row = |row: usize| &rows[row * width..][..width];
                match border.source((y + shift) as isize - radius as isize, height) {
                    (edge, None) => add_scaled(out, row(edge), *weight),
                    (edge, Some(mirrored)) => {
                        add_scaled(out, row(edge), 2.0 * weight);
                        add_scaled(out, row(mirrored), -weight);
                    }
                }
            }
        }
        Self { width, values }
    }

    fn contains(&self, x: f32, y: f32) -> bool {
        (0.0..=(self.width - 1) as f32).contains(&x)
            && (0.0..=(self.height() - 1) as f32).contains(&y)
    }

    /// Bilinear interpolation.
    pub fn sample(&self, x: f32, y: f32) -> f32 {
        let (right, bottom) = (self.width - 1, self.height() - 1);
        let (x, y) = (x.clamp(0.0, right as f32), y.clamp(0.0, bottom as f32));
        let (x0, y0) = (x as usize, y as usize);
        let (x1, y1) = ((x0 + 1).min(right), (y0 + 1).min(bottom));
        let (u, v) = (x - x0 as f32, y - y0 as f32);
        let at = |x: usize, y: usize| self.values[y * self.width + x];
        (at(x0, y0) * (1.0 - u) + at(x1, y0) * u) * (1.0 - v)
            + (at(x0, y1) * (1.0 - u) + at(x1, y1) * u) * v
    }
}

fn add_scaled(out: &mut [f32], input: &[f32], weight: f32) {
    for (out, value) in out.iter_mut().zip(input) {
        *out += value * weight;
    }
}

/// Weights of a Gaussian blur, which add up to 1.
fn kernel(sigma: f32) -> Vec<f32> {
    let radius = (sigma * 3.0).ceil() as usize;
    let weights = (0..=2 * radius).map(|i| gaussian(i as f32 - radius as f32, sigma));
    let total: f32 = weights.clone().sum();
    weights.map(|weight| weight / total).collect()
}

pub(crate) fn gaussian(distance: f32, sigma: f32) -> f32 {
    (-0.5 * (distance / sigma).powi(2)).exp()
}

/// 0 up to `start`, 1 from `full` on, and linear in between.
pub(crate) fn ramp(value: f32, start: f32, full: f32) -> f32 {
    ((value - start) / (full - start)).clamp(0.0, 1.0)
}
