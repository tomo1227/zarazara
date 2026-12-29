use clap::Parser;
use image::Rgb32FImage;
use serde::Serialize;
use std::error::Error;
use std::path::{Path, PathBuf};
use std::time::Instant;

#[derive(Parser)]
#[command(
    version,
    about = "Compare images against a reference with PSNR, SSIM, gradient error, and color difference"
)]
struct Args {
    reference: PathBuf,
    candidate: PathBuf,
    /// Optional noisy input, used to calculate the change in mean squared error.
    #[arg(long)]
    noisy: Option<PathBuf>,
}

#[derive(Serialize)]
struct Report {
    width: u32,
    height: u32,
    mse: f64,
    psnr_db: Option<f64>,
    ssim: f64,
    gradient_mse: Option<f64>,
    delta_e76_mean: f64,
    noisy_mse: Option<f64>,
    noise_reduction_percent: Option<f64>,
    metric_seconds: f64,
}

fn read(path: &Path) -> Result<Rgb32FImage, Box<dyn Error>> {
    let image = image::open(path)?;
    if image.color().has_alpha() && image.to_rgba16().pixels().any(|pixel| pixel[3] != 65535) {
        return Err(format!("transparent pixels are unsupported: {}", path.display()).into());
    }
    Ok(image.to_rgb32f())
}

fn run() -> Result<(), Box<dyn Error>> {
    let args = Args::parse();
    let reference = read(&args.reference)?;
    let candidate = read(&args.candidate)?;
    let noisy = args.noisy.as_deref().map(read).transpose()?;
    let start = Instant::now();
    let metrics = denoise_bench::evaluate(&reference, &candidate)?;
    let noisy_mse = noisy
        .as_ref()
        .map(|noisy| denoise_bench::mean_squared_error(&reference, noisy))
        .transpose()?;
    let noise_reduction_percent = noisy_mse
        .filter(|mse| *mse > 0.0)
        .map(|mse| (1.0 - metrics.mse / mse) * 100.0);
    let report = Report {
        width: reference.width(),
        height: reference.height(),
        mse: metrics.mse,
        psnr_db: metrics.psnr_db,
        ssim: metrics.ssim,
        gradient_mse: metrics.gradient_mse,
        delta_e76_mean: metrics.delta_e76_mean,
        noisy_mse,
        noise_reduction_percent,
        metric_seconds: start.elapsed().as_secs_f64(),
    };
    println!("{}", serde_json::to_string(&report)?);
    Ok(())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("denoise-bench: {error}");
        std::process::exit(1);
    }
}
