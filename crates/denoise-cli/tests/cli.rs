use image::{ImageBuffer, ImageDecoder, Rgba};
use std::process::Command;
use tempfile::tempdir;

fn run(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_denoise"))
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn processes_16_bit_and_never_overwrites() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.tiff");
    let data =
        ImageBuffer::<Rgba<u16>, Vec<u16>>::from_pixel(4, 4, Rgba([12345, 23456, 34567, 65535]));
    data.save(&input).unwrap();
    let before = std::fs::read(&input).unwrap();
    let args = [
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--luminance-strength",
        "0",
        "--chroma-strength",
        "0",
    ];
    assert!(run(&args).status.success());
    let decoded = image::open(&output).unwrap();
    assert_eq!(decoded.color().bits_per_pixel(), 64);
    assert_eq!(
        decoded.to_rgba16().get_pixel(0, 0).0,
        [12345, 23456, 34567, 65535]
    );
    assert!(!run(&args).status.success());
    assert!(
        !run(&[input.to_str().unwrap(), "-o", input.to_str().unwrap()])
            .status
            .success()
    );
    assert_eq!(std::fs::read(&input).unwrap(), before);
}

#[test]
fn batch_detects_collisions_before_processing() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("in");
    let output = dir.path().join("out");
    std::fs::create_dir(&input).unwrap();
    std::fs::create_dir(&output).unwrap();
    let pixels = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(4, 4, Rgba([80, 90, 100, 255]));
    pixels.save(input.join("same.png")).unwrap();
    pixels.save(input.join("same.tiff")).unwrap();
    let result = run(&[input.to_str().unwrap(), "-o", output.to_str().unwrap()]);
    assert!(!result.status.success());
    assert_eq!(std::fs::read_dir(output).unwrap().count(), 0);
}

#[test]
fn jpeg_requires_explicit_8_bit_and_rejects_transparency() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.jpg");
    ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(4, 4, Rgba([80, 90, 100, 127]))
        .save(&input)
        .unwrap();
    assert!(
        !run(&[input.to_str().unwrap(), "-o", output.to_str().unwrap()])
            .status
            .success()
    );
    assert!(
        !run(&[
            input.to_str().unwrap(),
            "-o",
            output.to_str().unwrap(),
            "--bit-depth",
            "8",
            "--algorithm",
            "median"
        ])
        .status
        .success()
    );
    assert!(!output.exists());
}

#[test]
fn batch_processes_multiple_images() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("in");
    let output = dir.path().join("out");
    std::fs::create_dir(&input).unwrap();
    std::fs::create_dir(&output).unwrap();
    let pixels = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(4, 4, Rgba([80, 90, 100, 255]));
    pixels.save(input.join("one.png")).unwrap();
    pixels.save(input.join("two.png")).unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--algorithm",
        "median",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    for name in ["one.tiff", "two.tiff"] {
        assert_eq!(image::open(output.join(name)).unwrap().width(), 4);
    }
}

#[test]
fn jpeg_input_and_output_are_supported() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.jpg");
    let output = dir.path().join("output.jpg");
    image::RgbImage::from_pixel(8, 8, image::Rgb([80, 90, 100]))
        .save(&input)
        .unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--bit-depth",
        "8",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(image::open(output).unwrap().width(), 8);
}

#[test]
fn malformed_raw_reports_an_error_without_creating_output() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("broken.ARW");
    let output = dir.path().join("output.tiff");
    std::fs::write(&input, b"not a RAW file").unwrap();
    let result = run(&[input.to_str().unwrap(), "-o", output.to_str().unwrap()]);
    assert!(!result.status.success());
    assert!(!output.exists());
    assert!(String::from_utf8_lossy(&result.stderr).contains("libraw error"));
}

#[test]
fn non_local_means_is_selectable() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.png");
    ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(8, 8, Rgba([80, 90, 100, 255]))
        .save(&input)
        .unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--algorithm",
        "nlm",
        "--noise-sigma",
        "0.05",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(output.exists());
}

#[test]
fn wavelet_is_selectable_in_cli() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.png");
    ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(9, 7, Rgba([80, 90, 100, 255]))
        .save(&input)
        .unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--algorithm",
        "wavelet",
        "--noise-sigma",
        "0.05",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(output.exists());
}

#[test]
fn json_config_and_cli_overrides_control_processing() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let configured = dir.path().join("configured.png");
    let overridden = dir.path().join("overridden.png");
    let config = dir.path().join("settings.json");
    let mut image = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(5, 5, Rgba([100, 100, 100, 255]));
    image.put_pixel(2, 2, Rgba([250, 250, 250, 255]));
    image.save(&input).unwrap();
    std::fs::write(
        &config,
        r#"{"algorithm":"median","luminance_strength":1,"chroma_strength":1,"bit_depth":8}"#,
    )
    .unwrap();
    let base = [
        input.to_str().unwrap(),
        "-o",
        configured.to_str().unwrap(),
        "--config",
        config.to_str().unwrap(),
    ];
    assert!(run(&base).status.success());
    assert_eq!(
        image::open(&configured).unwrap().to_rgba8().get_pixel(2, 2)[0],
        100
    );
    let override_args = [
        input.to_str().unwrap(),
        "-o",
        overridden.to_str().unwrap(),
        "--config",
        config.to_str().unwrap(),
        "--luminance-strength",
        "0",
        "--chroma-strength",
        "0",
    ];
    assert!(run(&override_args).status.success());
    assert_eq!(
        image::open(&overridden).unwrap().to_rgba8().get_pixel(2, 2)[0],
        250
    );
    std::fs::write(&config, r#"{"invalid_setting":1}"#).unwrap();
    let invalid = dir.path().join("invalid.png");
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        invalid.to_str().unwrap(),
        "--config",
        config.to_str().unwrap(),
    ]);
    assert!(!result.status.success());
    assert!(!invalid.exists());
}

#[test]
fn jsonl_logs_report_progress_completion_and_errors() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.png");
    ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(4, 4, Rgba([80, 90, 100, 255]))
        .save(&input)
        .unwrap();
    let args = [
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--log-format",
        "jsonl",
        "--verbose",
    ];
    let result = run(&args);
    assert!(result.status.success());
    let lines: Vec<serde_json::Value> = std::str::from_utf8(&result.stderr)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["event"], "processing");
    assert_eq!(lines[1]["event"], "completed");
    let result = run(&args);
    assert!(!result.status.success());
    let lines: Vec<serde_json::Value> = std::str::from_utf8(&result.stderr)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(lines.last().unwrap()["event"], "error");
    let quiet_output = dir.path().join("quiet.png");
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        quiet_output.to_str().unwrap(),
        "--quiet",
        "--log-format",
        "jsonl",
    ]);
    assert!(result.status.success());
    assert!(result.stderr.is_empty());
}

#[test]
#[ignore = "requires a CC0 RAW sample in ZARAZARA_RAW_FIXTURE"]
fn real_raw_experimental_denoising_runs_before_demosaicing() {
    let input = std::env::var("ZARAZARA_RAW_FIXTURE").expect("set ZARAZARA_RAW_FIXTURE");
    let dir = tempdir().unwrap();
    let output = dir.path().join("sensor.tiff");
    let baseline = dir.path().join("baseline.tiff");
    let common = ["--luminance-strength", "0", "--chroma-strength", "0"];
    let mut baseline_args = vec![input.as_str(), "-o", baseline.to_str().unwrap()];
    baseline_args.extend(common);
    let result = run(&baseline_args);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let mut filtered_args = vec![
        input.as_str(),
        "-o",
        output.to_str().unwrap(),
        "--raw-strength",
        "0.5",
        "--raw-noise-sigma",
        "0.005",
    ];
    filtered_args.extend(common);
    let result = run(&filtered_args);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let filtered = image::open(output).unwrap().to_rgba16();
    let original = image::open(baseline).unwrap().to_rgba16();
    assert_eq!(filtered.dimensions(), original.dimensions());
    assert_ne!(filtered.as_raw(), original.as_raw());
    drop(filtered);
    let automatic = dir.path().join("automatic.tiff");
    let mut automatic_args = vec![
        input.as_str(),
        "-o",
        automatic.to_str().unwrap(),
        "--raw-strength",
        "0.5",
    ];
    automatic_args.extend(common);
    let result = run(&automatic_args);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let automatic = image::open(automatic).unwrap().to_rgba16();
    assert_ne!(automatic.as_raw(), original.as_raw());
}

#[test]
fn raw_denoising_options_reject_non_raw_input() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.png");
    ImageBuffer::<Rgba<u8>, Vec<u8>>::from_pixel(4, 4, Rgba([80, 90, 100, 255]))
        .save(&input)
        .unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--raw-strength",
        "0.5",
        "--raw-noise-sigma",
        "0.01",
    ]);
    assert!(!result.status.success());
    assert!(!output.exists());
}

#[test]
#[ignore = "requires the CC0 Sony a7 III RAW sample in ZARAZARA_RAW_FIXTURE"]
fn sony_arw_is_denoised_to_16_bit_tiff() {
    let input = std::env::var("ZARAZARA_RAW_FIXTURE").expect("set ZARAZARA_RAW_FIXTURE");
    let original = std::fs::read(&input).unwrap();
    let dir = tempdir().unwrap();
    let output = dir.path().join("denoised.tiff");
    let result = run(&[
        &input,
        "-o",
        output.to_str().unwrap(),
        "--algorithm",
        "bilateral",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let decoder = image::ImageReader::open(output)
        .unwrap()
        .into_decoder()
        .unwrap();
    assert_eq!(decoder.dimensions(), (6024, 4024));
    assert_eq!(decoder.color_type().bits_per_pixel(), 64);
    assert_eq!(std::fs::read(input).unwrap(), original);
}

#[test]
fn bm3d_is_selectable_in_cli() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("input.png");
    let output = dir.path().join("output.png");
    let mut seed = 59_u32;
    let pixels = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_fn(24, 24, |_, _| {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        let value = 110 + (seed >> 28) as u8;
        Rgba([value, value, value, 255])
    });
    pixels.save(&input).unwrap();
    let result = run(&[
        input.to_str().unwrap(),
        "-o",
        output.to_str().unwrap(),
        "--algorithm",
        "bm3d",
        "--noise-sigma",
        "0.05",
        "--luminance-strength",
        "1",
        "--detail-preservation",
        "0",
    ]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_ne!(image::open(output).unwrap().to_rgba8(), pixels);
}

#[test]
fn automatic_color_noise_estimation_reaches_cli_algorithms() {
    let dir = tempdir().unwrap();
    let input = dir.path().join("chroma.png");
    let mut seed = 59_u32;
    let pixels = ImageBuffer::<Rgba<u8>, Vec<u8>>::from_fn(24, 24, |_, _| {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        let noise = (seed >> 28) as i16 * 2 - 15;
        Rgba([(128 + noise) as u8, (128 - noise / 2) as u8, 128, 255])
    });
    pixels.save(&input).unwrap();
    let color_error = |image: &image::RgbaImage| -> i64 {
        image
            .pixels()
            .map(|pixel| (i64::from(pixel[0]) - i64::from(pixel[1])).pow(2))
            .sum()
    };
    for algorithm in ["wavelet", "bm3d", "tv"] {
        let output = dir.path().join(format!("{algorithm}.png"));
        let result = run(&[
            input.to_str().unwrap(),
            "-o",
            output.to_str().unwrap(),
            "--algorithm",
            algorithm,
            "--luminance-strength",
            "0",
            "--chroma-strength",
            "1",
            "--detail-preservation",
            "0",
        ]);
        assert!(
            result.status.success(),
            "{algorithm}: {}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert!(
            color_error(&image::open(output).unwrap().to_rgba8()) < color_error(&pixels) * 9 / 10,
            "{algorithm}"
        );
    }
}
