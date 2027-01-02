use clap::{Parser, ValueEnum};
use denoise_core::{Algorithm, Image, Settings};
use image::{DynamicImage, ImageBuffer, ImageFormat, Rgba, RgbaImage};
use serde::Deserialize;
use std::error::Error;
use std::fs::{self, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Deserialize, ValueEnum)]
#[serde(rename_all = "kebab-case")]
enum Method {
    Auto,
    Bilateral,
    Median,
    Nlm,
    Wavelet,
    Bm3d,
    Tv,
}

#[derive(Clone, Copy, ValueEnum)]
enum LogFormat {
    Text,
    Jsonl,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    algorithm: Option<Method>,
    luminance_strength: Option<f32>,
    chroma_strength: Option<f32>,
    detail_preservation: Option<f32>,
    noise_sigma: Option<f32>,
    raw_strength: Option<f32>,
    raw_noise_sigma: Option<f32>,
    bit_depth: Option<u8>,
    output_format: Option<String>,
}

#[derive(Parser)]
#[command(
    version,
    about = "Non-destructive CPU photo denoising (RAW, JPEG, PNG and TIFF)"
)]
struct Args {
    input: PathBuf,
    #[arg(short, long)]
    output: PathBuf,
    #[arg(long, value_enum)]
    algorithm: Option<Method>,
    #[arg(long)]
    config: Option<PathBuf>,
    #[arg(long)]
    luminance_strength: Option<f32>,
    #[arg(long)]
    chroma_strength: Option<f32>,
    #[arg(long)]
    detail_preservation: Option<f32>,
    /// Noise sigma in normalized image values; estimated if omitted.
    /// A manual value applies to all components for wavelet, BM3D and TV.
    #[arg(long)]
    noise_sigma: Option<f32>,
    /// Experimental pre-demosaic filter strength (RAW inputs only). Defaults
    /// to 1.0 for RAW inputs; 0 disables it.
    #[arg(long)]
    raw_strength: Option<f32>,
    /// Sensor noise sigma in 16-bit code values divided by 65535; estimated if omitted.
    #[arg(long)]
    raw_noise_sigma: Option<f32>,
    #[arg(long, value_parser = clap::value_parser!(u8).range(8..=16))]
    bit_depth: Option<u8>,
    /// Output format for directory input: jpg, png or tiff.
    #[arg(long)]
    output_format: Option<String>,
    #[arg(short, long)]
    quiet: bool,
    #[arg(short, long, conflicts_with = "quiet")]
    verbose: bool,
    #[arg(long, value_enum, default_value = "text")]
    log_format: LogFormat,
}

fn settings(args: &Args) -> Settings {
    let defaults = Settings::default();
    Settings {
        algorithm: match args.algorithm.unwrap_or(Method::Auto) {
            Method::Auto | Method::Bilateral => Algorithm::Bilateral,
            Method::Median => Algorithm::Median,
            Method::Nlm => Algorithm::NonLocalMeans,
            Method::Wavelet => Algorithm::Wavelet,
            Method::Bm3d => Algorithm::Bm3d,
            Method::Tv => Algorithm::TotalVariation,
        },
        luminance_strength: args
            .luminance_strength
            .unwrap_or(defaults.luminance_strength),
        chroma_strength: args.chroma_strength.unwrap_or(defaults.chroma_strength),
        detail_preservation: args
            .detail_preservation
            .unwrap_or(defaults.detail_preservation),
        noise_sigma: args.noise_sigma,
        protect_edges: false,
    }
}

fn format(path: &Path) -> Result<ImageFormat, Box<dyn Error>> {
    match path
        .extension()
        .and_then(|v| v.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("jpg" | "jpeg") => Ok(ImageFormat::Jpeg),
        Some("png") => Ok(ImageFormat::Png),
        Some("tif" | "tiff") => Ok(ImageFormat::Tiff),
        _ => Err(format!("unsupported image extension: {}", path.display()).into()),
    }
}

fn is_raw(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|v| v.to_str())
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some(
            "arw"
                | "sr2"
                | "srf"
                | "cr2"
                | "cr3"
                | "crw"
                | "nef"
                | "nrw"
                | "dng"
                | "raf"
                | "rw2"
                | "orf"
                | "pef"
                | "srw"
        )
    )
}

fn process(input: &Path, output: &Path, args: &Args) -> Result<(), Box<dyn Error>> {
    let output_format = format(output)?;
    let bit_depth = args.bit_depth.unwrap_or(16);
    if bit_depth != 8 && bit_depth != 16 {
        return Err("bit depth must be 8 or 16".into());
    }
    if output_format == ImageFormat::Jpeg && bit_depth != 8 {
        return Err("JPEG output requires --bit-depth 8".into());
    }
    let (width, height, pixels) = if is_raw(input) {
        // Demosaic-amplified chroma noise is unrecoverable after the fact, so
        // RAW inputs are pre-filtered on the mosaic unless explicitly disabled.
        let raw_settings = match (args.raw_strength, args.raw_noise_sigma) {
            (Some(strength), noise_sigma) => {
                if strength == 0.0 {
                    None
                } else {
                    Some(denoise_raw::RawDenoise {
                        strength,
                        noise_sigma,
                    })
                }
            }
            (None, None) => Some(denoise_raw::RawDenoise {
                strength: 1.0,
                noise_sigma: None,
            }),
            _ => return Err("RAW strength and RAW noise sigma must be specified together".into()),
        };
        let decoded = denoise_raw::decode_with_raw_denoise(input, raw_settings)?;
        let pixels = decoded
            .pixels
            .iter()
            .map(|p| {
                [
                    f32::from(p[0]) / 65535.0,
                    f32::from(p[1]) / 65535.0,
                    f32::from(p[2]) / 65535.0,
                    1.0,
                ]
            })
            .collect();
        (decoded.width, decoded.height, pixels)
    } else {
        if args.raw_strength.is_some() || args.raw_noise_sigma.is_some() {
            return Err("RAW denoising options require a RAW input".into());
        }
        let decoded = image::open(input)?.to_rgba16();
        let pixels = decoded
            .pixels()
            .map(|p| p.0.map(|v| f32::from(v) / 65535.0))
            .collect();
        (decoded.width(), decoded.height(), pixels)
    };
    let source = Image {
        width: width as usize,
        height: height as usize,
        pixels,
    };
    let result = denoise_core::denoise(&source, &settings(args))?;
    drop(source);
    let output_image = if bit_depth == 16 {
        let pixels: Vec<u16> = result
            .pixels
            .iter()
            .flat_map(|p| p.map(|v| (v * 65535.0).round() as u16))
            .collect();
        DynamicImage::ImageRgba16(
            ImageBuffer::<Rgba<u16>, Vec<u16>>::from_raw(width, height, pixels)
                .ok_or("invalid output image dimensions")?,
        )
    } else {
        let pixels: Vec<u8> = result
            .pixels
            .iter()
            .flat_map(|p| p.map(|v| (v * 255.0).round() as u8))
            .collect();
        let rgba =
            RgbaImage::from_raw(width, height, pixels).ok_or("invalid output image dimensions")?;
        if output_format == ImageFormat::Jpeg {
            if rgba.pixels().any(|p| p[3] != 255) {
                return Err("JPEG cannot preserve transparency; choose PNG or TIFF".into());
            }
            DynamicImage::ImageRgb8(DynamicImage::ImageRgba8(rgba).to_rgb8())
        } else {
            DynamicImage::ImageRgba8(rgba)
        }
    };
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(output)?;
    let mut writer = BufWriter::new(file);
    let written = output_image
        .write_to(&mut writer, output_format)
        .and_then(|()| writer.flush().map_err(image::ImageError::IoError));
    drop(writer);
    if let Err(error) = written {
        if let Err(cleanup) = fs::remove_file(output) {
            return Err(format!(
                "encoding failed: {error}; could not remove incomplete output: {cleanup}"
            )
            .into());
        }
        return Err(error.into());
    }
    Ok(())
}

fn log_image(args: &Args, event: &str, input: &Path, output: &Path) {
    if args.quiet {
        return;
    }
    match args.log_format {
        LogFormat::Text => {
            if event == "processing" {
                eprintln!("{} -> {}", input.display(), output.display());
            } else {
                eprintln!("completed: {}", output.display());
            }
        }
        LogFormat::Jsonl => eprintln!(
            "{}",
            serde_json::json!({
                "event": event,
                "input": input.to_string_lossy(),
                "output": output.to_string_lossy()
            })
        ),
    }
}

fn run(mut args: Args) -> Result<(), Box<dyn Error>> {
    if let Some(path) = &args.config {
        let config: Config = serde_json::from_slice(&fs::read(path)?)?;
        args.algorithm = args.algorithm.or(config.algorithm);
        args.luminance_strength = args.luminance_strength.or(config.luminance_strength);
        args.chroma_strength = args.chroma_strength.or(config.chroma_strength);
        args.detail_preservation = args.detail_preservation.or(config.detail_preservation);
        args.noise_sigma = args.noise_sigma.or(config.noise_sigma);
        args.raw_strength = args.raw_strength.or(config.raw_strength);
        args.raw_noise_sigma = args.raw_noise_sigma.or(config.raw_noise_sigma);
        args.bit_depth = args.bit_depth.or(config.bit_depth);
        args.output_format = args.output_format.or(config.output_format);
    }
    if args.raw_strength.is_some_and(|v| v == 0.0) && args.raw_noise_sigma.is_some() {
        return Err("RAW noise sigma requires RAW strength".into());
    }
    if matches!(args.algorithm, Some(Method::Median))
        && (args.noise_sigma.is_some() || args.detail_preservation.is_some())
    {
        return Err(
            "--noise-sigma and --detail-preservation only apply to bilateral, NLM, wavelet, BM3D, or TV filtering"
                .into(),
        );
    }
    if args.input.is_dir() {
        if !args.output.is_dir() {
            return Err("batch output must be an existing directory".into());
        }
        let extension = match args
            .output_format
            .as_deref()
            .unwrap_or("tiff")
            .to_ascii_lowercase()
            .as_str()
        {
            "jpg" | "jpeg" => "jpg",
            "png" => "png",
            "tif" | "tiff" => "tiff",
            _ => return Err("batch output format must be jpg, png or tiff".into()),
        };
        let mut inputs = Vec::new();
        for entry in fs::read_dir(&args.input)? {
            let path = entry?.path();
            if path.is_file() && (is_raw(&path) || format(&path).is_ok()) {
                inputs.push(path);
            }
        }
        inputs.sort();
        if inputs.is_empty() {
            return Err("no supported images found in input directory".into());
        }
        let mut outputs = std::collections::HashSet::new();
        for input in &inputs {
            let output = args
                .output
                .join(input.file_stem().ok_or("input has no filename")?)
                .with_extension(extension);
            if output.exists() || !outputs.insert(output.clone()) {
                return Err(format!(
                    "output already exists or would be duplicated: {}",
                    output.display()
                )
                .into());
            }
        }
        for input in inputs {
            let output = args
                .output
                .join(input.file_stem().ok_or("input has no filename")?)
                .with_extension(extension);
            log_image(&args, "processing", &input, &output);
            process(&input, &output, &args)?;
            if args.verbose {
                log_image(&args, "completed", &input, &output);
            }
        }
    } else {
        log_image(&args, "processing", &args.input, &args.output);
        process(&args.input, &args.output, &args)?;
        if args.verbose {
            log_image(&args, "completed", &args.input, &args.output);
        }
    }
    Ok(())
}

fn main() {
    let args = Args::parse();
    let log_format = args.log_format;
    if let Err(error) = run(args) {
        match log_format {
            LogFormat::Text => eprintln!("denoise: {error}"),
            LogFormat::Jsonl => eprintln!(
                "{}",
                serde_json::json!({"event": "error", "message": error.to_string()})
            ),
        }
        std::process::exit(1);
    }
}
