use crate::multiscale::{Input, Kernel, Sample, Scale, haar_details, median};
use crate::{Error, components};
use rayon::prelude::*;

/// Side of the square RGB tiles handed to a network.
pub const TILE_SIDE: usize = 512;
/// Context around the part of a tile that is kept. Covers the receptive field
/// of DnCNN and FFDNet. DRUNet sees further, but its tiles still join within
/// about a tenth of an 8-bit step on average.
pub const TILE_MARGIN: usize = 24;
const CORE: usize = TILE_SIDE - 2 * TILE_MARGIN;

/// Denoise one interleaved RGB tile of [`TILE_SIDE`] squared pixels in place,
/// given the noise standard deviation of its RGB values.
pub type NetworkFn<'a> = &'a dyn Fn(&mut [f32], f32) -> Result<(), Error>;

/// How a network learns the noise level.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoiseInput {
    /// Uses the sigma it is given, so that sigma controls the strength.
    Given,
    /// Judges the noise by itself and ignores the sigma.
    Blind,
}

/// Width, in noise sigmas, of the change accepted from a blind network at
/// coarse levels, where it cannot tell texture from noise.
const BLIND_GATE: f32 = 3.0;
/// Ratio of horizontal to diagonal noise above which neighboring pixels count
/// as correlated. White noise gives 1; a demosaiced photo close to 2.
const CORRELATED_RATIO: f32 = 1.3;
/// Levels where demosaicing correlates noise; beyond, a high ratio is texture.
const CORRELATED_LEVELS: usize = 2;

/// A network trained on white Gaussian noise, evaluated outside this crate.
pub(super) struct Network<'a> {
    pub infer: NetworkFn<'a>,
    pub noise_input: NoiseInput,
    pub detail_preservation: f32,
}

impl Kernel for Network<'_> {
    const MIN_SIDE: usize = 16;
    const DIRECTIONAL_NOISE: bool = true;

    fn filter<S, T, F>(
        &self,
        input: &Input<'_, S>,
        scale: &Scale<'_>,
        finish: F,
    ) -> Result<Vec<T>, Error>
    where
        S: Fn(usize) -> Sample + Sync,
        T: Copy + Default + Send,
        F: Fn(usize, Sample, [f32; 3]) -> T + Sync,
    {
        let (width, height) = (input.width, input.height);
        // Above 1, since correlated noise is harder to tell from detail than
        // the white noise the networks were trained on.
        let sigma = rgb_sigma(scale.sigma) * (2.65 - 1.5 * self.detail_preservation);
        let gate = (self.noise_input == NoiseInput::Blind && scale.level > 0)
            .then(|| scale.sigma.map(|sigma| (sigma * BLIND_GATE).max(1e-6)));
        let filter_luma = scale.active[0];
        // A blind network keeps correlated noise as if it were texture. Taking
        // every other pixel separates neighbors, which makes it look white.
        let stride = if self.noise_input == NoiseInput::Blind
            && scale.level < CORRELATED_LEVELS
            && width.min(height) >= 2 * Self::MIN_SIDE
            && noise_correlation(input) > CORRELATED_RATIO
        {
            2
        } else {
            1
        };
        let phases: Vec<Phase> = (0..stride * stride)
            .map(|i| Phase::new(width, height, stride, i % stride, i / stride))
            .collect();
        let total: usize = phases.iter().map(Phase::tiles).sum();
        let mut done = 0;
        let mut denoised = vec![[0.0_f32; 3]; width * height];
        let mut tile = vec![0.0_f32; TILE_SIDE * TILE_SIDE * 3];
        for phase in &phases {
            for index in 0..phase.tiles() {
                phase.read(input, index, &mut tile);
                (self.infer)(&mut tile, sigma)?;
                if tile.iter().any(|value| !value.is_finite()) {
                    return Err(Error("the network returned a non-finite pixel".into()));
                }
                phase.write(&tile, index, &mut denoised);
                done += 1;
                (scale.progress)(done as f32 / total as f32);
            }
        }
        Ok(denoised
            .into_par_iter()
            .enumerate()
            .map(|(i, mut filtered)| {
                let before = input.corrected(i);
                if let Some(gate) = gate {
                    for c in 0..3 {
                        let delta = filtered[c] - before[c];
                        let accepted = (-0.5 * (delta / gate[c]).powi(2)).exp();
                        filtered[c] = before[c] + delta * accepted;
                    }
                }
                if !filter_luma {
                    filtered[0] = before[0];
                }
                finish(i, input.original(i), filtered)
            })
            .collect())
    }
}

/// Every `stride`-th pixel of an image, starting at (`x`, `y`).
struct Phase {
    image_width: usize,
    stride: usize,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
}

impl Phase {
    fn new(width: usize, height: usize, stride: usize, x: usize, y: usize) -> Self {
        Self {
            image_width: width,
            stride,
            x,
            y,
            width: (width - x).div_ceil(stride),
            height: (height - y).div_ceil(stride),
        }
    }

    fn tiles(&self) -> usize {
        self.width.div_ceil(CORE) * self.height.div_ceil(CORE)
    }

    fn origin(&self, tile: usize) -> (usize, usize) {
        let columns = self.width.div_ceil(CORE);
        (tile % columns * CORE, tile / columns * CORE)
    }

    fn index(&self, x: usize, y: usize) -> usize {
        (y * self.stride + self.y) * self.image_width + x * self.stride + self.x
    }

    fn read<S: Fn(usize) -> Sample + Sync>(
        &self,
        input: &Input<'_, S>,
        index: usize,
        tile: &mut [f32],
    ) {
        let (left, top) = self.origin(index);
        tile.par_chunks_mut(TILE_SIDE * 3)
            .enumerate()
            .for_each(|(ty, row)| {
                let y = mirror(top + ty, self.height);
                for (tx, rgb) in row.as_chunks_mut::<3>().0.iter_mut().enumerate() {
                    let x = mirror(left + tx, self.width);
                    let [luma, cb, cr, _] = input.corrected(self.index(x, y));
                    let (r, b) = (luma + cr, luma + cb);
                    *rgb = [r, (luma - 0.299 * r - 0.114 * b) / 0.587, b];
                }
            });
    }

    fn write(&self, tile: &[f32], index: usize, output: &mut [[f32; 3]]) {
        let (left, top) = self.origin(index);
        for y in top..(top + CORE).min(self.height) {
            for x in left..(left + CORE).min(self.width) {
                let t = ((y - top + TILE_MARGIN) * TILE_SIDE + x - left + TILE_MARGIN) * 3;
                output[self.index(x, y)] = components([tile[t], tile[t + 1], tile[t + 2], 1.0]);
            }
        }
    }
}

/// Image coordinate for a tile coordinate that is [`TILE_MARGIN`] too large.
/// Reflects at the borders: repeating the last pixel instead would show the
/// network noise that looks like stripes.
fn mirror(position: usize, length: usize) -> usize {
    let period = 2 * length;
    let folded = (position as isize - TILE_MARGIN as isize).rem_euclid(period as isize) as usize;
    folded.min(period - 1 - folded)
}

/// Horizontal relative to diagonal luma noise.
fn noise_correlation<S: Fn(usize) -> Sample + Sync>(input: &Input<'_, S>) -> f32 {
    const MAX_SAMPLES: usize = 200_000;
    let (columns, rows) = (input.width / 2, input.height / 2);
    let (mut horizontal, mut diagonal): (Vec<f32>, Vec<f32>) = (0..columns * rows)
        .into_par_iter()
        .step_by((columns * rows).div_ceil(MAX_SAMPLES))
        .map(|block| {
            let i = block / columns * 2 * input.width + block % columns * 2;
            let pixels = [i, i + 1, i + input.width, i + input.width + 1];
            let details = haar_details(pixels.map(|i| input.corrected(i)[0]));
            (details[0].abs(), details[2].abs())
        })
        .unzip();
    median(&mut horizontal) / median(&mut diagonal).max(1e-6)
}

/// Root mean square noise of R, G and B from luma and color-difference noise.
fn rgb_sigma([luma, cb, cr]: [f32; 3]) -> f32 {
    let (luma, cb, cr) = (luma * luma, cb * cb, cr * cr);
    let red = luma + cr;
    let blue = luma + cb;
    let green = luma + (0.299_f32 / 0.587).powi(2) * cr + (0.114_f32 / 0.587).powi(2) * cb;
    ((red + green + blue) / 3.0).sqrt()
}
