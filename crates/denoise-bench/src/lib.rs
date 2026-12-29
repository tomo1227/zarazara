use image::Rgb32FImage;

#[derive(Debug)]
pub struct Metrics {
    pub mse: f64,
    /// `None` represents infinite PSNR for identical images.
    pub psnr_db: Option<f64>,
    pub ssim: f64,
    /// Mean squared error of horizontal and vertical luma differences.
    /// `None` represents an image without adjacent pixels.
    pub gradient_mse: Option<f64>,
    /// Mean CIE76 color difference, assuming sRGB with a D65 reference white.
    pub delta_e76_mean: f64,
}

/// Compute RGB mean squared error for equal-sized normalized images.
pub fn mean_squared_error(
    reference: &Rgb32FImage,
    candidate: &Rgb32FImage,
) -> Result<f64, &'static str> {
    if reference.dimensions() != candidate.dimensions() {
        return Err("image dimensions differ");
    }
    if reference.width() == 0 || reference.height() == 0 {
        return Err("images must not be empty");
    }
    if reference
        .as_raw()
        .iter()
        .chain(candidate.as_raw())
        .any(|v| !v.is_finite() || !(0.0..=1.0).contains(v))
    {
        return Err("image samples must be finite and in the range 0..=1");
    }
    Ok(reference
        .as_raw()
        .iter()
        .zip(candidate.as_raw())
        .map(|(a, b)| (f64::from(*a) - f64::from(*b)).powi(2))
        .sum::<f64>()
        / reference.as_raw().len() as f64)
}

/// Evaluate equal-sized, opaque images in normalized display-referred RGB.
/// SSIM is computed on luma with an 11x11 Gaussian window and edge replication.
/// Delta E assumes sRGB input and uses D65 as the CIELAB reference white.
pub fn evaluate(reference: &Rgb32FImage, candidate: &Rgb32FImage) -> Result<Metrics, &'static str> {
    let mse = mean_squared_error(reference, candidate)?;
    let (width, height) = reference.dimensions();
    let width = width as usize;
    let height = height as usize;
    let delta_e76_mean = reference
        .pixels()
        .zip(candidate.pixels())
        .map(|(a, b)| {
            let a = srgb_to_lab(a.0);
            let b = srgb_to_lab(b.0);
            ((a[0] - b[0]).powi(2) + (a[1] - b[1]).powi(2) + (a[2] - b[2]).powi(2)).sqrt()
        })
        .sum::<f64>()
        / (width * height) as f64;
    let mut gradient_error = 0.0;
    let mut gradient_count = 0_u64;
    for y in 0..height {
        for x in 0..width {
            let index = y * width + x;
            for neighbor in [
                (x + 1 < width).then_some(index + 1),
                (y + 1 < height).then_some(index + width),
            ]
            .into_iter()
            .flatten()
            {
                let reference_difference = luma(reference, neighbor) - luma(reference, index);
                let candidate_difference = luma(candidate, neighbor) - luma(candidate, index);
                gradient_error += (reference_difference - candidate_difference).powi(2);
                gradient_count += 1;
            }
        }
    }
    let kernel = gaussian_kernel();
    let mut rows: Vec<_> = (0_usize..11)
        .map(|k| {
            horizontal_moments(
                reference,
                candidate,
                width,
                k.saturating_sub(5).min(height - 1),
                &kernel,
            )
        })
        .collect();
    let mut first = 0;
    let mut total = 0.0;
    for y in 0..height {
        for (x, _) in rows[first].iter().enumerate() {
            let mut moments = [0.0; 5];
            for (k, weight) in kernel.iter().enumerate() {
                let values = rows[(first + k) % 11][x];
                for channel in 0..5 {
                    moments[channel] += weight * values[channel];
                }
            }
            let [mx, my, mxx, myy, mxy] = moments;
            let variance_x = (mxx - mx * mx).max(0.0);
            let variance_y = (myy - my * my).max(0.0);
            let covariance = mxy - mx * my;
            total += ((2.0 * mx * my + 0.0001) * (2.0 * covariance + 0.0009))
                / ((mx * mx + my * my + 0.0001) * (variance_x + variance_y + 0.0009));
        }
        if y + 1 < height {
            let next_row = y.saturating_add(6).min(height - 1);
            rows[first] = horizontal_moments(reference, candidate, width, next_row, &kernel);
            first = (first + 1) % 11;
        }
    }
    Ok(Metrics {
        mse,
        psnr_db: (mse > 0.0).then(|| 10.0 * (1.0 / mse).log10()),
        ssim: total / (width * height) as f64,
        gradient_mse: (gradient_count > 0).then(|| gradient_error / gradient_count as f64),
        delta_e76_mean,
    })
}

fn srgb_to_lab(rgb: [f32; 3]) -> [f64; 3] {
    let [r, g, b] = rgb.map(|value| {
        let value = f64::from(value);
        if value <= 0.04045 {
            value / 12.92
        } else {
            ((value + 0.055) / 1.055).powf(2.4)
        }
    });
    let xyz = [
        (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047,
        0.2126729 * r + 0.7151522 * g + 0.0721750 * b,
        (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883,
    ];
    let [x, y, z] = xyz.map(|value| {
        if value > 216.0 / 24389.0 {
            value.cbrt()
        } else {
            (24389.0 / 27.0 * value + 16.0) / 116.0
        }
    });
    [116.0 * y - 16.0, 500.0 * (x - y), 200.0 * (y - z)]
}

fn luma(image: &Rgb32FImage, index: usize) -> f64 {
    let samples = &image.as_raw()[index * 3..][..3];
    0.299 * f64::from(samples[0]) + 0.587 * f64::from(samples[1]) + 0.114 * f64::from(samples[2])
}

fn gaussian_kernel() -> [f64; 11] {
    let mut kernel = [0.0_f64; 11];
    for (i, weight) in kernel.iter_mut().enumerate() {
        let distance = i as f64 - 5.0;
        *weight = (-distance * distance / (2.0 * 1.5_f64.powi(2))).exp();
    }
    let sum: f64 = kernel.iter().sum();
    for weight in &mut kernel {
        *weight /= sum;
    }
    kernel
}

fn horizontal_moments(
    reference: &Rgb32FImage,
    candidate: &Rgb32FImage,
    width: usize,
    row: usize,
    kernel: &[f64; 11],
) -> Vec<[f64; 5]> {
    let mut output = vec![[0.0; 5]; width];
    for (x, moments) in output.iter_mut().enumerate() {
        for (k, weight) in kernel.iter().enumerate() {
            let nx = x.saturating_add(k).saturating_sub(5).min(width - 1);
            let index = row * width + nx;
            let a = luma(reference, index);
            let b = luma(candidate, index);
            for (destination, value) in moments.iter_mut().zip([a, b, a * a, b * b, a * b]) {
                *destination += weight * value;
            }
        }
    }
    output
}
