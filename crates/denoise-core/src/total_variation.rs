use crate::Error;
use crate::multiscale::{Input, Kernel, Sample, Scale};
use rayon::prelude::*;

const ITERATIONS: usize = 80;
const STEP: f32 = 0.25;

/// Rudin-Osher-Fatemi total variation solved by a primal-dual iteration.
pub(super) struct TotalVariation {
    pub detail_preservation: f32,
}

impl Kernel for TotalVariation {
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
        let detail_factor = 1.0 - 0.35 * self.detail_preservation;
        let lambda: [f32; 3] = std::array::from_fn(|c| {
            if scale.active[c] {
                scale.sigma[c] * detail_factor
            } else {
                0.0
            }
        });
        let source: Vec<[f32; 3]> = (0..input.width * input.height)
            .into_par_iter()
            .map(|i| {
                let [y, cb, cr, _] = input.corrected(i);
                [y, cb, cr]
            })
            .collect();
        let mut primal = source.clone();
        let mut extrapolated = source.clone();
        let mut dual = vec![[[0.0_f32; 2]; 3]; source.len()];
        let width = input.width;
        let height = input.height;

        for iteration in 0..ITERATIONS {
            dual.par_iter_mut().enumerate().for_each(|(i, dual)| {
                let x = i % width;
                let y = i / width;
                for channel in 0..3 {
                    let gx = if x + 1 < width {
                        extrapolated[i + 1][channel] - extrapolated[i][channel]
                    } else {
                        0.0
                    };
                    let gy = if y + 1 < height {
                        extrapolated[i + width][channel] - extrapolated[i][channel]
                    } else {
                        0.0
                    };
                    let px = dual[channel][0] + STEP * gx;
                    let py = dual[channel][1] + STEP * gy;
                    let magnitude = px.hypot(py);
                    let scale = if magnitude > lambda[channel] {
                        lambda[channel] / magnitude
                    } else {
                        1.0
                    };
                    dual[channel] = [px * scale, py * scale];
                }
            });
            primal
                .par_iter_mut()
                .zip(extrapolated.par_iter_mut())
                .enumerate()
                .for_each(|(i, (value, extrapolated))| {
                    let x = i % width;
                    let y = i / width;
                    for channel in 0..3 {
                        let left = if x == 0 { 0.0 } else { dual[i - 1][channel][0] };
                        let above = if y == 0 {
                            0.0
                        } else {
                            dual[i - width][channel][1]
                        };
                        let divergence = dual[i][channel][0] - left + dual[i][channel][1] - above;
                        let updated = (value[channel] + STEP * (divergence + source[i][channel]))
                            / (1.0 + STEP);
                        extrapolated[channel] = 2.0 * updated - value[channel];
                        value[channel] = updated;
                    }
                });
            (scale.progress)((iteration + 1) as f32 / ITERATIONS as f32);
        }
        drop((extrapolated, dual, source));
        Ok(primal
            .into_par_iter()
            .enumerate()
            .map(|(i, filtered)| finish(i, input.original(i), filtered))
            .collect())
    }
}
