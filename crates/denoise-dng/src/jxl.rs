//! JPEG XL, as DNG files use it since version 1.7.

use jxl_oxide::{JxlImage, JxlThreadPool};
use std::error::Error;

/// Returns the three colors of all pixels, interleaved, in rows. They have
/// `bits` bits, whatever the precision inside of the image is.
pub fn decode(bytes: &[u8], bits: u32) -> Result<Vec<u16>, Box<dyn Error>> {
    // The tiles are already decoded in parallel.
    let mut image = JxlImage::builder()
        .pool(JxlThreadPool::none())
        .read(bytes)
        .map_err(|error| error.to_string())?;
    if image.pixel_format().is_grayscale() {
        return Err("unsupported JPEG XL image".into());
    }
    if !image.is_loading_done() {
        return Err("the JPEG XL data ends too early".into());
    }
    // Lossy images have colors of their own inside, and come out as sRGB unless
    // they go back to the profile of the file.
    if image.image_header().metadata.xyb_encoded
        && let Some(profile) = image.original_icc().map(<[u8]>::to_vec)
    {
        image
            .request_icc(&profile)
            .map_err(|error| error.to_string())?;
    }
    let render = image.render_frame(0).map_err(|error| error.to_string())?;
    let mut stream = render.stream_no_alpha();
    if stream.channels() != 3 {
        return Err("unsupported JPEG XL image".into());
    }
    let mut values = vec![0_f32; stream.width() as usize * stream.height() as usize * 3];
    if stream.write_to_buffer(&mut values) != values.len() {
        return Err("damaged JPEG XL image".into());
    }
    let white = ((1_u32 << bits) - 1) as f32;
    Ok(values
        .iter()
        .map(|v| (v * white).round().clamp(0.0, white) as u16)
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    const WIDTH: usize = 48;
    const HEIGHT: usize = 40;

    fn smooth() -> Vec<u16> {
        (0..WIDTH * HEIGHT)
            .flat_map(|i| {
                let (x, y) = ((i % WIDTH) as u16, (i / WIDTH) as u16);
                [8000 + x * 500, 6000 + y * 600, 9000 + (x + y) * 300]
            })
            .collect()
    }

    #[test]
    fn decodes_lossless_images_exactly() {
        let count = WIDTH * HEIGHT * 3;
        let expected: Vec<u16> = (0..count).map(|i| (i * 7 % 4096) as u16).collect();
        let file = include_bytes!("../tests/data/lossless12.jxl");
        assert_eq!(decode(file, 12).unwrap(), expected);
        let expected: Vec<u16> = (0..count).map(|i| (i * 11) as u16).collect();
        let file = include_bytes!("../tests/data/lossless16.jxl");
        assert_eq!(decode(file, 16).unwrap(), expected);
    }

    #[test]
    fn decodes_lossy_images_to_their_own_colors() {
        for file in [
            &include_bytes!("../tests/data/lossy16.jxl")[..],
            include_bytes!("../tests/data/lossy16_icc.jxl"),
        ] {
            let values = decode(file, 16).unwrap();
            for (value, expected) in values.iter().zip(smooth()) {
                assert!(
                    value.abs_diff(expected) < 1500,
                    "{value} instead of {expected}"
                );
            }
        }
    }

    #[test]
    fn damaged_images_are_errors() {
        let file = include_bytes!("../tests/data/lossless16.jxl");
        for length in [0, 2, 20, file.len() / 2, file.len() - 20] {
            assert!(decode(&file[..length], 16).is_err(), "{length}");
        }
    }
}
