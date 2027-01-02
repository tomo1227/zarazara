//! Repackages a RAW file as an uncompressed DNG file, so that decoders that
//! read plain sensor values can use it.

use crate::linear;

use rsraw_sys::libraw_colordata_t;
use std::error::Error;

type Rational = (u32, u32);

enum Value {
    Bytes(Vec<u8>),
    Text(String),
    Shorts(Vec<u16>),
    Longs(Vec<u32>),
    Rationals(Vec<Rational>),
    SignedRationals(Vec<(i32, i32)>),
}

impl Value {
    /// The TIFF type, the number of values and their little-endian bytes.
    fn encode(&self) -> (u16, usize, Vec<u8>) {
        match self {
            Self::Bytes(v) => (1, v.len(), v.clone()),
            Self::Text(v) => {
                let mut bytes: Vec<u8> = v.bytes().filter(|&b| b != 0).collect();
                bytes.push(0);
                (2, bytes.len(), bytes)
            }
            Self::Shorts(v) => (3, v.len(), v.iter().flat_map(|v| v.to_le_bytes()).collect()),
            Self::Longs(v) => (4, v.len(), v.iter().flat_map(|v| v.to_le_bytes()).collect()),
            Self::Rationals(v) => {
                let parts = v.iter().flat_map(|v| [v.0, v.1]);
                (5, v.len(), parts.flat_map(u32::to_le_bytes).collect())
            }
            Self::SignedRationals(v) => {
                let parts = v.iter().flat_map(|v| [v.0, v.1]);
                (10, v.len(), parts.flat_map(i32::to_le_bytes).collect())
            }
        }
    }
}

/// Appends a directory and returns its offset. Tags must be in order.
fn append_directory(file: &mut Vec<u8>, tags: &[(u16, Value)]) -> Result<u32, Box<dyn Error>> {
    debug_assert!(tags.is_sorted_by(|a, b| a.0 < b.0));
    let align = |file: &mut Vec<u8>| file.resize(file.len().next_multiple_of(2), 0);
    let mut entries = Vec::with_capacity(tags.len() * 12);
    for (tag, value) in tags {
        let (kind, count, mut bytes) = value.encode();
        entries.extend(tag.to_le_bytes());
        entries.extend(kind.to_le_bytes());
        entries.extend(u32::try_from(count)?.to_le_bytes());
        if bytes.len() <= 4 {
            bytes.resize(4, 0);
            entries.extend(bytes);
        } else {
            align(file);
            entries.extend(u32::try_from(file.len())?.to_le_bytes());
            file.extend(bytes);
        }
    }
    align(file);
    let offset = u32::try_from(file.len())?;
    file.extend(u16::try_from(tags.len())?.to_le_bytes());
    file.extend(entries);
    file.extend(0_u32.to_le_bytes());
    Ok(offset)
}

fn rational(value: f32) -> Rational {
    let scale = if value < 1000.0 { 1_000_000 } else { 1 };
    (
        (f64::from(value.max(0.0)) * f64::from(scale)).round() as u32,
        scale,
    )
}

/// The left, top, width and height that an ARW file recommends to show.
/// LibRaw replaces them with the aspect ratio set in the camera.
fn arw_crop(file: &[u8]) -> Option<[usize; 4]> {
    let short = |at: usize| Some(u16::from_le_bytes(file.get(at..at + 2)?.try_into().ok()?));
    let long = |at: usize| {
        let bytes = file.get(at..at + 4)?.try_into().ok()?;
        Some(u32::from_le_bytes(bytes) as usize)
    };
    if !file.starts_with(b"II*\0") {
        return None;
    }
    // The values of a tag, which are all of type LONG.
    let values = |directory: usize, tag: u16| {
        let entry = (0..short(directory)? as usize)
            .map(|index| directory + 2 + index * 12)
            .find(|&entry| short(entry) == Some(tag))?;
        let count = long(entry + 4)?;
        if short(entry + 2)? != 4 || count > 16 {
            return None;
        }
        let start = if count == 1 {
            entry + 8
        } else {
            long(entry + 8)?
        };
        (0..count)
            .map(|i| long(start + i * 4))
            .collect::<Option<Vec<_>>>()
    };
    let directories = values(long(4)?, 330)?;
    directories.into_iter().find_map(|directory| {
        let origin: [usize; 2] = values(directory, 50719)?.try_into().ok()?;
        let size: [usize; 2] = values(directory, 50720)?.try_into().ok()?;
        Some([origin[0], origin[1], size[0], size[1]])
    })
}

/// As [`arw_crop`], for RAF files.
fn raf_crop(file: &[u8]) -> Option<[usize; 4]> {
    let short = |at: usize| {
        let bytes = file.get(at..at.checked_add(2)?)?.try_into().ok()?;
        Some(u16::from_be_bytes(bytes) as usize)
    };
    let long = |at: usize| Some(short(at)? << 16 | short(at + 2)?);
    if !file.starts_with(b"FUJIFILMCCD-RAW") {
        return None;
    }
    // A list of tags, each with its size.
    let mut at = long(92)?;
    let count = long(at)?.min(256);
    at += 4;
    let (mut origin, mut size) = (None, None);
    for _ in 0..count {
        let pair = Some((short(at + 4)?, short(at + 6)?));
        match (short(at)?, short(at + 2)?) {
            (0x110, 4) => origin = pair,
            (0x111, 4) => size = pair,
            _ => {}
        }
        at += 4 + short(at + 2)?;
    }
    let ((top, left), (height, width)) = (origin?, size?);
    Some([left, top, width, height])
}

/// The matrix from XYZ to the colors of the sensor, in units of 1/10000, and
/// the EXIF number of the light that it is for.
fn color_matrix(color: &libraw_colordata_t, model: &str) -> Option<([i32; 9], u16)> {
    const D65: u16 = 21;
    // From LibRaw after version 0.22.3.
    const NIKON_Z5_2: [i32; 9] = [13133, -5542, -1280, -4325, 12543, 1972, 34, 792, 7662];

    let flat = |rows: &[[f32; 3]]| {
        let mut values = [0; 9];
        for (value, v) in values.iter_mut().zip(rows[..3].iter().flatten()) {
            *value = (v * 10_000.0).round() as i32;
        }
        values
    };
    // DNG files have their own, which fits better than that of LibRaw.
    let own = |is_usable: fn(u16) -> bool| {
        color
            .dng_color
            .iter()
            .filter(|v| is_usable(v.illuminant))
            .map(|v| (flat(&v.colormatrix), v.illuminant))
            .find(|v| v.0 != [0; 9])
    };
    own(|light| light == D65)
        .or_else(|| Some((flat(&color.cam_xyz), D65)).filter(|v| v.0 != [0; 9]))
        .or_else(|| own(|light| (1..255).contains(&light)))
        .or_else(|| (model == "Z5_2").then_some((NIKON_Z5_2, D65)))
}

/// Converts the contents of a RAW file. Those from a sensor with a Bayer
/// pattern keep it. Others become linear DNG files, with three colors in every
/// pixel: X-Trans, which is interpolated, and DNG files that are linear already.
pub fn to_dng(bytes: &[u8]) -> Result<Vec<u8>, Box<dyn Error>> {
    if denoise_dng::is_linear(bytes) {
        return denoise_dng::uncompressed(bytes);
    }
    let mut raw = rsraw::RawImage::open(bytes)?;
    raw.unpack()?;
    let make = raw.make().into_owned();
    let model = raw.model().into_owned();
    let exposure = [raw.shutter(), raw.aperture(), raw.focal_len()].map(rational);
    let iso = raw.iso_speed();
    // In local time, like cameras write it. Without a date LibRaw has 0.
    let date = raw
        .datetime()
        .filter(|date| date.timestamp() > 0)
        .map(|date| date.format("%Y:%m:%d %H:%M:%S").to_string());
    let lens = raw.lens_info().lens_name;

    let data = raw.as_mut();
    let sizes = data.rawdata.sizes;
    let color = &data.rawdata.color;
    let filters = data.rawdata.iparams.filters;
    let is_xtrans = filters == linear::XTRANS;
    let channel = |y: usize, x: usize| (filters >> ((((y * 2) & 14) + (x & 1)) * 2)) as usize & 3;
    if !is_xtrans
        && (filters <= 1000 || (0..8).any(|y| (0..2).any(|x| channel(y, x) != channel(y % 2, x))))
        || data.rawdata.ioparams.fuji_width != 0
        || data.rawdata.raw_image.is_null()
    {
        return Err("only RAW files with a Bayer or X-Trans pattern can be converted".into());
    }
    // Red, green and blue are 0, 1 and 2; the second green may be 3.
    let places = [(0, 0), (0, 1), (1, 0), (1, 1)];
    let pattern = places.map(|(y, x)| {
        if channel(y, x) == 3 {
            1
        } else {
            channel(y, x) as u8
        }
    });
    if !is_xtrans
        && !matches!(
            pattern,
            [0, 1, 1, 2] | [2, 1, 1, 0] | [1, 0, 2, 1] | [1, 2, 0, 1]
        )
    {
        return Err("unsupported Bayer pattern".into());
    }

    let (left, top) = (sizes.left_margin as usize, sizes.top_margin as usize);
    let (raw_width, raw_height) = (sizes.raw_width as usize, sizes.raw_height as usize);
    let stride = sizes.raw_pitch as usize / 2;
    // LibRaw may leave out the last column and row, which cameras count.
    let even = |size: u16, margin: usize, limit: usize| {
        let size = size as usize;
        if is_xtrans {
            return size;
        }
        let rounded = size.next_multiple_of(2);
        if margin + rounded <= limit {
            rounded
        } else {
            size
        }
    };
    let width = even(sizes.width, left, raw_width);
    let height = even(sizes.height, top, raw_height);
    if width == 0
        || height == 0
        || left + width > raw_width
        || top + height > raw_height
        || stride < raw_width
    {
        return Err("invalid RAW dimensions".into());
    }

    // The camera leaves out a few pixels at the edges. A much smaller part is
    // the aspect ratio set in the camera, which Apple's decoder ignores too.
    let crop = &sizes.raw_inset_crops[0];
    let crop = [crop.cleft, crop.ctop, crop.cwidth, crop.cheight].map(usize::from);
    let is_arw = make.eq_ignore_ascii_case("sony") && data.rawdata.iparams.dng_version == 0;
    let [crop_left, crop_top, crop_width, crop_height] = if is_arw {
        arw_crop(bytes)
    } else {
        raf_crop(bytes)
    }
    .unwrap_or(crop);
    let crop_size = (crop_width, crop_height);
    let crop_origin = crop_left
        .checked_sub(left)
        .zip(crop_top.checked_sub(top))
        .filter(|origin| origin.0 + crop_size.0 <= width && origin.1 + crop_size.1 <= height)
        .filter(|_| crop_size.0 * 50 >= width * 49 && crop_size.1 * 50 >= height * 49);
    let (crop_origin, crop_size) = match crop_origin {
        Some(origin) => (origin, crop_size),
        None => ((0, 0), (width, height)),
    };

    let (black_height, black_width) = (color.cblack[4] as usize, color.cblack[5] as usize);
    let has_pattern = !is_xtrans && black_height != 0 && black_width != 0;
    if has_pattern && (2 % black_height != 0 || 2 % black_width != 0) {
        return Err("unsupported black level pattern".into());
    }
    let black = places.map(|(y, x)| {
        let local = if has_pattern {
            color.cblack[6 + y % black_height * black_width + x % black_width]
        } else {
            0
        };
        color.black + color.cblack[channel(y, x)] + local
    });
    let white = color.maximum;
    if !is_xtrans && (white > u32::from(u16::MAX) || black.iter().any(|&black| black >= white)) {
        return Err("unsupported black or white level".into());
    }

    let balance = [color.cam_mul, color.pre_mul]
        .into_iter()
        .find(|v| v[..3].iter().all(|v| v.is_finite() && *v > 0.0))
        .ok_or("the RAW file has no white balance")?;
    let neutral = [0, 1, 2].map(|i| rational(balance[1] / balance[i]));
    let (matrix, light) =
        color_matrix(color, &model).ok_or("the colors of this camera are unknown")?;
    let matrix = matrix.map(|v| (v, 10_000)).to_vec();
    let orientation = match sizes.flip {
        3 => 3,
        5 => 8,
        6 => 6,
        _ => 1,
    };
    let name = if model.starts_with(&make) {
        model
    } else {
        format!("{make} {model}")
    };
    // Apple's decoder ignores the black level of DNG files with the name of an
    // Olympus camera that it knows, which makes photos purple.
    let unique_name = if make.eq_ignore_ascii_case("olympus") {
        format!("{name} DNG")
    } else {
        name.clone()
    };
    // LibRaw has -999 for files without it.
    let exposure_offset = Some(color.dng_levels.baseline_exposure)
        .filter(|v| (-16.0..=16.0).contains(v))
        .map(|v| ((v * 10_000.0).round() as i32, 10_000));

    let samples = if is_xtrans { 3 } else { 1 };
    let size = width * height * samples * 2;
    let mut file = Vec::with_capacity(size + 4096);
    file.extend([0x49, 0x49, 42, 0, 0, 0, 0, 0]);
    let mut format = if is_xtrans {
        let photo = linear::interpolate(bytes, height, [0, 1, 2].map(|i| balance[i]))?;
        file.extend(photo.pixels.iter().flatten().flat_map(|v| v.to_le_bytes()));
        vec![
            (262, Value::Shorts(vec![34892])),
            (50713, Value::Shorts(vec![1, 1])),
            (50714, Value::Longs(vec![photo.black; 3])),
            (50717, Value::Longs(vec![65535; 3])),
        ]
    } else {
        // LibRaw owns this buffer until its handle is dropped.
        let values =
            unsafe { std::slice::from_raw_parts(data.rawdata.raw_image, stride * raw_height) };
        for row in values.chunks_exact(stride).skip(top).take(height) {
            file.extend(row[left..left + width].iter().flat_map(|v| v.to_le_bytes()));
        }
        vec![
            (262, Value::Shorts(vec![32803])),
            (33421, Value::Shorts(vec![2, 2])),
            (33422, Value::Bytes(pattern.to_vec())),
            (50710, Value::Bytes(vec![0, 1, 2])),
            (50711, Value::Shorts(vec![1])),
            (50713, Value::Shorts(vec![2, 2])),
            (50714, Value::Longs(black.to_vec())),
            (50717, Value::Longs(vec![white])),
        ]
    };
    let [shutter, aperture, focal_length] = exposure;
    let mut exif = vec![
        (33434, Value::Rationals(vec![shutter])),
        (33437, Value::Rationals(vec![aperture])),
        // Too small for the highest ISO, which the next two tags hold.
        (34855, Value::Shorts(vec![iso.min(65535) as u16])),
        (34864, Value::Shorts(vec![2])),
        (34866, Value::Longs(vec![iso])),
    ];
    exif.extend(date.map(|date| (36867, Value::Text(date))));
    exif.push((37386, Value::Rationals(vec![focal_length])));
    if !lens.is_empty() {
        exif.push((42036, Value::Text(lens)));
    }
    let exif = append_directory(&mut file, &exif)?;
    format.extend([
        (254, Value::Longs(vec![0])),
        (256, Value::Longs(vec![width as u32])),
        (257, Value::Longs(vec![height as u32])),
        (258, Value::Shorts(vec![16; samples])),
        (259, Value::Shorts(vec![1])),
        (271, Value::Text(make)),
        (272, Value::Text(name)),
        (273, Value::Longs(vec![8])),
        (274, Value::Shorts(vec![orientation])),
        (277, Value::Shorts(vec![samples as u16])),
        (278, Value::Longs(vec![height as u32])),
        (279, Value::Longs(vec![u32::try_from(size)?])),
        (284, Value::Shorts(vec![1])),
        (34665, Value::Longs(vec![exif])),
        (50706, Value::Bytes(vec![1, 4, 0, 0])),
        (50707, Value::Bytes(vec![1, 1, 0, 0])),
        (50708, Value::Text(unique_name)),
        (
            50719,
            Value::Longs(vec![crop_origin.0 as u32, crop_origin.1 as u32]),
        ),
        (
            50720,
            Value::Longs(vec![crop_size.0 as u32, crop_size.1 as u32]),
        ),
        (50721, Value::SignedRationals(matrix)),
        (50728, Value::Rationals(neutral.to_vec())),
        (50778, Value::Shorts(vec![light])),
    ]);
    format.extend(exposure_offset.map(|v| (50730, Value::SignedRationals(vec![v]))));
    format.sort_by_key(|tag| tag.0);
    let directory = append_directory(&mut file, &format)?;
    file[4..8].copy_from_slice(&directory.to_le_bytes());
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn directory_stores_short_values_inline_and_others_before_it() {
        let mut file = vec![0; 9];
        let offset = append_directory(
            &mut file,
            &[
                (1, Value::Shorts(vec![7])),
                (2, Value::Text("abcde".into())),
            ],
        )
        .unwrap() as usize;
        assert_eq!(&file[10..16], b"abcde\0");
        assert_eq!(offset, 16);
        assert_eq!(file[offset..offset + 2], [2, 0]);
        assert_eq!(
            file[offset + 2..offset + 14],
            [1, 0, 3, 0, 1, 0, 0, 0, 7, 0, 0, 0]
        );
        assert_eq!(
            file[offset + 14..offset + 26],
            [2, 0, 2, 0, 6, 0, 0, 0, 10, 0, 0, 0]
        );
        assert_eq!(file[offset + 26..], [0; 4]);
    }

    #[test]
    fn finds_the_recommended_crop_of_arw_files() {
        let mut file = b"II*\0\0\0\0\0".to_vec();
        let crop = [
            (50719, Value::Longs(vec![12, 14])),
            (50720, Value::Longs(vec![6000, 4000])),
        ];
        let sensor = append_directory(&mut file, &crop).unwrap();
        let first = append_directory(&mut file, &[(330, Value::Longs(vec![sensor]))]).unwrap();
        file[4..8].copy_from_slice(&first.to_le_bytes());
        assert_eq!(arw_crop(&file), Some([12, 14, 6000, 4000]));
        assert_eq!(arw_crop(&file[..file.len() - 8]), None);
        assert_eq!(arw_crop(b"II*\0"), None);
    }

    #[test]
    fn finds_the_recommended_crop_of_raf_files() {
        let mut file = b"FUJIFILMCCD-RAW ".to_vec();
        file.resize(100, 0);
        file[92..96].copy_from_slice(&100_u32.to_be_bytes());
        file.extend(3_u32.to_be_bytes());
        for values in [
            [0x100, 4, 4182, 6384],
            [0x110, 4, 13, 6],
            [0x111, 4, 4160, 6240],
        ] {
            file.extend(values.iter().flat_map(|v: &u16| v.to_be_bytes()));
        }
        assert_eq!(raf_crop(&file), Some([6, 13, 6240, 4160]));
        assert_eq!(raf_crop(&file[..file.len() - 1]), None);
        assert_eq!(raf_crop(b"FUJIFILMCCD-RAW "), None);
    }

    #[test]
    fn rejects_other_files() {
        assert!(to_dng(b"not a RAW file").is_err());
        assert!(to_dng(&[]).is_err());
    }

    const XTRANS: [u8; 36] = [
        1, 2, 1, 1, 0, 1, 0, 1, 0, 2, 1, 2, 1, 2, 1, 1, 0, 1, 1, 0, 1, 1, 2, 1, 2, 1, 2, 0, 1, 0,
        1, 0, 1, 1, 2, 1,
    ];

    /// The tags of a DNG file with `values` after the header.
    fn dng(values: &[u16], side: usize, format: Vec<(u16, Value)>) -> Vec<u8> {
        let mut file = b"II*\0\0\0\0\0".to_vec();
        file.extend(values.iter().flat_map(|v| v.to_le_bytes()));
        let matrix = [1, 0, 0, 0, 1, 0, 0, 0, 1].map(|v| (v, 1)).to_vec();
        let mut tags = vec![
            (254, Value::Longs(vec![0])),
            (256, Value::Longs(vec![side as u32])),
            (257, Value::Longs(vec![side as u32])),
            (259, Value::Shorts(vec![1])),
            (271, Value::Text("FUJIFILM".into())),
            (272, Value::Text("X-T4".into())),
            (273, Value::Longs(vec![8])),
            (278, Value::Longs(vec![side as u32])),
            (279, Value::Longs(vec![values.len() as u32 * 2])),
            (50706, Value::Bytes(vec![1, 4, 0, 0])),
            (50721, Value::SignedRationals(matrix)),
            (50728, Value::Rationals(vec![(1, 2), (1, 1), (4, 5)])),
            (50778, Value::Shorts(vec![21])),
        ];
        tags.extend(format);
        tags.sort_by_key(|tag| tag.0);
        let directory = append_directory(&mut file, &tags).unwrap();
        file[4..8].copy_from_slice(&directory.to_le_bytes());
        file
    }

    fn shorts(bytes: &[u8]) -> Vec<u16> {
        bytes
            .as_chunks::<2>()
            .0
            .iter()
            .map(|v| u16::from_le_bytes(*v))
            .collect()
    }

    #[test]
    fn xtrans_becomes_linear_without_cutting_off_dark_values() {
        let side = 1600;
        // Gray, and darker than black in one half.
        let level = |y: usize| if y < side / 2 { -100.0 } else { 4000.0 };
        let values: Vec<u16> = (0..side * side)
            .map(|i| {
                let (y, x) = (i / side, i % side);
                let color = [0.5, 1.0, 0.8][XTRANS[y % 6 * 6 + x % 6] as usize];
                let gray = level(y);
                (1000.0 + if gray < 0.0 { gray } else { gray * color }) as u16
            })
            .collect();
        let file = dng(
            &values,
            side,
            vec![
                (258, Value::Shorts(vec![16])),
                (262, Value::Shorts(vec![32803])),
                (277, Value::Shorts(vec![1])),
                (33421, Value::Shorts(vec![6, 6])),
                (33422, Value::Bytes(XTRANS.to_vec())),
                (50714, Value::Longs(vec![1000])),
                (50717, Value::Longs(vec![16000])),
            ],
        );
        assert!(crate::becomes_linear(&file));
        let pixels = shorts(&to_dng(&file).unwrap()[8..8 + side * side * 6]);
        let pixel = |y: usize| {
            let start = (y * side + side / 2) * 3;
            [0, 1, 2].map(|i| f64::from(pixels[start + i]) / 65535.0 * 16000.0 - 1000.0)
        };
        for (y, expected) in [
            (side / 4, [-100.0; 3]),
            (side * 3 / 4, [2000.0, 4000.0, 3200.0]),
        ] {
            for (value, expected) in pixel(y).iter().zip(expected) {
                assert!(
                    (value - expected).abs() < 4.0,
                    "{value} instead of {expected}"
                );
            }
        }
    }

    #[test]
    fn linear_files_keep_their_values_and_other_tags() {
        let side = 64;
        let values: Vec<u16> = (0..side * side * 3).map(|i| (i % 4000) as u16).collect();
        let file = dng(
            &values,
            side,
            vec![
                (258, Value::Shorts(vec![16; 3])),
                (262, Value::Shorts(vec![34892])),
                (277, Value::Shorts(vec![3])),
                (284, Value::Shorts(vec![1])),
                (50712, Value::Shorts((0..4000).map(|v| v * 2).collect())),
                (50730, Value::SignedRationals(vec![(5, 2)])),
            ],
        );
        assert!(crate::becomes_linear(&file));
        let converted = to_dng(&file).unwrap();
        // The original comes first, except for the link to its directory.
        assert_eq!(converted[8..file.len()], file[8..]);
        let start = file.len().next_multiple_of(2);
        let expected: Vec<u16> = values.iter().map(|v| v * 2).collect();
        assert_eq!(shorts(&converted[start..start + side * side * 6]), expected);
        let directory = u32::from_le_bytes(converted[4..8].try_into().unwrap()) as usize;
        let tags: Vec<u16> = converted[directory + 2..]
            .as_chunks::<12>()
            .0
            .iter()
            .take(shorts(&converted[directory..directory + 2])[0] as usize)
            .map(|entry| u16::from_le_bytes([entry[0], entry[1]]))
            .collect();
        assert!(tags.is_sorted());
        assert!(tags.contains(&50730) && tags.contains(&50717));
        assert!(!tags.contains(&50712));
        // Converting again changes nothing but the size.
        assert!(crate::becomes_linear(&converted));
    }

    #[test]
    fn olympus_cameras_get_a_name_that_apple_does_not_know() {
        let mut file = dng(
            &[600; 64 * 64],
            64,
            vec![
                (258, Value::Shorts(vec![16])),
                (262, Value::Shorts(vec![32803])),
                (277, Value::Shorts(vec![1])),
                (33421, Value::Shorts(vec![2, 2])),
                (33422, Value::Bytes(vec![0, 1, 1, 2])),
            ],
        );
        let has_mark = |file: &[u8]| {
            let converted = to_dng(file).unwrap();
            converted.windows(5).any(|v| v == b" DNG\0")
        };
        assert!(!has_mark(&file));
        let make = file.windows(9).position(|v| v == b"FUJIFILM\0").unwrap();
        file[make..make + 9].copy_from_slice(b"OLYMPUS\0\0");
        assert!(has_mark(&file));
    }

    #[test]
    fn bayer_and_damaged_files_do_not_become_linear() {
        let file = dng(
            &[600; 64 * 64],
            64,
            vec![
                (258, Value::Shorts(vec![16])),
                (262, Value::Shorts(vec![32803])),
                (277, Value::Shorts(vec![1])),
                (33421, Value::Shorts(vec![2, 2])),
                (33422, Value::Bytes(vec![0, 1, 1, 2])),
            ],
        );
        assert!(!crate::becomes_linear(&file));
        for length in [0, 4, 8, 100, file.len() - 30] {
            assert!(!crate::becomes_linear(&file[..length]));
        }
    }
}
