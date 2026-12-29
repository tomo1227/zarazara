use crate::Error;
use crate::multiscale::{Input, Kernel, Sample, Scale};

const RADIUS: usize = 2;
const WINDOW: usize = (2 * RADIUS + 1) * (2 * RADIUS + 1);
/// Width, in noise sigmas, of the change accepted at coarse levels.
const COARSE_GATE: f32 = 2.0;

/// 5x5 median. Full resolution replaces every pixel, which removes impulses;
/// coarse levels only accept noise-sized changes, so structure survives.
pub(super) struct Median;

impl Kernel for Median {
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
        let (sigma, active, level) = (scale.sigma, scale.active, scale.level);
        Ok(input.pixels(
            RADIUS,
            |band, x, y| {
                let center = band.at(x, y);
                let mut filtered = [center[0], center[1], center[2]];
                if center[3] == 0.0 {
                    return filtered;
                }
                let mut values = [[0.0_f32; WINDOW]; 3];
                let mut count = 0;
                for (_, _, p) in band.window(x, y, RADIUS) {
                    if p[3] > 0.0 {
                        for c in 0..3 {
                            values[c][count] = p[c];
                        }
                        count += 1;
                    }
                }
                for c in 0..3 {
                    if !active[c] || (level > 0 && sigma[c] == 0.0) {
                        continue;
                    }
                    let median = *values[c][..count]
                        .select_nth_unstable_by(count / 2, f32::total_cmp)
                        .1;
                    let delta = median - center[c];
                    let accepted = if level == 0 {
                        1.0
                    } else {
                        (-0.5 * (delta / (COARSE_GATE * sigma[c])).powi(2)).exp()
                    };
                    filtered[c] += delta * accepted;
                }
                filtered
            },
            finish,
        ))
    }
}
