use std::cell::RefCell;

use denoise_core::{
    Algorithm, Error, Image, NoiseInput, Settings, TILE_SIDE, denoise, denoise_with_network,
    denoise_with_progress, estimate_noise,
};

fn image(width: usize, height: usize, pixels: Vec<[f32; 4]>) -> Image {
    Image {
        width,
        height,
        pixels,
    }
}

fn psnr(expected: &Image, actual: &Image) -> f64 {
    let mse = expected
        .pixels
        .iter()
        .zip(&actual.pixels)
        .flat_map(|(a, b)| (0..3).map(move |c| f64::from(a[c] - b[c]).powi(2)))
        .sum::<f64>()
        / (expected.pixels.len() * 3) as f64;
    10.0 * (1.0 / mse).log10()
}

#[test]
fn zero_strength_is_exact_identity_even_with_alpha() {
    let input = image(1, 1, vec![[0.1, 0.3, 0.8, 0.4]]);
    for algorithm in [
        Algorithm::Bilateral,
        Algorithm::Median,
        Algorithm::NonLocalMeans,
        Algorithm::Wavelet,
        Algorithm::Bm3d,
        Algorithm::TotalVariation,
    ] {
        let output = denoise(
            &input,
            &Settings {
                algorithm,
                luminance_strength: 0.0,
                chroma_strength: 0.0,
                ..Settings::default()
            },
        )
        .unwrap();
        assert_eq!(output.pixels, input.pixels);
    }
}

#[test]
fn wavelet_improves_noise_on_odd_sized_image() {
    let (width, height) = (31, 29);
    let clean = image(width, height, vec![[0.5, 0.5, 0.5, 1.0]; width * height]);
    let mut seed = 19_u32;
    let noisy = image(
        width,
        height,
        (0..width * height)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let value = 0.5 + ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [value, value, value, 1.0]
            })
            .collect(),
    );
    let output = denoise(
        &noisy,
        &Settings {
            algorithm: Algorithm::Wavelet,
            luminance_strength: 1.0,
            chroma_strength: 1.0,
            detail_preservation: 0.0,
            noise_sigma: Some(0.035),
            protect_edges: false,
        },
    )
    .unwrap();
    assert!(psnr(&clean, &output) > psnr(&clean, &noisy) + 1.0);
    assert_eq!((output.width, output.height), (width, height));
}

#[test]
fn wavelet_rejects_transparency_and_preserves_zero_sigma() {
    let input = image(3, 3, vec![[0.4, 0.3, 0.2, 1.0]; 9]);
    let settings = Settings {
        algorithm: Algorithm::Wavelet,
        noise_sigma: Some(0.0),
        ..Settings::default()
    };
    assert_eq!(denoise(&input, &settings).unwrap().pixels, input.pixels);
    let mut transparent = input.clone();
    transparent.pixels[0][3] = 0.0;
    assert!(
        denoise(
            &transparent,
            &Settings {
                noise_sigma: Some(0.1),
                ..settings
            }
        )
        .is_err()
    );
}

#[test]
fn wavelet_multilevel_reconstruction_handles_odd_dimensions() {
    let input = image(
        13,
        9,
        (0..117)
            .map(|i| {
                let value = 0.3 + (i % 23) as f32 * 0.01;
                [value, value * 0.9, value * 0.8, 1.0]
            })
            .collect(),
    );
    let result = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::Wavelet,
            luminance_strength: 1.0e-9,
            chroma_strength: 1.0e-9,
            noise_sigma: Some(0.1),
            ..Settings::default()
        },
    )
    .unwrap();
    for (actual, expected) in result
        .pixels
        .iter()
        .flatten()
        .zip(input.pixels.iter().flatten())
    {
        assert!((actual - expected).abs() < 0.000002);
    }
}

#[test]
fn wavelet_chroma_only_preserves_luminance() {
    let input = image(
        8,
        8,
        (0..64)
            .map(|i| {
                if i % 2 == 0 {
                    [0.55, 0.45, 0.45, 1.0]
                } else {
                    [0.45, 0.55, 0.55, 1.0]
                }
            })
            .collect(),
    );
    let result = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::Wavelet,
            luminance_strength: 0.0,
            chroma_strength: 1.0,
            detail_preservation: 0.0,
            noise_sigma: Some(0.1),
            protect_edges: false,
        },
    )
    .unwrap();
    let luma = |p: &[f32; 4]| 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
    for (before, after) in input.pixels.iter().zip(&result.pixels) {
        assert!((luma(before) - luma(after)).abs() < 0.000002);
    }
    assert_ne!(input.pixels, result.pixels);
}

#[test]
fn median_removes_impulse_noise_and_preserves_alpha() {
    let mut pixels = vec![[0.5, 0.5, 0.5, 1.0]; 25];
    pixels[12] = [1.0, 1.0, 1.0, 1.0];
    pixels[0] = [0.2, 0.3, 0.4, 0.0];
    let input = image(5, 5, pixels);
    let output = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::Median,
            luminance_strength: 1.0,
            chroma_strength: 1.0,
            ..Settings::default()
        },
    )
    .unwrap();
    assert!((output.pixels[12][0] - 0.5).abs() < 1e-6);
    assert_eq!(output.pixels[0], input.pixels[0]);
}

#[test]
fn bilateral_improves_psnr_on_reproducible_flat_noise() {
    let clean = image(32, 32, vec![[0.5, 0.5, 0.5, 1.0]; 1024]);
    let mut seed = 7_u32;
    let noisy = image(
        32,
        32,
        (0..1024)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let n = ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [0.5 + n, 0.5 + n, 0.5 + n, 1.0]
            })
            .collect(),
    );
    let sigma = estimate_noise(&noisy).unwrap();
    assert!((0.015..0.06).contains(&sigma), "sigma={sigma}");
    let result = denoise(
        &noisy,
        &Settings {
            noise_sigma: Some(sigma),
            ..Settings::default()
        },
    )
    .unwrap();
    let before = psnr(&clean, &noisy);
    let after = psnr(&clean, &result);
    eprintln!("synthetic flat-field PSNR: {before:.2} -> {after:.2} dB");
    assert!(after > before + 1.0);
}

#[test]
fn noise_estimation_samples_beyond_first_large_image_region() {
    let (width, height) = (1024, 2048);
    let mut seed = 41_u32;
    let pixels = (0..width * height)
        .map(|i| {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let noise = if i / width < height / 4 {
                0.0
            } else {
                ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12
            };
            [0.5 + noise, 0.5 + noise, 0.5 + noise, 1.0]
        })
        .collect();
    let input = image(width, height, pixels);
    let sigma = estimate_noise(&input).unwrap();
    assert!((0.015..0.06).contains(&sigma), "sigma={sigma}");
    assert_eq!(sigma, estimate_noise(&input).unwrap());
}

#[test]
fn automatic_component_estimates_reduce_chroma_only_noise() {
    let (width, height) = (24, 24);
    let clean = image(width, height, vec![[0.5, 0.5, 0.5, 1.0]; width * height]);
    let mut seed = 59_u32;
    let noisy = image(
        width,
        height,
        (0..width * height)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let noise = ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [0.5 + noise, 0.5 - noise * (0.299 / 0.587), 0.5, 1.0]
            })
            .collect(),
    );
    assert!(estimate_noise(&noisy).unwrap() < 0.000001);
    for algorithm in [
        Algorithm::Wavelet,
        Algorithm::Bm3d,
        Algorithm::TotalVariation,
    ] {
        let settings = Settings {
            algorithm,
            luminance_strength: 0.0,
            chroma_strength: 1.0,
            detail_preservation: 0.0,
            noise_sigma: None,
            protect_edges: false,
        };
        let result = denoise(&noisy, &settings).unwrap();
        assert!(
            psnr(&clean, &result) > psnr(&clean, &noisy) + 1.0,
            "{algorithm:?}"
        );
        assert_eq!(
            denoise(
                &noisy,
                &Settings {
                    noise_sigma: Some(0.0),
                    ..settings
                }
            )
            .unwrap()
            .pixels,
            noisy.pixels
        );
    }
}

#[test]
fn total_variation_reduces_noise_and_preserves_a_large_edge() {
    let (width, height) = (33, 17);
    let clean = image(
        width,
        height,
        (0..width * height)
            .map(|i| {
                let value = if i % width < 16 { 0.2 } else { 0.8 };
                [value, value, value, 1.0]
            })
            .collect(),
    );
    let mut seed = 59_u32;
    let noisy = image(
        width,
        height,
        clean
            .pixels
            .iter()
            .map(|pixel| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let noise = ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [pixel[0] + noise, pixel[1] + noise, pixel[2] + noise, 1.0]
            })
            .collect(),
    );
    let settings = Settings {
        algorithm: Algorithm::TotalVariation,
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        detail_preservation: 0.0,
        noise_sigma: Some(0.035),
        protect_edges: false,
    };
    let result = denoise(&noisy, &settings).unwrap();
    assert!(psnr(&clean, &result) > psnr(&clean, &noisy) + 2.0);
    for row in 0..height {
        assert!(result.pixels[row * width + 16][0] - result.pixels[row * width + 15][0] > 0.45);
    }
    let mut transparent = noisy.clone();
    transparent.pixels[0][3] = 0.5;
    assert!(denoise(&transparent, &settings).is_err());
}

#[test]
fn total_variation_matches_two_pixel_rof_solution() {
    let input = image(2, 1, vec![[0.2, 0.2, 0.2, 1.0], [0.8, 0.8, 0.8, 1.0]]);
    let output = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::TotalVariation,
            luminance_strength: 1.0,
            chroma_strength: 0.0,
            detail_preservation: 0.0,
            noise_sigma: Some(0.05),
            protect_edges: false,
        },
    )
    .unwrap();
    assert!((output.pixels[0][0] - 0.25).abs() < 0.0001);
    assert!((output.pixels[1][0] - 0.75).abs() < 0.0001);
}

#[test]
fn invalid_inputs_and_unestimable_images_are_rejected() {
    let invalid = image(2, 2, vec![[0.0; 4]]);
    assert!(denoise(&invalid, &Settings::default()).is_err());
    let tiny = image(1, 1, vec![[0.5, 0.5, 0.5, 1.0]]);
    assert!(estimate_noise(&tiny).is_err());
    assert!(
        denoise(
            &tiny,
            &Settings {
                noise_sigma: Some(0.1),
                ..Settings::default()
            }
        )
        .is_ok()
    );
    assert!(
        denoise(
            &tiny,
            &Settings {
                noise_sigma: Some(f32::NAN),
                ..Settings::default()
            }
        )
        .is_err()
    );
}

#[test]
fn luminance_and_chroma_controls_are_independent() {
    let mut pixels = vec![[0.4, 0.4, 0.4, 1.0]; 25];
    pixels[12] = [0.7, 0.4, 0.2, 1.0];
    let input = image(5, 5, pixels);
    let result = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::Median,
            luminance_strength: 0.0,
            chroma_strength: 1.0,
            ..Settings::default()
        },
    )
    .unwrap();
    let luma = |p: [f32; 4]| 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
    assert!((luma(input.pixels[12]) - luma(result.pixels[12])).abs() < 1e-6);
    assert!((result.pixels[12][0] - result.pixels[12][1]).abs() < 1e-6);
}

#[test]
fn bilateral_preserves_a_high_contrast_edge() {
    let input = image(
        16,
        8,
        (0..128)
            .map(|i| {
                let value = if i % 16 < 8 { 0.1 } else { 0.9 };
                [value, value, value, 1.0]
            })
            .collect(),
    );
    let output = denoise(
        &input,
        &Settings {
            luminance_strength: 1.0,
            chroma_strength: 1.0,
            detail_preservation: 0.8,
            noise_sigma: Some(0.05),
            ..Settings::default()
        },
    )
    .unwrap();
    assert!((output.pixels[7][0] - 0.1).abs() < 0.001);
    assert!((output.pixels[8][0] - 0.9).abs() < 0.001);
}

#[test]
fn non_local_means_improves_noisy_flat_field() {
    let clean = image(16, 16, vec![[0.5, 0.5, 0.5, 1.0]; 256]);
    let mut seed = 19_u32;
    let noisy = image(
        16,
        16,
        (0..256)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let noise = ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [0.5 + noise, 0.5 + noise, 0.5 + noise, 1.0]
            })
            .collect(),
    );
    let settings = Settings {
        algorithm: Algorithm::NonLocalMeans,
        noise_sigma: Some(0.035),
        ..Settings::default()
    };
    let nlm = denoise(&noisy, &settings).unwrap();
    let bilateral = denoise(
        &noisy,
        &Settings {
            algorithm: Algorithm::Bilateral,
            ..settings
        },
    )
    .unwrap();
    assert!(psnr(&clean, &nlm) > psnr(&clean, &noisy) + 1.0);
    assert_ne!(nlm.pixels, bilateral.pixels);
}

#[test]
fn bm3d_reduces_reproducible_noise() {
    let clean = image(24, 24, vec![[0.5, 0.5, 0.5, 1.0]; 576]);
    let mut seed = 59_u32;
    let noisy = image(
        24,
        24,
        (0..576)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                let value = 0.5 + ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.12;
                [value, value, value, 1.0]
            })
            .collect(),
    );
    let result = denoise(
        &noisy,
        &Settings {
            algorithm: Algorithm::Bm3d,
            luminance_strength: 1.0,
            chroma_strength: 0.0,
            detail_preservation: 0.0,
            noise_sigma: Some(0.035),
            protect_edges: false,
        },
    )
    .unwrap();
    assert!(psnr(&clean, &result) > psnr(&clean, &noisy) + 1.0);
}

#[test]
fn bm3d_rejects_small_and_transparent_images() {
    let settings = Settings {
        algorithm: Algorithm::Bm3d,
        noise_sigma: Some(0.05),
        ..Settings::default()
    };
    assert!(denoise(&image(7, 7, vec![[0.5, 0.5, 0.5, 1.0]; 49]), &settings).is_err());
    assert!(denoise(&image(8, 8, vec![[0.5, 0.5, 0.5, 0.5]; 64]), &settings).is_err());
}

#[test]
fn bm3d_chroma_only_preserves_luminance() {
    let input = image(
        16,
        16,
        (0..256)
            .map(|i| {
                if i % 2 == 0 {
                    [0.55, 0.45, 0.45, 1.0]
                } else {
                    [0.45, 0.55, 0.55, 1.0]
                }
            })
            .collect(),
    );
    let result = denoise(
        &input,
        &Settings {
            algorithm: Algorithm::Bm3d,
            luminance_strength: 0.0,
            chroma_strength: 1.0,
            detail_preservation: 0.0,
            noise_sigma: Some(0.05),
            protect_edges: false,
        },
    )
    .unwrap();
    let luma = |p: &[f32; 4]| 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
    for (before, after) in input.pixels.iter().zip(&result.pixels) {
        assert!((luma(before) - luma(after)).abs() < 0.000002);
    }
    assert_ne!(input.pixels, result.pixels);
}

#[test]
fn progress_callbacks_cover_the_full_range_for_every_algorithm() {
    let input = image(
        32,
        32,
        (0..1024)
            .map(|i| {
                let value = (i % 17) as f32 / 17.0;
                [value, 1.0 - value, 0.5, 1.0]
            })
            .collect(),
    );
    for algorithm in [
        Algorithm::Bilateral,
        Algorithm::Median,
        Algorithm::NonLocalMeans,
        Algorithm::Wavelet,
        Algorithm::Bm3d,
        Algorithm::TotalVariation,
    ] {
        let reports = RefCell::new(Vec::new());
        let result = denoise_with_progress(
            &input,
            &Settings {
                algorithm,
                noise_sigma: Some(0.05),
                ..Settings::default()
            },
            &|fraction| {
                assert!((0.0..=1.0).contains(&fraction), "algorithm={algorithm:?}");
                reports.borrow_mut().push(fraction);
            },
        )
        .unwrap();
        let reports = reports.into_inner();
        assert_eq!(result.width, 32);
        assert_eq!(result.height, 32);
        assert!(!reports.is_empty(), "algorithm={algorithm:?}");
        assert!(
            reports.first() < reports.last() || reports.len() == 1,
            "progress should move forward: algorithm={algorithm:?} {reports:?}"
        );
    }
}

#[test]
fn progress_result_matches_plain_denoise() {
    let input = image(
        24,
        24,
        (0..576)
            .map(|i| [(i % 5) as f32 / 5.0, 0.4, 0.6, 1.0])
            .collect(),
    );
    let settings = Settings {
        algorithm: Algorithm::NonLocalMeans,
        noise_sigma: Some(0.05),
        ..Settings::default()
    };
    let expected = denoise(&input, &settings).unwrap();
    let actual = denoise_with_progress(&input, &settings, &|_| {}).unwrap();
    assert_eq!(actual.pixels, expected.pixels);
}

/// Blotches several pixels wide, as left by demosaicing high-ISO photos, plus
/// a weaker fine-grained component.
fn blotchy_chroma(clean: &Image, cell: usize) -> Image {
    let hash = |i: usize| {
        let mut seed = i as u32 ^ 0x9e37_79b9;
        for _ in 0..4 {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            seed ^= seed >> 15;
        }
        (seed >> 8) as f32 / 16777215.0 - 0.5
    };
    let mut noisy = clean.clone();
    for (i, pixel) in noisy.pixels.iter_mut().enumerate() {
        let (x, y) = (i % clean.width / cell, i / clean.width / cell);
        let noise = hash(y * clean.width + x) * 0.2 + hash(i + clean.pixels.len()) * 0.08;
        pixel[0] += noise;
        pixel[1] -= noise * (0.299 / 0.587);
    }
    noisy
}

const ALL: [Algorithm; 6] = [
    Algorithm::Bilateral,
    Algorithm::Median,
    Algorithm::NonLocalMeans,
    Algorithm::Wavelet,
    Algorithm::Bm3d,
    Algorithm::TotalVariation,
];

#[test]
fn every_algorithm_reduces_blotchy_chroma_noise() {
    let clean = image(128, 128, vec![[0.4, 0.4, 0.4, 1.0]; 128 * 128]);
    let noisy = blotchy_chroma(&clean, 4);
    let before = psnr(&clean, &noisy);
    for algorithm in ALL {
        let settings = Settings {
            algorithm,
            chroma_strength: 1.0,
            ..Settings::default()
        };
        let after = psnr(&clean, &denoise(&noisy, &settings).unwrap());
        assert!(
            after > before + 6.0,
            "{algorithm:?}: {before:.2} -> {after:.2} dB"
        );
    }
}

#[test]
fn every_algorithm_keeps_color_edges_under_blotchy_noise() {
    // Odd edge position, so it never aligns with the pyramid.
    let clean = image(
        128,
        128,
        (0..128 * 128)
            .map(|i| {
                if i % 128 < 61 {
                    [0.7, 0.2, 0.2, 1.0]
                } else {
                    [0.2, 0.3, 0.7, 1.0]
                }
            })
            .collect(),
    );
    let noisy = blotchy_chroma(&clean, 4);
    for algorithm in ALL {
        let settings = Settings {
            algorithm,
            luminance_strength: 1.0,
            chroma_strength: 1.0,
            ..Settings::default()
        };
        let result = denoise(&noisy, &settings).unwrap();
        let column =
            |x: usize| (0..128).map(|y| result.pixels[y * 128 + x][0]).sum::<f32>() / 128.0;
        // Two pixels off the edge: 0.5 apart in the clean image.
        let contrast = column(59) - column(62);
        assert!(contrast > 0.35, "{algorithm:?}: {contrast}");
    }
}

#[test]
fn bilateral_ignores_hidden_colors_and_preserves_alpha() {
    let mut pixels = vec![[0.5, 0.5, 0.5, 1.0]; 32 * 32];
    for (i, pixel) in pixels.iter_mut().enumerate() {
        if i % 32 < 13 {
            *pixel = [1.0, 0.0, 0.0, 0.0];
        }
    }
    let input = image(32, 32, pixels);
    let result = denoise(
        &input,
        &Settings {
            luminance_strength: 1.0,
            chroma_strength: 1.0,
            noise_sigma: Some(0.5),
            ..Settings::default()
        },
    )
    .unwrap();
    for (before, after) in input.pixels.iter().zip(&result.pixels) {
        for c in 0..4 {
            assert!((before[c] - after[c]).abs() < 1e-5, "{before:?} {after:?}");
        }
    }
}

/// Larger than a tile in one direction, with odd sides.
fn network_input() -> Image {
    let (width, height) = (TILE_SIDE + 101, 77);
    image(
        width,
        height,
        (0..width * height)
            .map(|i| {
                let hash = (i as u32).wrapping_mul(1664525) ^ (i as u32 >> 3);
                let value = 0.3 + (hash % 1000) as f32 * 0.0004;
                [value, value * 0.8, 1.0 - value, 1.0]
            })
            .collect(),
    )
}

#[test]
fn identity_network_reassembles_tiles_exactly() {
    let input = network_input();
    let settings = Settings {
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        ..Settings::default()
    };
    let result = denoise_with_network(
        &input,
        &settings,
        &|_, _| Ok(()),
        NoiseInput::Given,
        &|_| {},
    )
    .unwrap();
    for (before, after) in input.pixels.iter().zip(&result.pixels) {
        for c in 0..4 {
            assert!((before[c] - after[c]).abs() < 1e-5, "{before:?} {after:?}");
        }
    }
}

#[test]
fn network_tiles_join_without_seams() {
    // A 3x3 box blur stands in for a network: with enough context the result
    // must not depend on where tiles begin.
    let mut input = network_input();
    for (i, pixel) in input.pixels.iter_mut().enumerate() {
        let value = 0.5 + ((i % (TILE_SIDE + 101)) as f32 * 0.7).sin() * 0.1;
        *pixel = [value, value, value, 1.0];
    }
    let blur = |rgb: &mut [f32], _: f32| {
        let source = rgb.to_vec();
        for y in 1..TILE_SIDE - 1 {
            for x in 1..TILE_SIDE - 1 {
                for c in 0..3 {
                    let at = |dx: usize| source[(y * TILE_SIDE + x + dx - 1) * 3 + c];
                    rgb[(y * TILE_SIDE + x) * 3 + c] = (at(0) + at(1) + at(2)) / 3.0;
                }
            }
        }
        Ok(())
    };
    let settings = Settings {
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        noise_sigma: Some(0.05),
        ..Settings::default()
    };
    let whole = denoise_with_network(&input, &settings, &blur, NoiseInput::Given, &|_| {}).unwrap();
    // Dropping 32 columns, a multiple of the coarsest cell, moves the tile border.
    let (width, cropped) = (input.width, input.width - 32);
    let shifted = image(
        cropped,
        input.height,
        (0..cropped * input.height)
            .map(|i| input.pixels[i / cropped * width + i % cropped + 32])
            .collect(),
    );
    let shifted =
        denoise_with_network(&shifted, &settings, &blur, NoiseInput::Given, &|_| {}).unwrap();
    for x in 400..500 {
        let (a, b) = (
            whole.pixels[30 * width + x + 32][0],
            shifted.pixels[30 * cropped + x][0],
        );
        assert!((a - b).abs() < 1e-5, "column {x}: {a} {b}");
    }
}

#[test]
fn network_failures_and_transparency_are_errors() {
    let mut input = network_input();
    let settings = Settings::default();
    let fail = |_: &mut [f32], _: f32| Err(Error("failed".into()));
    assert!(denoise_with_network(&input, &settings, &fail, NoiseInput::Given, &|_| {}).is_err());
    let nan = |rgb: &mut [f32], _: f32| {
        rgb[0] = f32::NAN;
        Ok(())
    };
    assert!(denoise_with_network(&input, &settings, &nan, NoiseInput::Given, &|_| {}).is_err());
    input.pixels[0][3] = 0.5;
    assert!(
        denoise_with_network(
            &input,
            &settings,
            &|_, _| Ok(()),
            NoiseInput::Given,
            &|_| {}
        )
        .is_err()
    );
}

#[test]
fn blind_network_cannot_erase_structure_at_coarse_levels() {
    // Clean broad stripes, which a careless network flattens to gray.
    let input = image(
        128,
        128,
        (0..128 * 128)
            .map(|i| {
                let value = if i % 128 / 16 % 2 == 0 { 0.3 } else { 0.7 };
                [value, 0.5, 1.0 - value, 1.0]
            })
            .collect(),
    );
    let settings = Settings {
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        noise_sigma: Some(0.02),
        ..Settings::default()
    };
    // Acts on coarse tiles only: their content repeats past the image border.
    let calls = RefCell::new(0);
    let flatten = |rgb: &mut [f32], _: f32| {
        *calls.borrow_mut() += 1;
        if *calls.borrow() <= 3 {
            rgb.fill(0.5);
        }
        Ok(())
    };
    let result =
        denoise_with_network(&input, &settings, &flatten, NoiseInput::Blind, &|_| {}).unwrap();
    assert_eq!(calls.into_inner(), 4);
    for (before, after) in input.pixels.iter().zip(&result.pixels) {
        assert!((before[0] - after[0]).abs() < 0.02, "{before:?} {after:?}");
    }
}

/// Gray noise smeared over neighbors, as in photos developed by Apple's decoder.
fn correlated_grain(width: usize, height: usize) -> Image {
    let mut seed = 5_u32;
    let white: Vec<f32> = (0..width * height)
        .map(|_| {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            ((seed >> 8) as f32 / 16777215.0 - 0.5) * 0.2
        })
        .collect();
    let at = |x: usize, y: usize| white[y.min(height - 1) * width + x.min(width - 1)];
    let pixels = (0..width * height)
        .map(|i| {
            let (x, y) = (i % width, i / width);
            let noise = (at(x, y) + at(x + 1, y) + at(x, y + 1) + at(x + 1, y + 1)) / 2.0;
            [0.5 + noise, 0.5 + noise, 0.5 + noise, 1.0]
        })
        .collect();
    image(width, height, pixels)
}

#[test]
fn networks_are_told_the_real_level_of_correlated_noise() {
    let input = correlated_grain(256, 256);
    let mean = input.pixels.iter().map(|p| f64::from(p[0])).sum::<f64>() / 65536.0;
    let variance = input
        .pixels
        .iter()
        .map(|p| (f64::from(p[0]) - mean).powi(2))
        .sum::<f64>()
        / 65536.0;
    let given = RefCell::new(0.0);
    let record = |_: &mut [f32], sigma: f32| {
        *given.borrow_mut() = sigma;
        Ok(())
    };
    let settings = Settings {
        detail_preservation: 1.0,
        ..Settings::default()
    };
    denoise_with_network(&input, &settings, &record, NoiseInput::Given, &|_| {}).unwrap();
    // The last call filters full resolution.
    let (given, actual) = (f64::from(given.into_inner()), variance.sqrt());
    assert!(given > actual && given < actual * 2.0, "{given} {actual}");
    assert!(f64::from(estimate_noise(&input).unwrap()) < actual * 0.8);
}

#[test]
fn blind_network_sees_correlated_noise_as_interleaved_images() {
    let input = correlated_grain(150, 131);
    let settings = Settings {
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        ..Settings::default()
    };
    let calls = RefCell::new(0);
    let identity = |_: &mut [f32], _: f32| {
        *calls.borrow_mut() += 1;
        Ok(())
    };
    let run = |noise_input| {
        *calls.borrow_mut() = 0;
        let result =
            denoise_with_network(&input, &settings, &identity, noise_input, &|_| {}).unwrap();
        for (before, after) in input.pixels.iter().zip(&result.pixels) {
            assert!((before[0] - after[0]).abs() < 1e-5, "{before:?} {after:?}");
        }
        *calls.borrow()
    };
    let single = run(NoiseInput::Given);
    assert!(run(NoiseInput::Blind) >= single + 3);
}

/// A slanted bar and a flat background with noise, and the same without.
fn bar_photo() -> (Image, Image) {
    let (width, height) = (240, 200);
    let clean: Vec<[f32; 4]> = (0..width * height)
        .map(|i| {
            let distance = (i % width) as f32 * 0.8 + (i / width) as f32 * 0.6 - 150.0;
            let gray = 0.4 + 0.3 / (1.0 + ((distance.abs() - 4.0) * 2.0).exp());
            [gray, gray, gray, 1.0]
        })
        .collect();
    let mut seed = 77_u64;
    let noisy = clean
        .iter()
        .map(|pixel| {
            let mut sum = 0.0;
            for _ in 0..12 {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                sum += (seed >> 40) as f32 / (1_u64 << 24) as f32;
            }
            let gray = (pixel[0] + (sum - 6.0) * 0.06).clamp(0.0, 1.0);
            [gray, gray, gray, 1.0]
        })
        .collect();
    (image(width, height, clean), image(width, height, noisy))
}

#[test]
fn edge_protection_brings_edges_closer_to_the_scene() {
    let (clean, noisy) = bar_photo();
    let error = |output: &Image, near: bool| -> f32 {
        let squares = (0..clean.pixels.len()).filter_map(|i| {
            let distance = (i % 240) as f32 * 0.8 + (i / 240) as f32 * 0.6 - 150.0;
            let counts = if near {
                distance.abs() < 8.0
            } else {
                distance.abs() > 40.0
            };
            counts.then(|| (output.pixels[i][0] - clean.pixels[i][0]).powi(2))
        });
        squares.sum::<f32>()
    };
    for algorithm in [
        Algorithm::Bilateral,
        Algorithm::Median,
        Algorithm::NonLocalMeans,
        Algorithm::Wavelet,
        Algorithm::TotalVariation,
    ] {
        let run = |protect_edges: bool| {
            let settings = Settings {
                algorithm,
                luminance_strength: 1.0,
                protect_edges,
                ..Settings::default()
            };
            denoise(&noisy, &settings).unwrap()
        };
        let (off, on) = (run(false), run(true));
        assert!(
            error(&on, true) < error(&off, true) * 0.95,
            "{algorithm:?}: {} {}",
            error(&on, true),
            error(&off, true)
        );
        assert!(
            error(&on, false) < error(&off, false) * 1.1,
            "{algorithm:?}"
        );
    }
}

#[test]
fn edge_protection_respects_the_strengths() {
    let (_, noisy) = bar_photo();
    let run = |luminance_strength: f32, chroma_strength: f32, protect_edges: bool| {
        let settings = Settings {
            luminance_strength,
            chroma_strength,
            protect_edges,
            ..Settings::default()
        };
        denoise(&noisy, &settings).unwrap()
    };
    assert_eq!(run(0.0, 0.0, true).pixels, noisy.pixels);
    assert_eq!(run(0.0, 0.5, true).pixels, run(0.0, 0.5, false).pixels);
    // Half the strength is halfway between the original and the full result.
    let (half, full) = (run(0.5, 0.0, true), run(1.0, 0.0, true));
    for ((half, full), original) in half.pixels.iter().zip(&full.pixels).zip(&noisy.pixels) {
        assert!((half[0] - (full[0] + original[0]) / 2.0).abs() < 1e-3);
    }
}
