use image::{Rgb, Rgb32FImage};

#[test]
fn identical_images_have_perfect_ssim_and_infinite_psnr() {
    let image = Rgb32FImage::from_pixel(4, 3, Rgb([0.3, 0.5, 0.8]));
    let metrics = denoise_bench::evaluate(&image, &image).unwrap();
    assert_eq!(metrics.mse, 0.0);
    assert_eq!(metrics.psnr_db, None);
    assert!((metrics.ssim - 1.0).abs() < 1e-10);
    assert_eq!(metrics.gradient_mse, Some(0.0));
    assert_eq!(metrics.delta_e76_mean, 0.0);
}

#[test]
fn delta_e76_uses_srgb_and_d65() {
    let black = Rgb32FImage::from_pixel(1, 1, Rgb([0.0; 3]));
    let white = Rgb32FImage::from_pixel(1, 1, Rgb([1.0; 3]));
    let mid_gray = Rgb32FImage::from_pixel(1, 1, Rgb([128.0 / 255.0; 3]));
    let red = Rgb32FImage::from_pixel(1, 1, Rgb([1.0, 0.0, 0.0]));
    let green = Rgb32FImage::from_pixel(1, 1, Rgb([0.0, 1.0, 0.0]));
    let black_white = denoise_bench::evaluate(&black, &white).unwrap();
    assert!((black_white.delta_e76_mean - 100.0).abs() < 0.001);
    let black_gray = denoise_bench::evaluate(&black, &mid_gray).unwrap();
    assert!((black_gray.delta_e76_mean - 53.585).abs() < 0.01);
    let red_green = denoise_bench::evaluate(&red, &green).unwrap();
    assert!((red_green.delta_e76_mean - 170.565).abs() < 0.01);
    let reversed = denoise_bench::evaluate(&green, &red).unwrap();
    assert_eq!(red_green.delta_e76_mean, reversed.delta_e76_mean);
    let mixed = Rgb32FImage::from_fn(
        2,
        1,
        |x, _| {
            if x == 0 { Rgb([0.0; 3]) } else { Rgb([1.0; 3]) }
        },
    );
    let both_white = Rgb32FImage::from_pixel(2, 1, Rgb([1.0; 3]));
    assert!(
        (denoise_bench::evaluate(&mixed, &both_white)
            .unwrap()
            .delta_e76_mean
            - 50.0)
            .abs()
            < 0.001
    );
}

#[test]
fn gradient_error_detects_lost_and_added_edges() {
    let step = Rgb32FImage::from_fn(2, 2, |x, _| Rgb([if x == 0 { 0.25 } else { 0.75 }; 3]));
    let flat = Rgb32FImage::from_pixel(2, 2, Rgb([0.5; 3]));
    for (reference, candidate) in [(&step, &flat), (&flat, &step)] {
        let metrics = denoise_bench::evaluate(reference, candidate).unwrap();
        assert!((metrics.gradient_mse.unwrap() - 0.125).abs() < 1e-10);
    }
    let single = Rgb32FImage::from_pixel(1, 1, Rgb([0.5; 3]));
    assert_eq!(
        denoise_bench::evaluate(&single, &single)
            .unwrap()
            .gradient_mse,
        None
    );
}
#[test]
fn psnr_matches_known_difference_and_ssim_decreases() {
    let reference = Rgb32FImage::from_pixel(12, 12, Rgb([0.5; 3]));
    let candidate = Rgb32FImage::from_pixel(12, 12, Rgb([0.4; 3]));
    let metrics = denoise_bench::evaluate(&reference, &candidate).unwrap();
    assert_eq!(
        denoise_bench::mean_squared_error(&reference, &candidate).unwrap(),
        metrics.mse
    );
    assert!((metrics.psnr_db.unwrap() - 20.0).abs() < 1e-4);
    assert!(metrics.ssim < 1.0);
}

#[test]
fn dimensions_and_nonfinite_samples_are_rejected() {
    let reference = Rgb32FImage::from_pixel(2, 2, Rgb([0.5; 3]));
    let wrong_size = Rgb32FImage::from_pixel(1, 1, Rgb([0.5; 3]));
    let bad_value = Rgb32FImage::from_pixel(2, 2, Rgb([f32::NAN; 3]));
    assert!(denoise_bench::evaluate(&reference, &wrong_size).is_err());
    assert!(denoise_bench::evaluate(&reference, &bad_value).is_err());
    assert!(denoise_bench::mean_squared_error(&reference, &wrong_size).is_err());
    assert!(denoise_bench::mean_squared_error(&reference, &bad_value).is_err());
}

#[test]
fn local_ssim_matches_direct_two_dimensional_calculation() {
    let reference = Rgb32FImage::from_fn(4, 3, |x, y| {
        let value = (x + y * 4) as f32 / 12.0;
        Rgb([value; 3])
    });
    let candidate = Rgb32FImage::from_fn(4, 3, |x, y| {
        let value = (x * 2 + y * 3) as f32 / 15.0;
        Rgb([value; 3])
    });
    let mut weights = [0.0; 11];
    for (i, weight) in weights.iter_mut().enumerate() {
        *weight = (-((i as f64 - 5.0).powi(2)) / (2.0 * 1.5_f64.powi(2))).exp();
    }
    let sum: f64 = weights.iter().sum();
    weights.iter_mut().for_each(|weight| *weight /= sum);
    let mut expected = 0.0;
    for y in 0..3_usize {
        for x in 0..4_usize {
            let mut moments = [0.0; 5];
            for (ky, wy) in weights.iter().enumerate() {
                for (kx, wx) in weights.iter().enumerate() {
                    let nx = x.saturating_add(kx).saturating_sub(5).min(3) as u32;
                    let ny = y.saturating_add(ky).saturating_sub(5).min(2) as u32;
                    let a = f64::from(reference.get_pixel(nx, ny)[0]);
                    let b = f64::from(candidate.get_pixel(nx, ny)[0]);
                    for (moment, value) in moments.iter_mut().zip([a, b, a * a, b * b, a * b]) {
                        *moment += wx * wy * value;
                    }
                }
            }
            let [a, b, aa, bb, ab] = moments;
            expected += ((2.0 * a * b + 0.0001) * (2.0 * (ab - a * b) + 0.0009))
                / ((a * a + b * b + 0.0001)
                    * ((aa - a * a).max(0.0) + (bb - b * b).max(0.0) + 0.0009));
        }
    }
    let actual = denoise_bench::evaluate(&reference, &candidate)
        .unwrap()
        .ssim;
    assert!((actual - expected / 12.0).abs() < 1e-10);
}
