//! Edge protection for Bayer mosaics and developed photos.
//!
//! For mosaics, a first denoising pass shows where the edges are, which the noisy mosaic
//! does not. With the noise known, a structure tensor over several scales gives
//! the strength, direction and reliability of each edge. The final pass then
//! filters a little less there, and what it still removed is averaged along the
//! edge, where noise cancels out and the edge does not, and put back.
//!
//! Developed photos only get the last step. Assuming less noise on their edges
//! did not bring the result closer to the scene.

use crate::bayer::{Cells, Noise};
use crate::sharpen::{self, EdgeMap, Plane, Thresholds, gaussian, measure_noise, ramp};
use crate::{Image, components};
use rayon::prelude::*;

/// How much less noise is assumed on a certain edge. Much more than this leaves
/// more noise than it saves detail.
pub(crate) const RELIEF: f32 = 0.09;
const BAND_ROWS: usize = 64;
/// Rows that the filters of a band reach beyond it.
const MARGIN: usize = 20;
/// Blur before the gradients, in cells of 2x2 pixels.
const SCALES: [f32; 2] = [1.0, 2.0];
const TENSOR_BLUR: f32 = 1.5;
/// Gradients per cell, in noise sigmas of one pixel, where confidence starts
/// and is full.
const GRADIENT: (f32, f32) = (0.04, 0.16);
/// Agreement of the gradient directions where confidence starts and is full.
const COHERENCE: (f32, f32) = (0.3, 0.7);
/// Length of the average along an edge, as a sigma in cells, and its reach.
const LENGTH: f32 = 8.0;
const REACH: usize = 18;
/// Sensor values from here on may be clipped, which is not a loss of detail.
const CLIPPED: f32 = 0.98;

/// Where the edges of a mosaic are, for every cell.
pub(crate) struct ProtectionMap {
    width: usize,
    /// From 0 to 1, combining strength and reliability.
    pub confidence: Vec<f32>,
    /// Unit vector along the edge.
    along: Vec<(f32, f32)>,
}

impl ProtectionMap {
    /// Finds the edges in a denoised `guide`.
    pub fn new(guide: &Cells, noise: Noise) -> Self {
        let (gain, read) = (noise.gain as f32, noise.read as f32);
        let (width, height) = (guide.width, guide.height);
        // After this transform, noise has the same strength at any brightness.
        let offset = 0.375 + read / (gain * gain);
        let level: Vec<f32> = (0..width * height)
            .into_par_iter()
            .map(|i| 2.0 * (guide.brightness(i) / gain + offset).max(0.0).sqrt())
            .collect();
        let mut confidence = vec![0.0; width * height];
        let mut along = vec![(1.0, 0.0); width * height];
        confidence
            .par_chunks_mut(width * BAND_ROWS)
            .zip(along.par_chunks_mut(width * BAND_ROWS))
            .enumerate()
            .for_each(|(index, (confidence, along))| {
                let first = index * BAND_ROWS;
                let top = first.saturating_sub(MARGIN);
                let bottom = (first + confidence.len() / width + MARGIN).min(height);
                let band = Plane {
                    width,
                    values: level[top * width..bottom * width].to_vec(),
                };
                let (found, directions) = analyze(&band);
                let skipped = (first - top) * width;
                confidence.copy_from_slice(&found.values[skipped..][..confidence.len()]);
                along.copy_from_slice(&directions[skipped..][..along.len()]);
            });
        Self {
            width,
            confidence,
            along,
        }
    }

    /// Returns to `result` the parts of edges that are in `noisy`, but that
    /// denoising removed.
    pub fn restore(&self, result: &mut Cells, noisy: &Cells, noise: Noise) {
        let (gain, read) = (noise.gain as f32, noise.read as f32);
        let sigma = |brightness: f32| ((gain * brightness.max(0.0) + read) * 0.25).sqrt();
        // In sigmas, so that bright cells do not outweigh dark ones.
        let removed = Plane {
            width: self.width,
            values: (0..self.confidence.len())
                .into_par_iter()
                .map(|i| {
                    if noisy.planes.iter().any(|plane| plane[i] >= CLIPPED) {
                        return 0.0;
                    }
                    let brightness = result.brightness(i);
                    (noisy.brightness(i) - brightness) / sigma(brightness)
                })
                .collect(),
        };
        // Relative to the brightness, so that colors stay the same.
        let factors: Vec<f32> = (0..self.confidence.len())
            .into_par_iter()
            .map(|i| {
                let confidence = self.confidence[i];
                let brightness = result.brightness(i);
                if confidence <= 0.0 || brightness <= 0.0 {
                    return 1.0;
                }
                let change = average(&removed, i, self.along[i], LENGTH, REACH)
                    * confidence
                    * sigma(brightness);
                (1.0 + change / brightness).clamp(0.5, 2.0)
            })
            .collect();
        for plane in &mut result.planes {
            plane
                .par_iter_mut()
                .zip(&factors)
                .for_each(|(value, factor)| *value *= factor);
        }
    }
}

/// Mean of the values around position `i` along a direction.
fn average(values: &Plane, i: usize, (dx, dy): (f32, f32), length: f32, reach: usize) -> f32 {
    let (x, y) = ((i % values.width) as f32, (i / values.width) as f32);
    let (mut sum, mut total) = (values.values[i], 1.0);
    for step in 1..=reach {
        let distance = step as f32;
        let weight = gaussian(distance, length);
        sum += weight
            * (values.sample(x + dx * distance, y + dy * distance)
                + values.sample(x - dx * distance, y - dy * distance));
        total += 2.0 * weight;
    }
    sum / total
}

/// How much to put back into the edges of a developed photo.
#[derive(Clone, Copy)]
pub(crate) struct Restoration {
    share: f32,
    length: f32,
}

impl Restoration {
    /// For filters that visibly soften edges.
    pub const FULL: Self = Self {
        share: 1.0,
        length: 6.0,
    };
    /// For methods that keep most of an edge. With more, the noise that comes
    /// back outweighs the detail.
    pub const PARTIAL: Self = Self {
        share: 0.6,
        length: 10.0,
    };

    /// Change of the luma of each pixel that returns to `filtered` the parts of
    /// edges that are in `original`, but that denoising removed.
    pub fn changes(self, filtered: &Image, original: &Image) -> Vec<f32> {
        // Looser than for sharpening: a mistake only returns averaged noise.
        const THRESHOLDS: Thresholds = Thresholds {
            noise: (1.5, 4.0),
            coherence: (0.3, 0.7),
        };
        let (width, height) = (filtered.width, filtered.height);
        let luma: Vec<f32> = filtered
            .pixels
            .par_iter()
            .map(|pixel| components(*pixel)[0])
            .collect();
        let removed = Plane {
            width,
            values: original
                .pixels
                .par_iter()
                .zip(&luma)
                .map(|(pixel, luma)| components(*pixel)[0] - luma)
                .collect(),
        };
        let noise = measure_noise(&luma, width, height);
        let reach = (self.length * 2.25) as usize;
        let mut changes = vec![0.0; luma.len()];
        changes
            .par_chunks_mut(width * sharpen::BAND_ROWS)
            .enumerate()
            .for_each(|(index, changes)| {
                let first = index * sharpen::BAND_ROWS;
                let top = first.saturating_sub(sharpen::MARGIN);
                let bottom = (first + changes.len() / width + sharpen::MARGIN).min(height);
                let band = Plane {
                    width,
                    values: luma[top * width..bottom * width].to_vec(),
                };
                let edges = EdgeMap::new(&band, &noise, &THRESHOLDS);
                for (offset, change) in changes.iter_mut().enumerate() {
                    let i = (first - top) * width + offset;
                    let confidence = edges.confidence.values[i];
                    if confidence > 0.0 {
                        let (nx, ny) = edges.normal(i);
                        let position = first * width + offset;
                        *change = average(&removed, position, (-ny, nx), self.length, reach)
                            * confidence
                            * self.share;
                    }
                }
            });
        changes
    }
}

/// Confidence and direction of the edges in a band.
fn analyze(band: &Plane) -> (Plane, Vec<(f32, f32)>) {
    let count = band.values.len();
    let mut confidence = Plane {
        width: band.width,
        values: vec![0.0; count],
    };
    let mut tensor = vec![[0.0_f32; 3]; count];
    for scale in SCALES {
        let (gx, gy) = band.blurred(scale).scharr();
        let product = |a: &Plane, b: &Plane| {
            Plane {
                width: band.width,
                values: a.values.iter().zip(&b.values).map(|(a, b)| a * b).collect(),
            }
            .blurred(TENSOR_BLUR)
        };
        let parts = [product(&gx, &gx), product(&gy, &gy), product(&gx, &gy)];
        for (i, (confidence, sum)) in confidence.values.iter_mut().zip(&mut tensor).enumerate() {
            let [xx, yy, xy] = [0, 1, 2].map(|part| parts[part].values[i]);
            let energy = xx + yy;
            let difference = ((xx - yy).powi(2) + 4.0 * xy * xy).sqrt();
            let strength = ((energy + difference) * 0.5).sqrt();
            let coherence = difference / energy.max(1e-12);
            *confidence = confidence.max(
                ramp(strength, GRADIENT.0, GRADIENT.1) * ramp(coherence, COHERENCE.0, COHERENCE.1),
            );
            for (sum, part) in sum.iter_mut().zip([xx, yy, xy]) {
                *sum += part;
            }
        }
    }
    let along = tensor
        .iter()
        .map(|[xx, yy, xy]| {
            let across = 0.5 * (2.0 * xy).atan2(xx - yy);
            (-across.sin(), across.cos())
        })
        .collect();
    (confidence.blurred(1.0), along)
}

#[cfg(test)]
mod tests {
    use super::*;

    const WIDTH: usize = 200;
    const HEIGHT: usize = 160;
    const NOISE: Noise = Noise {
        gain: 0.005,
        read: 0.0001,
    };

    fn cells(value: impl Fn(usize, usize) -> f32) -> Cells {
        let plane: Vec<f32> = (0..WIDTH * HEIGHT)
            .map(|i| value(i % WIDTH, i / WIDTH))
            .collect();
        Cells {
            width: WIDTH,
            height: HEIGHT,
            planes: [1.0, 2.0, 2.0, 1.5]
                .map(|color| plane.iter().map(|value| value * color).collect()),
        }
    }

    /// A slanted step of `height` on a level of 0.1.
    fn step(height: f32, softness: f32) -> impl Fn(usize, usize) -> f32 {
        move |x, y| {
            let distance = (x as f32 - 100.0) * 0.8 + (y as f32 - 80.0) * 0.6;
            0.1 + height / (1.0 + (-distance / softness).exp())
        }
    }

    #[test]
    fn map_marks_edges_with_their_direction() {
        let map = ProtectionMap::new(&cells(step(0.1, 0.5)), NOISE);
        let center = 80 * WIDTH + 100;
        assert!(map.confidence[center] > 0.9);
        let (dx, dy) = map.along[center];
        assert!((dx * 0.8 + dy * 0.6).abs() < 0.05, "{dx} {dy}");
        assert_eq!(map.confidence[80 * WIDTH + 30], 0.0);
        let flat = ProtectionMap::new(&cells(|_, _| 0.1), NOISE);
        assert!(flat.confidence.iter().all(|confidence| *confidence == 0.0));
    }

    #[test]
    fn restoring_recovers_edges_but_neither_noise_nor_flat_areas() {
        let truth = cells(step(0.1, 0.5));
        let blurred = cells(step(0.1, 2.0));
        let mut noisy = cells(step(0.1, 0.5));
        let mut state = 7_u64;
        for plane in &mut noisy.planes {
            for value in plane {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                let uniform = (state >> 40) as f32 / (1_u64 << 24) as f32 - 0.5;
                *value += uniform * 12.0_f32.sqrt() * (0.005 * *value + 0.0001).sqrt();
            }
        }
        let map = ProtectionMap::new(&blurred, NOISE);
        let mut result = cells(step(0.1, 2.0));
        map.restore(&mut result, &noisy, NOISE);
        let error = |cells: &Cells| -> f32 {
            let squares = |i: usize| (cells.brightness(i) - truth.brightness(i)).powi(2);
            // Whole averages fit around these cells.
            (30..HEIGHT - 30)
                .flat_map(|y| (60..140).map(move |x| y * WIDTH + x))
                .map(squares)
                .sum()
        };
        assert!(error(&result) < error(&blurred) * 0.6);
        for y in 0..HEIGHT {
            assert_eq!(result.planes[1][y * WIDTH], blurred.planes[1][y * WIDTH]);
        }
        // Colors stay the same.
        let center = 80 * WIDTH + 100;
        let ratio = result.planes[3][center] / result.planes[0][center];
        assert!((ratio - 1.5).abs() < 1e-3);
    }
}
