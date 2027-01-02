use denoise_ffi::{
    ZarazaraBayer, ZarazaraSettings, zarazara_denoise_bayer16, zarazara_denoise_rgba16,
    zarazara_sharpen_rgba16,
};

fn settings() -> ZarazaraSettings {
    ZarazaraSettings {
        algorithm: 1,
        luminance_strength: 1.0,
        chroma_strength: 1.0,
        detail_preservation: 0.7,
        noise_sigma: -1.0,
        protects_edges: false,
    }
}

#[test]
fn ffi_denoises_and_accepts_in_place_output() {
    let mut image = vec![32768_u16; 5 * 5 * 4];
    for pixel in image.as_chunks_mut::<4>().0 {
        pixel[3] = 65535;
    }
    image[12 * 4..12 * 4 + 3].fill(65535);
    let result = unsafe {
        zarazara_denoise_rgba16(
            image.as_ptr(),
            image.as_mut_ptr(),
            image.len(),
            5,
            5,
            settings(),
        )
    };
    assert_eq!(result, 0);
    assert!((image[12 * 4] as i32 - 32768).abs() <= 1);
    assert_eq!(image[12 * 4 + 3], 65535);
}

#[test]
fn ffi_rejects_invalid_input_without_changing_output() {
    let input = [0_u16; 4];
    let mut output = [42_u16; 4];
    let mut invalid = settings();
    invalid.luminance_strength = f32::NAN;
    let result =
        unsafe { zarazara_denoise_rgba16(input.as_ptr(), output.as_mut_ptr(), 4, 1, 1, invalid) };
    assert_eq!(result, 2);
    assert_eq!(output, [42; 4]);
    let result = unsafe {
        zarazara_denoise_rgba16(
            input.as_ptr(),
            output.as_mut_ptr(),
            4,
            usize::MAX,
            2,
            settings(),
        )
    };
    assert_eq!(result, 1);
    assert_eq!(output, [42; 4]);
}

#[test]
fn ffi_wavelet_accepts_opaque_input_and_rejects_transparency() {
    let mut input = [32768_u16; 4 * 4 * 4];
    for (index, pixel) in input.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        pixel[..3].fill(if index % 2 == 0 { 31000 } else { 35000 });
        pixel[3] = 65535;
    }
    let mut output = vec![0_u16; input.len()];
    let mut opts = settings();
    opts.algorithm = 3;
    opts.noise_sigma = 0.05;
    let result = unsafe {
        zarazara_denoise_rgba16(input.as_ptr(), output.as_mut_ptr(), input.len(), 4, 4, opts)
    };
    assert_eq!(result, 0);
    input[3] = 0;
    output.fill(42);
    let result = unsafe {
        zarazara_denoise_rgba16(input.as_ptr(), output.as_mut_ptr(), input.len(), 4, 4, opts)
    };
    assert_eq!(result, 2);
    assert!(output.iter().all(|&value| value == 42));
}

#[test]
fn ffi_bm3d_and_total_variation_are_available() {
    let mut input = [32768_u16; 8 * 8 * 4];
    for (index, pixel) in input.as_chunks_mut::<4>().0.iter_mut().enumerate() {
        pixel[..3].fill(if index % 2 == 0 { 31000 } else { 35000 });
        pixel[3] = 65535;
    }

    for algorithm in [4, 5] {
        let mut output = [0_u16; 8 * 8 * 4];
        let mut opts = settings();
        opts.algorithm = algorithm;
        opts.noise_sigma = 0.05;
        let result = unsafe {
            zarazara_denoise_rgba16(input.as_ptr(), output.as_mut_ptr(), input.len(), 8, 8, opts)
        };
        assert_eq!(result, 0, "algorithm={algorithm}");
        assert_ne!(input, output, "algorithm={algorithm}");
    }
}

#[test]
fn ffi_progress_reports_monotonic_fractions() {
    use std::sync::Mutex;

    let input = vec![32768_u16; 32 * 32 * 4];
    let mut output = vec![0_u16; input.len()];
    let reports: Mutex<Vec<f32>> = Mutex::new(Vec::new());
    // The C callback receives a context pointer; in tests it points at the
    // shared report list.
    extern "C" fn callback(fraction: f32, context: *mut std::os::raw::c_void) {
        let context = unsafe { &*(context as *const Mutex<Vec<f32>>) };
        context.lock().unwrap().push(fraction);
    }
    let context = &reports as *const Mutex<Vec<f32>> as *mut std::os::raw::c_void;
    let status = unsafe {
        denoise_ffi::zarazara_denoise_rgba16_progress(
            input.as_ptr(),
            output.as_mut_ptr(),
            input.len(),
            32,
            32,
            settings(),
            Some(callback),
            context,
        )
    };
    assert_eq!(status, 0);
    let reports = reports.lock().unwrap();
    assert!(!reports.is_empty());
    assert!(reports.iter().all(|f| (0.0..=1.0).contains(f)));
    let mut sorted = reports.clone();
    sorted.sort_by(|a, b| a.total_cmp(b));
    assert_eq!(&sorted, &*reports, "progress must be monotonic");
}

#[test]
fn ffi_progress_null_callback_is_allowed() {
    let input = vec![32768_u16; 8 * 8 * 4];
    let mut output = vec![0_u16; input.len()];
    let status = unsafe {
        denoise_ffi::zarazara_denoise_rgba16_progress(
            input.as_ptr(),
            output.as_mut_ptr(),
            input.len(),
            8,
            8,
            settings(),
            None,
            std::ptr::null_mut(),
        )
    };
    assert_eq!(status, 0);
}

#[test]
fn ffi_rejects_invalid_mosaics() {
    extern "C" fn network(_: *mut f32, _: usize, _: f32, _: *mut std::ffi::c_void) -> i32 {
        0
    }
    let layout = ZarazaraBayer {
        width: 4,
        height: 4,
        red_x: 0,
        red_y: 0,
        black: [512.0; 4],
        white: 16383.0,
    };
    let mut mosaic = [600_u16; 16];
    let mut run = |count, network| unsafe {
        zarazara_denoise_bayer16(
            mosaic.as_mut_ptr(),
            count,
            layout,
            0.7,
            true,
            network,
            None,
            None,
            std::ptr::null_mut(),
        )
    };
    assert_eq!(run(15, Some(network)), 1);
    assert_eq!(run(16, None), 1);
    // Too small to estimate the noise.
    assert_eq!(run(16, Some(network)), 2);
    assert_eq!(mosaic, [600; 16]);
}

#[test]
fn ffi_sharpens_in_place_and_rejects_invalid_input() {
    let (width, height) = (64, 48);
    let input: Vec<u16> = (0..width * height)
        .flat_map(|i| {
            let distance = (i % width) as f32 - 32.0;
            let gray = (20_000.0 + 20_000.0 / (1.0 + (-distance / 1.5).exp())) as u16;
            [gray, gray, gray, 65535]
        })
        .collect();
    let mut pixels = input.clone();
    let mut sharpen = |sample_count: usize, width: usize, amount: f32| {
        let result = unsafe {
            zarazara_sharpen_rgba16(pixels.as_mut_ptr(), sample_count, width, height, amount)
        };
        (result, pixels != input)
    };
    assert_eq!(sharpen(input.len(), width, f32::NAN), (2, false));
    assert_eq!(sharpen(input.len(), width + 1, 0.5), (1, false));
    assert_eq!(sharpen(0, 0, 0.5), (1, false));
    assert_eq!(sharpen(input.len(), width, 0.5), (0, true));
    let result = unsafe { zarazara_sharpen_rgba16(std::ptr::null_mut(), 4, 1, 1, 0.5) };
    assert_eq!(result, 1);
}
