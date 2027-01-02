use denoise_core::sharpen;

/// Gray pixels from values in 0..=1, with an alpha that must survive.
fn photo(width: usize, height: usize, value: impl Fn(usize, usize) -> f32) -> Vec<[u16; 4]> {
    (0..width * height)
        .map(|i| {
            let gray = (value(i % width, i / width) * 65535.0).round() as u16;
            [gray, gray, gray, 60_000]
        })
        .collect()
}

/// Deterministic noise in -0.5..0.5.
fn noise(x: usize, y: usize) -> f32 {
    let mut state = (x as u64 + 1).wrapping_mul(0x9e37_79b9_7f4a_7c15)
        ^ (y as u64 + 1).wrapping_mul(0xc2b2_ae3d_27d4_eb4f);
    state = (state ^ state >> 30).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    state = (state ^ state >> 27).wrapping_mul(0x94d0_49bb_1331_11eb);
    (state >> 40) as f32 / (1_u64 << 24) as f32 - 0.5
}

/// A soft step from 0.3 to 0.6 at `distance` 0.
fn edge(distance: f32) -> f32 {
    0.3 + 0.3 / (1.0 + (-distance / 1.5).exp())
}

fn steepest(pixels: &[[u16; 4]], width: usize, y: usize) -> i32 {
    let row = &pixels[y * width..][..width];
    let changes = row
        .windows(2)
        .map(|pair| i32::from(pair[1][0]) - i32::from(pair[0][0]));
    changes.max().unwrap()
}

#[test]
fn zero_amount_changes_nothing() {
    let input = photo(40, 30, |x, _| edge(x as f32 - 20.0));
    let mut output = input.clone();
    sharpen(&mut output, 40, 30, 0.0).unwrap();
    assert_eq!(output, input);
}

#[test]
fn edges_get_steeper_without_halos() {
    let (width, height) = (160, 200);
    let input = photo(width, height, |x, _| edge(x as f32 - 80.0));
    let mut half = input.clone();
    sharpen(&mut half, width, height, 0.5).unwrap();
    let mut full = input.clone();
    sharpen(&mut full, width, height, 1.0).unwrap();
    let before = steepest(&input, width, 100);
    assert!(steepest(&half, width, 100) * 10 > before * 12);
    assert!(steepest(&full, width, 100) > steepest(&half, width, 100));
    let limit = |value: f32| (value * 65535.0) as u16;
    for pixel in &full {
        assert!((limit(0.28)..=limit(0.62)).contains(&pixel[0]));
        assert_eq!(pixel[3], 60_000);
    }
    // Rows are filtered in bands, which must not show.
    for row in full.chunks_exact(width) {
        assert_eq!(row, &full[..width]);
    }
}

#[test]
fn slanted_edges_get_steeper_too() {
    let (width, height) = (160, 160);
    let slanted = |x: usize, y: usize| edge((x as f32 - y as f32) / 2.0_f32.sqrt());
    let input = photo(width, height, slanted);
    let mut output = input.clone();
    sharpen(&mut output, width, height, 0.5).unwrap();
    assert!(steepest(&output, width, 80) * 10 > steepest(&input, width, 80) * 12);
}

#[test]
fn ramps_are_not_edges_at_the_border() {
    let input = photo(16, 16, |x, _| (x + 1) as f32 / 17.0);
    let mut output = input.clone();
    sharpen(&mut output, 16, 16, 1.0).unwrap();
    for (before, after) in input.iter().zip(&output) {
        // A tenth of the change from one pixel to the next.
        assert!(before[0].abs_diff(after[0]) < 400, "{before:?} {after:?}");
    }
}

#[test]
fn noise_is_left_alone_at_every_brightness() {
    // Brighter on the right, with noise that grows along with it.
    let (width, height) = (768, 512);
    let input = photo(width, height, |x, y| {
        let level = 0.1 + 0.6 * (x / 256) as f32 / 2.0;
        level + noise(x, y) * 0.1 * level
    });
    let mut output = input.clone();
    sharpen(&mut output, width, height, 1.0).unwrap();
    for part in 0..3 {
        // Without the surroundings of the steps.
        let columns = part * 256 + 24..part * 256 + 232;
        let (mut changed, mut count) = (0, 0);
        for y in 0..height {
            for x in columns.clone() {
                let i = y * width + x;
                changed += usize::from(input[i][0].abs_diff(output[i][0]) > 64);
                count += 1;
            }
        }
        assert!(changed * 50 < count, "{changed} of {count} in part {part}");
    }
}

#[test]
fn tiny_and_transparent_images_are_accepted() {
    for (width, height) in [(1, 1), (1, 9), (7, 2)] {
        let mut pixels = photo(width, height, |x, y| (x + y) as f32 / 20.0);
        sharpen(&mut pixels, width, height, 1.0).unwrap();
    }
    let mut pixels = photo(40, 30, |x, _| edge(x as f32 - 20.0));
    pixels.iter_mut().for_each(|pixel| pixel[3] = 0);
    let input = pixels.clone();
    sharpen(&mut pixels, 40, 30, 1.0).unwrap();
    assert_eq!(pixels, input);
}

#[test]
fn invalid_input_is_rejected() {
    let mut pixels = vec![[0; 4]; 4];
    assert!(sharpen(&mut pixels, 3, 2, 0.5).is_err());
    assert!(sharpen(&mut pixels, 0, 0, 0.5).is_err());
    for amount in [-0.1, 1.1, f32::NAN] {
        assert!(sharpen(&mut pixels, 2, 2, amount).is_err());
    }
}
