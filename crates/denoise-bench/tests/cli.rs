use image::{Rgb, RgbImage};
use std::process::Command;
use tempfile::tempdir;

#[test]
fn json_report_compares_noise_against_reference() {
    let dir = tempdir().unwrap();
    let reference = dir.path().join("reference.png");
    let candidate = dir.path().join("candidate.png");
    let noisy = dir.path().join("noisy.png");
    RgbImage::from_pixel(12, 12, Rgb([128, 128, 128]))
        .save(&reference)
        .unwrap();
    RgbImage::from_pixel(12, 12, Rgb([123, 123, 123]))
        .save(&candidate)
        .unwrap();
    RgbImage::from_pixel(12, 12, Rgb([118, 118, 118]))
        .save(&noisy)
        .unwrap();
    let result = Command::new(env!("CARGO_BIN_EXE_denoise-bench"))
        .args([
            reference.to_str().unwrap(),
            candidate.to_str().unwrap(),
            "--noisy",
            noisy.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let report: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(report["width"], 12);
    assert!((report["noise_reduction_percent"].as_f64().unwrap() - 75.0).abs() < 0.01);
    assert!(report["ssim"].as_f64().unwrap() > 0.99);
    assert_eq!(report["gradient_mse"].as_f64(), Some(0.0));
    assert!(report["delta_e76_mean"].as_f64().unwrap() > 0.0);
}
