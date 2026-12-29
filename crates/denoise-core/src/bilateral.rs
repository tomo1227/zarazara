use crate::Error;
use crate::multiscale::{Input, Kernel, Sample, Scale};

const RADIUS: usize = 2;
const WINDOW: usize = 2 * RADIUS + 1;
/// Smallest luma range guiding chroma, above 8-bit rounding noise.
pub(super) const MIN_GUIDE_RANGE: f32 = 1.0 / 512.0;

/// Edge-preserving average over a 5x5 window.
pub(super) struct Bilateral {
    pub detail_preservation: f32,
}

impl Kernel for Bilateral {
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
        let spatial: [[f32; WINDOW]; WINDOW] = std::array::from_fn(|y| {
            std::array::from_fn(|x| {
                let (dx, dy) = (x.abs_diff(RADIUS) as f32, y.abs_diff(RADIUS) as f32);
                (-(dx * dx + dy * dy) / 4.5).exp()
            })
        });
        let strictness = 5.0 - 3.0 * self.detail_preservation;
        let ranges = scale.sigma.map(|sigma| (sigma * strictness).max(1e-6));
        let inverse = |range: f32| 1.0 / (2.0 * range * range);
        let [luma_scale, cb_scale, cr_scale] = ranges.map(inverse);
        let guide_scale = inverse(ranges[0].max(MIN_GUIDE_RANGE));
        let filter_luma = scale.active[0];
        Ok(input.pixels(
            RADIUS,
            |band, x, y| {
                let center = band.at(x, y);
                let mut filtered = [center[0], center[1], center[2]];
                if center[3] == 0.0 {
                    return filtered;
                }
                let mut luma_sum = 0.0;
                let mut luma_weight = 0.0;
                let mut chroma_sum = [0.0; 2];
                let mut chroma_weight = 0.0;
                for ny in y.saturating_sub(RADIUS)..(y + RADIUS + 1).min(band.height) {
                    for nx in x.saturating_sub(RADIUS)..(x + RADIUS + 1).min(band.width) {
                        let p = band.at(nx, ny);
                        let near = spatial[ny + RADIUS - y][nx + RADIUS - x] * p[3];
                        let [dy, db, dr] = [0, 1, 2].map(|c| (p[c] - center[c]).powi(2));
                        if filter_luma {
                            let weight = near * (-dy * luma_scale).exp();
                            luma_sum += p[0] * weight;
                            luma_weight += weight;
                        }
                        let weight =
                            near * (-dy * guide_scale - db * cb_scale - dr * cr_scale).exp();
                        chroma_sum[0] += p[1] * weight;
                        chroma_sum[1] += p[2] * weight;
                        chroma_weight += weight;
                    }
                }
                if filter_luma {
                    filtered[0] = luma_sum / luma_weight;
                }
                filtered[1] = chroma_sum[0] / chroma_weight;
                filtered[2] = chroma_sum[1] / chroma_weight;
                filtered
            },
            finish,
        ))
    }
}
