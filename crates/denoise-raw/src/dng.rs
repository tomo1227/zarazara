//! Repackages a Bayer RAW file as an uncompressed DNG file, so that decoders
//! that read plain sensor values can use it.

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

/// Converts the contents of a RAW file from a sensor with a Bayer pattern.
pub fn to_dng(bytes: &[u8]) -> Result<Vec<u8>, Box<dyn Error>> {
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
    let channel = |y: usize, x: usize| (filters >> ((((y * 2) & 14) + (x & 1)) * 2)) as usize & 3;
    if filters <= 1000
        || (0..8).any(|y| (0..2).any(|x| channel(y, x) != channel(y % 2, x)))
        || data.rawdata.ioparams.fuji_width != 0
        || data.rawdata.raw_image.is_null()
    {
        return Err("only RAW files with a Bayer pattern can be converted".into());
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
    if !matches!(
        pattern,
        [0, 1, 1, 2] | [2, 1, 1, 0] | [1, 0, 2, 1] | [1, 2, 0, 1]
    ) {
        return Err("unsupported Bayer pattern".into());
    }

    let (left, top) = (sizes.left_margin as usize, sizes.top_margin as usize);
    let (raw_width, raw_height) = (sizes.raw_width as usize, sizes.raw_height as usize);
    let stride = sizes.raw_pitch as usize / 2;
    // LibRaw may leave out the last column and row, which cameras count.
    let even = |size: u16, margin: usize, limit: usize| {
        let size = size as usize;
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
    let [crop_left, crop_top, crop_width, crop_height] =
        is_arw.then(|| arw_crop(bytes)).flatten().unwrap_or(crop);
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
    let has_pattern = black_height != 0 && black_width != 0;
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
    if white > u32::from(u16::MAX) || black.iter().any(|&black| black >= white) {
        return Err("unsupported black or white level".into());
    }

    let balance = [color.cam_mul, color.pre_mul]
        .into_iter()
        .find(|v| v[..3].iter().all(|v| v.is_finite() && *v > 0.0))
        .ok_or("the RAW file has no white balance")?;
    let neutral = [0, 1, 2].map(|i| rational(balance[1] / balance[i]));
    let matrix: Vec<_> = color.cam_xyz[..3]
        .iter()
        .flatten()
        .map(|v| ((v * 10_000.0).round() as i32, 10_000))
        .collect();
    if matrix.iter().all(|v| v.0 == 0) {
        return Err("the colors of this camera are unknown".into());
    }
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

    // LibRaw owns this buffer until its handle is dropped.
    let values = unsafe { std::slice::from_raw_parts(data.rawdata.raw_image, stride * raw_height) };
    let size = width * height * 2;
    let mut file = Vec::with_capacity(size + 4096);
    file.extend([0x49, 0x49, 42, 0, 0, 0, 0, 0]);
    for row in values.chunks_exact(stride).skip(top).take(height) {
        file.extend(row[left..left + width].iter().flat_map(|v| v.to_le_bytes()));
    }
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
    let directory = append_directory(
        &mut file,
        &[
            (254, Value::Longs(vec![0])),
            (256, Value::Longs(vec![width as u32])),
            (257, Value::Longs(vec![height as u32])),
            (258, Value::Shorts(vec![16])),
            (259, Value::Shorts(vec![1])),
            (262, Value::Shorts(vec![32803])),
            (271, Value::Text(make)),
            (272, Value::Text(name.clone())),
            (273, Value::Longs(vec![8])),
            (274, Value::Shorts(vec![orientation])),
            (277, Value::Shorts(vec![1])),
            (278, Value::Longs(vec![height as u32])),
            (279, Value::Longs(vec![u32::try_from(size)?])),
            (284, Value::Shorts(vec![1])),
            (33421, Value::Shorts(vec![2, 2])),
            (33422, Value::Bytes(pattern.to_vec())),
            (34665, Value::Longs(vec![exif])),
            (50706, Value::Bytes(vec![1, 4, 0, 0])),
            (50707, Value::Bytes(vec![1, 1, 0, 0])),
            (50708, Value::Text(name)),
            (50710, Value::Bytes(vec![0, 1, 2])),
            (50711, Value::Shorts(vec![1])),
            (50713, Value::Shorts(vec![2, 2])),
            (50714, Value::Longs(black.to_vec())),
            (50717, Value::Longs(vec![white])),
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
            // The matrices of LibRaw are for D65.
            (50778, Value::Shorts(vec![21])),
        ],
    )?;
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
    fn rejects_other_files() {
        assert!(to_dng(b"not a RAW file").is_err());
        assert!(to_dng(&[]).is_err());
    }
}
