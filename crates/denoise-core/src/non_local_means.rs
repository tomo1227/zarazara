use crate::Error;
use crate::bilateral::MIN_GUIDE_RANGE;
use crate::multiscale::{Band, Input, Kernel, Sample, Scale};

const SEARCH: usize = 3;
const PATCH: usize = 1;
/// Distance that rules a patch out when its alpha differs.
const MISMATCH: f32 = 1e6;

/// Average over a 7x7 search window weighted by 3x3 patch similarity.
pub(super) struct NonLocalMeans {
    pub detail_preservation: f32,
}

impl Kernel for NonLocalMeans {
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
        let strictness = 5.0 - 3.0 * self.detail_preservation;
        let ranges = scale.sigma.map(|sigma| (sigma * strictness).max(1e-6));
        let inverse = |range: f32| 1.0 / (range * range);
        let scales = ranges.map(inverse);
        let guide = inverse(ranges[0].max(MIN_GUIDE_RANGE));
        // Two noisy patches differ by 2 sigma^2 even when their content matches.
        let bias = scale.sigma.map(|sigma| 2.0 * sigma * sigma);
        let filter_luma = scale.active[0];
        Ok(input.bands(
            SEARCH + PATCH,
            |band, out| filter_band(band, out, scales, guide, bias, filter_luma),
            finish,
        ))
    }
}

fn filter_band(
    band: &Band,
    out: &mut [[f32; 3]],
    scales: [f32; 3],
    guide: f32,
    bias: [f32; 3],
    filter_luma: bool,
) {
    let (width, height) = (band.width, band.height);
    let mut sums = vec![[0.0_f32; 3]; out.len()];
    let mut weights = vec![[0.0_f32; 2]; out.len()];
    // Squared differences with a one pixel border, shared by overlapping patches.
    let stride = width + 2 * PATCH;
    let mut differences = vec![[0.0_f32; 3]; stride * (band.rows + 2 * PATCH)];
    let mut columns = vec![[0.0_f32; 3]; stride];
    let search = SEARCH as isize;
    let clamp = |v: isize, len: usize| v.clamp(0, len as isize - 1) as usize;
    for oy in -search..=search {
        for ox in -search..=search {
            for (i, difference) in differences.iter_mut().enumerate() {
                let x = (i % stride) as isize - PATCH as isize;
                let y = (band.first + i / stride) as isize - PATCH as isize;
                let a = band.at(clamp(x, width), clamp(y, height));
                let b = band.at(clamp(x + ox, width), clamp(y + oy, height));
                *difference = if a[3] == b[3] {
                    std::array::from_fn(|c| (a[c] - b[c]).powi(2))
                } else {
                    [MISMATCH; 3]
                };
            }
            for row in 0..band.rows {
                let Some(ny) = (band.first + row).checked_add_signed(oy) else {
                    continue;
                };
                if ny >= height {
                    continue;
                }
                for (x, column) in columns.iter_mut().enumerate() {
                    let [a, b, c] = [0, 1, 2].map(|r| differences[(row + r) * stride + x]);
                    *column = std::array::from_fn(|i| a[i] + b[i] + c[i]);
                }
                for x in 0..width {
                    let Some(nx) = x.checked_add_signed(ox).filter(|nx| *nx < width) else {
                        continue;
                    };
                    let distance: [f32; 3] = std::array::from_fn(|c| {
                        let sum = columns[x][c] + columns[x + 1][c] + columns[x + 2][c];
                        (sum / 9.0 - bias[c]).max(0.0)
                    });
                    let i = row * width + x;
                    let p = band.at(nx, ny);
                    if filter_luma {
                        let weight = (-distance[0] * scales[0]).exp();
                        sums[i][0] += p[0] * weight;
                        weights[i][0] += weight;
                    }
                    let weight =
                        (-distance[0] * guide - distance[1] * scales[1] - distance[2] * scales[2])
                            .exp();
                    sums[i][1] += p[1] * weight;
                    sums[i][2] += p[2] * weight;
                    weights[i][1] += weight;
                }
            }
        }
    }
    for (i, out) in out.iter_mut().enumerate() {
        let center = band.at(i % width, band.first + i / width);
        let [luma, chroma] = weights[i];
        *out = [
            if filter_luma {
                sums[i][0] / luma
            } else {
                center[0]
            },
            sums[i][1] / chroma,
            sums[i][2] / chroma,
        ];
    }
}
