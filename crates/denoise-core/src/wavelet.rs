use crate::Error;
use crate::multiscale::{Input, Kernel, Sample, Scale};

/// Translation-invariant Haar soft thresholding. Each pyramid level holds one
/// scale; averaging all four block alignments avoids visible block borders.
pub(super) struct Wavelet {
    pub detail_preservation: f32,
}

impl Kernel for Wavelet {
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
        let factor = 4.5 - 3.0 * self.detail_preservation;
        let thresholds: [f32; 3] = std::array::from_fn(|c| {
            if scale.active[c] {
                scale.sigma[c] * factor
            } else {
                0.0
            }
        });
        Ok(input.pixels(
            1,
            |band, x, y| {
                let center = band.at(x, y);
                let columns = [x.saturating_sub(1), (x + 1).min(band.width - 1)];
                let rows = [y.saturating_sub(1), (y + 1).min(band.height - 1)];
                let mut filtered = [0.0; 3];
                for ny in rows {
                    for nx in columns {
                        let [beside, across, diagonal] =
                            [band.at(nx, y), band.at(x, ny), band.at(nx, ny)];
                        for c in 0..3 {
                            filtered[c] += shrink_block(
                                [center[c], beside[c], across[c], diagonal[c]],
                                thresholds[c],
                            );
                        }
                    }
                }
                filtered.map(|sum| sum * 0.25)
            },
            finish,
        ))
    }
}

/// Shrink the detail coefficients of an orthonormal 2x2 Haar block and
/// reconstruct its first pixel.
fn shrink_block([a, b, c, d]: [f32; 4], threshold: f32) -> f32 {
    let soft = |v: f32| v.signum() * (v.abs() - threshold).max(0.0);
    let average = (a + b + c + d) * 0.5;
    let details =
        soft((a - b + c - d) * 0.5) + soft((a + b - c - d) * 0.5) + soft((a - b - c + d) * 0.5);
    (average + details) * 0.5
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn block_without_threshold_is_unchanged_and_large_threshold_averages() {
        let block = [0.7, 0.1, 0.4, 0.2];
        assert!((shrink_block(block, 0.0) - 0.7).abs() < 1e-6);
        assert!((shrink_block(block, 10.0) - 0.35).abs() < 1e-6);
    }
}
