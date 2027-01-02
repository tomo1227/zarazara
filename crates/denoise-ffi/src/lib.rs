use denoise_core::{Algorithm, Image, Settings};
use std::os::raw::c_void;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZarazaraSettings {
    pub algorithm: u32,
    pub luminance_strength: f32,
    pub chroma_strength: f32,
    pub detail_preservation: f32,
    pub noise_sigma: f32,
    pub protects_edges: bool,
}

/// Receives denoising progress as a fraction in 0.0..=1.0. Called from the
/// denoising thread; must be cheap and must not call back into the engine.
pub type ZarazaraProgressFn = extern "C" fn(fraction: f32, context: *mut c_void);

/// Denoises one interleaved tile of `side * side` pixels in place, RGB unless
/// noted otherwise, given
/// the noise standard deviation of its values. Returns 0 on success.
pub type ZarazaraNetworkFn =
    extern "C" fn(rgb: *mut f32, side: usize, noise_sigma: f32, context: *mut c_void) -> i32;

#[derive(Clone, Copy)]
struct Callback<F> {
    function: F,
    context: *mut c_void,
}

/// Denoise a buffer of native-endian RGBA16 pixels.
///
/// # Safety
/// Both pointers must be aligned and valid for `sample_count` u16 elements.
/// The output must be writable and may alias the input.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_denoise_rgba16(
    input: *const u16,
    output: *mut u16,
    sample_count: usize,
    width: usize,
    height: usize,
    settings: ZarazaraSettings,
) -> i32 {
    unsafe {
        denoise_ffi(
            input,
            output,
            sample_count,
            width,
            height,
            settings,
            None,
            None,
        )
    }
}

/// As [`zarazara_denoise_rgba16`], but reports progress in 0.0..=1.0 through
/// `progress(context)` after each stage. The callback runs on the denoising
/// thread and must be cheap and non-reentrant.
///
/// # Safety
/// Same requirements as [`zarazara_denoise_rgba16`]; `progress` and
/// `context` may be null, in which case nothing is reported.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_denoise_rgba16_progress(
    input: *const u16,
    output: *mut u16,
    sample_count: usize,
    width: usize,
    height: usize,
    settings: ZarazaraSettings,
    progress: Option<ZarazaraProgressFn>,
    context: *mut c_void,
) -> i32 {
    unsafe {
        denoise_ffi(
            input,
            output,
            sample_count,
            width,
            height,
            settings,
            None,
            progress.map(|function| Callback { function, context }),
        )
    }
}

/// As [`zarazara_denoise_rgba16_progress`], but filters with a neural network
/// evaluated by `network(context)` on the calling thread. The algorithm setting
/// is ignored. Set `blind` for a network that ignores the noise sigma; detail
/// preservation then has no effect.
///
/// # Safety
/// Same requirements as [`zarazara_denoise_rgba16_progress`]. `network` must
/// stay within the `side * side * 3` floats it is given.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_denoise_rgba16_network(
    input: *const u16,
    output: *mut u16,
    sample_count: usize,
    width: usize,
    height: usize,
    settings: ZarazaraSettings,
    network: Option<ZarazaraNetworkFn>,
    blind: bool,
    progress: Option<ZarazaraProgressFn>,
    context: *mut c_void,
) -> i32 {
    let Some(function) = network else { return 1 };
    unsafe {
        denoise_ffi(
            input,
            output,
            sample_count,
            width,
            height,
            settings,
            Some((Callback { function, context }, blind)),
            progress.map(|function| Callback { function, context }),
        )
    }
}

/// Sharpen the edges of native-endian RGBA16 pixels in place, and leave areas
/// that only hold noise as they are. `amount` ranges from 0.0 to 1.0.
///
/// # Safety
/// `pixels` must be aligned, and valid and writable for `sample_count` u16
/// elements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_sharpen_rgba16(
    pixels: *mut u16,
    sample_count: usize,
    width: usize,
    height: usize,
    amount: f32,
) -> i32 {
    let result = std::panic::catch_unwind(move || {
        let expected = width.checked_mul(height).and_then(|n| n.checked_mul(4));
        if expected != Some(sample_count)
            || sample_count == 0
            || sample_count > isize::MAX as usize / std::mem::size_of::<u16>()
            || pixels.is_null()
            || !pixels.is_aligned()
        {
            return 1;
        }
        // The caller guarantees a writable buffer.
        let samples = unsafe { std::slice::from_raw_parts_mut(pixels, sample_count) };
        match denoise_core::sharpen(samples.as_chunks_mut::<4>().0, width, height, amount) {
            Ok(()) => 0,
            Err(_) => 2,
        }
    });
    result.unwrap_or(3)
}

/// Layout and levels of a Bayer mosaic.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZarazaraBayer {
    pub width: usize,
    pub height: usize,
    pub red_x: usize,
    pub red_y: usize,
    pub black: [f32; 4],
    pub white: f32,
}

/// Denoise native-endian sensor values in place with the Pro RAW Denoise method, for which
/// `network` receives interleaved RGGB tiles of `side * side * 4` floats. With
/// `map_network`, that one makes the result from tiles of `side * side * 8`
/// floats: red, green, blue and green, then the noise sigma of each. It writes
/// `side * side * 4` floats to the start and gets no single sigma.
///
/// # Safety
/// `mosaic` must be aligned, and valid and writable for `sample_count` u16
/// elements. The networks must stay within the floats they are given.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_denoise_bayer16(
    mosaic: *mut u16,
    sample_count: usize,
    bayer: ZarazaraBayer,
    detail_preservation: f32,
    protects_edges: bool,
    network: Option<ZarazaraNetworkFn>,
    map_network: Option<ZarazaraNetworkFn>,
    progress: Option<ZarazaraProgressFn>,
    context: *mut c_void,
) -> i32 {
    let result =
        std::panic::catch_unwind(move || {
            let Some(network) = network else { return 1 };
            if bayer.width.checked_mul(bayer.height) != Some(sample_count)
                || sample_count == 0
                || sample_count > isize::MAX as usize / std::mem::size_of::<u16>()
                || mosaic.is_null()
                || !mosaic.is_aligned()
            {
                return 1;
            }
            // The caller guarantees a writable buffer.
            let mosaic = unsafe { std::slice::from_raw_parts_mut(mosaic, sample_count) };
            let layout = denoise_core::Bayer {
                width: bayer.width,
                height: bayer.height,
                red: (bayer.red_x, bayer.red_y),
                black: bayer.black,
                white: bayer.white,
            };
            let call = |network: ZarazaraNetworkFn, tile: &mut [f32], side: usize, sigma: f32| {
                match network(tile.as_mut_ptr(), side, sigma, context) {
                    0 => Ok(()),
                    _ => Err(denoise_core::Error("the network failed".into())),
                }
            };
            let infer =
                |tile: &mut [f32], sigma: f32| call(network, tile, denoise_core::TILE_SIDE, sigma);
            let mapped = map_network.map(|network| {
                move |tile: &mut [f32], sigma: f32| {
                    call(network, tile, denoise_core::MAP_TILE_SIDE, sigma)
                }
            });
            let mapped = mapped.as_ref().map(|f| f as denoise_core::MapNetwork<'_>);
            let report = |fraction: f32| {
                if let Some(progress) = progress {
                    progress(fraction, context);
                }
            };
            match denoise_core::denoise_bayer(
                mosaic,
                &layout,
                detail_preservation,
                protects_edges,
                &infer,
                mapped,
                &report,
            ) {
                Ok(()) => 0,
                Err(_) => 2,
            }
        });
    result.unwrap_or(3)
}

#[cfg(target_os = "macos")]
use denoise_raw as raw;
#[cfg(not(target_os = "macos"))]
mod raw {
    pub use denoise_dng::{is_linear as becomes_linear, uncompressed as to_dng};
}

/// Whether [`zarazara_convert_to_dng`] makes a linear DNG file of a RAW file.
///
/// # Safety
/// `raw` must be readable for `raw_size` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_becomes_linear_dng(raw: *const u8, raw_size: usize) -> bool {
    if raw.is_null() || raw_size == 0 || raw_size > isize::MAX as usize {
        return false;
    }
    // The caller guarantees a readable buffer.
    let raw = unsafe { std::slice::from_raw_parts(raw, raw_size) };
    std::panic::catch_unwind(|| raw::becomes_linear(raw)).unwrap_or(false)
}

/// Converts a RAW file to an uncompressed DNG file: a linear one for X-Trans
/// and linear DNG files, and otherwise one with the Bayer pattern. Without
/// LibRaw only linear DNG files are supported. On
/// success `dng` and `dng_size` receive a buffer to release with
/// [`zarazara_free_dng`].
///
/// # Safety
/// `raw` must be readable for `raw_size` bytes, and `dng` and `dng_size` must
/// be aligned and writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_convert_to_dng(
    raw: *const u8,
    raw_size: usize,
    dng: *mut *mut u8,
    dng_size: *mut usize,
) -> i32 {
    let result = std::panic::catch_unwind(move || {
        if raw.is_null()
            || raw_size == 0
            || raw_size > isize::MAX as usize
            || dng.is_null()
            || dng_size.is_null()
        {
            return 1;
        }
        // The caller guarantees a readable buffer.
        let raw = unsafe { std::slice::from_raw_parts(raw, raw_size) };
        let Ok(file) = raw::to_dng(raw) else {
            return 2;
        };
        let file = Box::leak(file.into_boxed_slice());
        unsafe {
            dng_size.write(file.len());
            dng.write(file.as_mut_ptr());
        }
        0
    });
    result.unwrap_or(3)
}

/// Releases a buffer from [`zarazara_convert_to_dng`].
///
/// # Safety
/// The arguments must come from one successful call, and be passed only once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zarazara_free_dng(dng: *mut u8, dng_size: usize) {
    if !dng.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(dng, dng_size)) });
    }
}

#[allow(clippy::too_many_arguments)]
unsafe fn denoise_ffi(
    input: *const u16,
    output: *mut u16,
    sample_count: usize,
    width: usize,
    height: usize,
    settings: ZarazaraSettings,
    network: Option<(Callback<ZarazaraNetworkFn>, bool)>,
    progress: Option<Callback<ZarazaraProgressFn>>,
) -> i32 {
    let result = std::panic::catch_unwind(move || {
        let expected = width.checked_mul(height).and_then(|n| n.checked_mul(4));
        if width == 0
            || height == 0
            || expected != Some(sample_count)
            || sample_count > isize::MAX as usize / std::mem::size_of::<u16>()
            || input.is_null()
            || output.is_null()
            || !input.is_aligned()
            || !output.is_aligned()
        {
            return 1;
        }
        let algorithm = match settings.algorithm {
            0 => Algorithm::Bilateral,
            1 => Algorithm::Median,
            2 => Algorithm::NonLocalMeans,
            3 => Algorithm::Wavelet,
            4 => Algorithm::Bm3d,
            5 => Algorithm::TotalVariation,
            _ if network.is_some() => Algorithm::Bilateral,
            _ => return 1,
        };
        let noise_sigma = if settings.noise_sigma == -1.0 {
            None
        } else {
            Some(settings.noise_sigma)
        };
        let settings = Settings {
            algorithm,
            luminance_strength: settings.luminance_strength,
            chroma_strength: settings.chroma_strength,
            detail_preservation: settings.detail_preservation,
            noise_sigma,
            protect_edges: settings.protects_edges,
        };
        // The caller guarantees a readable buffer. Its borrow ends before writing output.
        let pixels = unsafe { std::slice::from_raw_parts(input, sample_count) }
            .as_chunks::<4>()
            .0
            .iter()
            .map(|p| {
                [
                    f32::from(p[0]) / 65535.0,
                    f32::from(p[1]) / 65535.0,
                    f32::from(p[2]) / 65535.0,
                    f32::from(p[3]) / 65535.0,
                ]
            })
            .collect();
        let source = Image {
            width,
            height,
            pixels,
        };
        let noop = |_: f32| {};
        let report: &dyn Fn(f32) = match progress {
            Some(callback) => &move |fraction: f32| (callback.function)(fraction, callback.context),
            None => &noop,
        };
        let result = match network {
            Some((network, blind)) => {
                let noise_input = if blind {
                    denoise_core::NoiseInput::Blind
                } else {
                    denoise_core::NoiseInput::Given
                };
                let infer = |rgb: &mut [f32], sigma: f32| {
                    let side = denoise_core::TILE_SIDE;
                    match (network.function)(rgb.as_mut_ptr(), side, sigma, network.context) {
                        0 => Ok(()),
                        _ => Err(denoise_core::Error("the network failed".into())),
                    }
                };
                denoise_core::denoise_with_network(&source, &settings, &infer, noise_input, report)
            }
            None => denoise_core::denoise_with_progress(&source, &settings, report),
        };
        let result = match result {
            Ok(result) => result,
            Err(_) => return 2,
        };
        // The caller guarantees a writable buffer; no input borrow remains here.
        let output = unsafe { std::slice::from_raw_parts_mut(output, sample_count) };
        for (destination, sample) in output.iter_mut().zip(result.pixels.iter().flatten()) {
            *destination = (sample * 65535.0).round() as u16;
        }
        0
    });
    result.unwrap_or(3)
}
