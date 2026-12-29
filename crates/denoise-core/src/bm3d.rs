use crate::Error;
use crate::multiscale::{Input, Kernel, Sample, Scale};
use bm3d_core::{Bm3dConfig, RingRemovalMode, bm3d_ring_artifact_removal};
use ndarray::Array2;
use rayon::prelude::*;

/// Stride between reference patches, and between candidates in the search.
/// Sparser than the library defaults (4 and 1): about three times faster, and
/// skipping adjacent candidates avoids matching correlated noise to itself.
const STEP: usize = 6;
const SEARCH_STEP: usize = 2;

/// BM3D applied to luma and each color difference separately.
pub(super) struct Bm3d {
    pub detail_preservation: f32,
}

impl Kernel for Bm3d {
    const MIN_SIDE: usize = 8;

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
        let size = input.width * input.height;
        let mut pixels: Vec<[f32; 3]> = (0..size)
            .into_par_iter()
            .map(|i| {
                let [y, cb, cr, _] = input.corrected(i);
                [y, cb, cr]
            })
            .collect();
        for channel in 0..3 {
            let sigma = scale.sigma[channel] * (2.25 - 1.5 * self.detail_preservation);
            if !scale.active[channel] || sigma == 0.0 {
                continue;
            }
            let values: Vec<f32> = pixels.iter().map(|pixel| pixel[channel]).collect();
            let min = values.iter().copied().fold(f32::INFINITY, f32::min);
            let max = values.iter().copied().fold(f32::NEG_INFINITY, f32::max);
            let range = max - min;
            if range <= 1e-10 || sigma / range <= 1e-6 {
                continue;
            }
            let normalized_sigma = sigma / range;
            if !normalized_sigma.is_finite() {
                return Err(Error(
                    "BM3D noise sigma overflows relative to the image channel range".into(),
                ));
            }
            let plane = Array2::from_shape_vec((input.height, input.width), values)
                .map_err(|error| Error(format!("BM3D input dimensions: {error}").into()))?;
            let config = Bm3dConfig {
                sigma_random: normalized_sigma,
                step_size: STEP,
                search_step: Some(SEARCH_STEP),
                ..Bm3dConfig::default()
            };
            let filtered =
                bm3d_ring_artifact_removal(plane.view(), RingRemovalMode::Generic, &config)
                    .map_err(|error| Error(format!("BM3D failed: {error}").into()))?;
            for (pixel, &value) in pixels.iter_mut().zip(filtered.iter()) {
                if !value.is_finite() {
                    return Err(Error("BM3D returned a non-finite pixel".into()));
                }
                pixel[channel] = value;
            }
            // bm3d_core has no progress hooks, so report whole channels.
            (scale.progress)((channel + 1) as f32 / 3.0);
        }
        Ok(pixels
            .into_par_iter()
            .enumerate()
            .map(|(i, filtered)| finish(i, input.original(i), filtered))
            .collect())
    }
}
