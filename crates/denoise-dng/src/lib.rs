//! Linear DNG files, which have three linear colors in every pixel, such as
//! Apple ProRAW. Works without LibRaw, which is not built for iOS.

mod jpeg;
mod jxl;

use rayon::prelude::*;
use std::error::Error;

/// Whether [`uncompressed`] supports a file. Reads only the tags.
pub fn is_linear(bytes: &[u8]) -> bool {
    Tiff::new(bytes).is_some_and(|file| file.linear_photo().is_some())
}

/// Copies a linear DNG file, such as Apple ProRAW, with uncompressed values.
/// Everything else stays, as its look depends on tags like the tone map.
pub fn uncompressed(bytes: &[u8]) -> Result<Vec<u8>, Box<dyn Error>> {
    let source = Tiff::new(bytes).ok_or("not a DNG file")?;
    let photo = source
        .linear_photo()
        .ok_or("unsupported kind of linear DNG file")?;
    let (width, height) = (photo.width, photo.height);
    let values = source.values(&photo)?;

    let mut file = Vec::with_capacity(bytes.len() + width * height * 6 + 4096);
    file.extend(bytes);
    file.resize(file.len().next_multiple_of(2), 0);
    let start = file.len();
    file.extend(values.iter().flat_map(|&v| source.short_bytes(v)));
    let size = file.len() - start;
    let depths = file.len();
    file.extend([16; 3].iter().flat_map(|&v| source.short_bytes(v)));

    // Tag, type, count, and value or offset.
    const LONG: u16 = 4;
    let mut entries: Vec<(u16, [u8; 12])> = Vec::new();
    let mut add = |tag: u16, kind: u16, count: u32, value: u32| -> Result<(), Box<dyn Error>> {
        let mut entry = [0; 12];
        entry[..2].copy_from_slice(&source.short_bytes(tag));
        entry[2..4].copy_from_slice(&source.short_bytes(kind));
        entry[4..8].copy_from_slice(&source.long_bytes(count));
        entry[8..].copy_from_slice(&source.long_bytes(value));
        entries.push((tag, entry));
        Ok(())
    };
    add(BITS_PER_SAMPLE, 3, 3, u32::try_from(depths)?)?;
    add(COMPRESSION, LONG, 1, 1)?;
    add(STRIP_OFFSETS, LONG, 1, u32::try_from(start)?)?;
    add(ROWS_PER_STRIP, LONG, 1, height as u32)?;
    add(STRIP_BYTE_COUNTS, LONG, 1, u32::try_from(size)?)?;
    add(PLANAR_CONFIGURATION, LONG, 1, 1)?;
    if source.value(photo.directory, WHITE_LEVEL).is_none() {
        // The default depends on the bits, which have changed.
        add(WHITE_LEVEL, LONG, 1, (1 << photo.bits) - 1)?;
    }
    let replaced: Vec<u16> = entries.iter().map(|entry| entry.0).collect();
    for at in source.entries(photo.directory) {
        let tag = source.short(at).ok_or("damaged DNG file")?;
        if !replaced.contains(&tag) && !STORAGE_TAGS.contains(&tag) {
            entries.push((tag, bytes[at..at + 12].try_into()?));
        }
    }
    entries.sort_by_key(|entry| entry.0);
    let directory = u32::try_from(file.len())?;
    file.extend(source.short_bytes(u16::try_from(entries.len())?));
    file.extend(entries.iter().flat_map(|entry| entry.1));
    let next = source.next(photo.directory).ok_or("damaged DNG file")?;
    file.extend(source.long_bytes(next as u32));
    file[photo.link..photo.link + 4].copy_from_slice(&source.long_bytes(directory));
    Ok(file)
}

const WIDTH: u16 = 256;
const HEIGHT: u16 = 257;
const BITS_PER_SAMPLE: u16 = 258;
const COMPRESSION: u16 = 259;
const PHOTOMETRIC: u16 = 262;
const STRIP_OFFSETS: u16 = 273;
const SAMPLES_PER_PIXEL: u16 = 277;
const ROWS_PER_STRIP: u16 = 278;
const STRIP_BYTE_COUNTS: u16 = 279;
const PLANAR_CONFIGURATION: u16 = 284;
const PREDICTOR: u16 = 317;
const TILE_WIDTH: u16 = 322;
const TILE_HEIGHT: u16 = 323;
const TILE_OFFSETS: u16 = 324;
const TILE_BYTE_COUNTS: u16 = 325;
const SUB_DIRECTORIES: u16 = 330;
const SAMPLE_FORMAT: u16 = 339;
const LINEARIZATION_TABLE: u16 = 50712;
const ROW_INTERLEAVE: u16 = 50975;
const COLUMN_INTERLEAVE: u16 = 52547;
const WHITE_LEVEL: u16 = 50717;
/// How the original values were stored: predictor, tiles, JPEG tables,
/// linearization table, interleaving, checksums and JPEG XL settings.
const STORAGE_TAGS: [u16; 14] = [
    PREDICTOR,
    TILE_WIDTH,
    TILE_HEIGHT,
    TILE_OFFSETS,
    TILE_BYTE_COUNTS,
    347,
    LINEARIZATION_TABLE,
    ROW_INTERLEAVE,
    50972,
    51111,
    COLUMN_INTERLEAVE,
    // Distance, effort and decoding speed of JPEG XL.
    52553,
    52554,
    52555,
];

struct LinearPhoto {
    directory: usize,
    /// Where the file has the offset of the directory.
    link: usize,
    width: usize,
    height: usize,
    bits: u32,
    compression: Compression,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Compression {
    None,
    LosslessJpeg,
    JpegXl,
}

struct Tiff<'a> {
    bytes: &'a [u8],
    is_big_endian: bool,
}

impl<'a> Tiff<'a> {
    fn new(bytes: &'a [u8]) -> Option<Self> {
        let is_big_endian = match bytes.get(..4)? {
            b"II*\0" => false,
            b"MM\0*" => true,
            _ => return None,
        };
        Some(Self {
            bytes,
            is_big_endian,
        })
    }

    fn short_bytes(&self, value: u16) -> [u8; 2] {
        if self.is_big_endian {
            value.to_be_bytes()
        } else {
            value.to_le_bytes()
        }
    }

    fn long_bytes(&self, value: u32) -> [u8; 4] {
        if self.is_big_endian {
            value.to_be_bytes()
        } else {
            value.to_le_bytes()
        }
    }

    fn short(&self, at: usize) -> Option<u16> {
        let bytes = self.bytes.get(at..at.checked_add(2)?)?.try_into().ok()?;
        Some(if self.is_big_endian {
            u16::from_be_bytes(bytes)
        } else {
            u16::from_le_bytes(bytes)
        })
    }

    fn long(&self, at: usize) -> Option<usize> {
        let bytes = self.bytes.get(at..at.checked_add(4)?)?.try_into().ok()?;
        Some(if self.is_big_endian {
            u32::from_be_bytes(bytes)
        } else {
            u32::from_le_bytes(bytes)
        } as usize)
    }

    /// Where the entries of a directory are, as far as the file has them.
    fn entries(&self, directory: usize) -> impl Iterator<Item = usize> + '_ {
        (0..self.short(directory).unwrap_or(0) as usize)
            .map(move |index| directory + 2 + index * 12)
            .filter(|at| at + 12 <= self.bytes.len())
    }

    fn entry(&self, directory: usize, tag: u16) -> Option<usize> {
        self.entries(directory)
            .find(|&at| self.short(at) == Some(tag))
    }

    /// Where the values of a tag with the type SHORT (3), LONG (4) or IFD
    /// (13) are, and the size of each.
    fn places(&self, directory: usize, tag: u16) -> Option<(usize, usize, usize)> {
        let entry = self.entry(directory, tag)?;
        let size = match self.short(entry + 2)? {
            3 => 2,
            4 | 13 => 4,
            _ => return None,
        };
        let count = self.long(entry + 4)?;
        let start = if count.checked_mul(size)? <= 4 {
            entry + 8
        } else {
            self.long(entry + 8)?
        };
        Some((start, size, count))
    }

    /// All values of a tag.
    fn list(&self, directory: usize, tag: u16) -> Option<Vec<usize>> {
        let (start, size, count) = self.places(directory, tag)?;
        // Also keeps damaged files from asking for too much memory.
        self.bytes
            .get(start..start.checked_add(size.checked_mul(count)?)?)?;
        (0..count)
            .map(|i| {
                if size == 2 {
                    self.short(start + i * 2).map(usize::from)
                } else {
                    self.long(start + i * 4)
                }
            })
            .collect()
    }

    /// The first value of a tag.
    fn value(&self, directory: usize, tag: u16) -> Option<usize> {
        match self.places(directory, tag)? {
            (start, 2, 1..) => self.short(start).map(usize::from),
            (start, _, 1..) => self.long(start),
            _ => None,
        }
    }

    /// The offset of the directory after this one, or 0.
    fn next(&self, directory: usize) -> Option<usize> {
        self.long(directory + 2 + self.short(directory)? as usize * 12)
    }

    /// The largest linear photo of a supported kind.
    fn linear_photo(&self) -> Option<LinearPhoto> {
        let mut links = vec![4];
        let mut photos = Vec::new();
        // Bounded, since the links of a damaged file may form a loop.
        for _ in 0..64 {
            let Some(link) = links.pop() else { break };
            let Some(directory) = self.long(link).filter(|&v| v > 0) else {
                continue;
            };
            let Some(count) = self.short(directory) else {
                continue;
            };
            links.push(directory + 2 + count as usize * 12);
            if let Some((start, 4, count)) = self.places(directory, SUB_DIRECTORIES) {
                links.extend((0..count.min(32)).map(|i| start + i * 4));
            }
            photos.extend(self.linear_photo_in(directory, link));
        }
        photos
            .into_iter()
            .max_by_key(|photo| photo.width * photo.height)
    }

    fn linear_photo_in(&self, directory: usize, link: usize) -> Option<LinearPhoto> {
        let value = |tag| self.value(directory, tag);
        let bits = value(BITS_PER_SAMPLE)?;
        let compression = match value(COMPRESSION)? {
            1 => Compression::None,
            7 => Compression::LosslessJpeg,
            52546 => Compression::JpegXl,
            _ => return None,
        };
        // No floating point, and no tiles that mix distant pixels.
        let is_supported = value(PHOTOMETRIC) == Some(34892)
            && value(SAMPLES_PER_PIXEL) == Some(3)
            && matches!(value(SAMPLE_FORMAT), None | Some(1))
            && matches!(value(PLANAR_CONFIGURATION), None | Some(1))
            && matches!(value(PREDICTOR), None | Some(1))
            && matches!(value(ROW_INTERLEAVE), None | Some(1))
            && matches!(value(COLUMN_INTERLEAVE), None | Some(1))
            && (8..=16).contains(&bits);
        is_supported.then_some(LinearPhoto {
            directory,
            link,
            width: value(WIDTH).filter(|v| (1..=65_535).contains(v))?,
            height: value(HEIGHT).filter(|v| (1..=65_535).contains(v))?,
            bits: bits as u32,
            compression,
        })
    }

    /// Decodes a photo to three values for every pixel, in rows.
    fn values(&self, photo: &LinearPhoto) -> Result<Vec<u16>, Box<dyn Error>> {
        let (width, height) = (photo.width, photo.height);
        let list = |tag| self.list(photo.directory, tag);
        let value = |tag| self.value(photo.directory, tag);
        // Strips are tiles as wide as the photo, except that the last one is
        // not filled up.
        let is_tiled = value(TILE_WIDTH).is_some();
        let (tile_width, tile_height, offsets, sizes) = if is_tiled {
            (
                value(TILE_WIDTH),
                value(TILE_HEIGHT),
                list(TILE_OFFSETS),
                list(TILE_BYTE_COUNTS),
            )
        } else {
            let rows = value(ROWS_PER_STRIP).unwrap_or(height).min(height);
            (
                Some(width),
                Some(rows),
                list(STRIP_OFFSETS),
                list(STRIP_BYTE_COUNTS),
            )
        };
        let damaged = "damaged DNG file";
        let tile_width = tile_width.filter(|&v| v > 0).ok_or(damaged)?;
        let tile_height = tile_height.filter(|&v| v > 0).ok_or(damaged)?;
        let (offsets, sizes) = offsets.zip(sizes).ok_or(damaged)?;
        let columns = width.div_ceil(tile_width);
        if offsets.len() != sizes.len() || offsets.len() != columns * height.div_ceil(tile_height) {
            return Err(damaged.into());
        }
        let table: Option<Vec<u16>> =
            list(LINEARIZATION_TABLE).map(|v| v.iter().map(|&v| v as u16).collect());
        if table.as_ref().is_some_and(Vec::is_empty) {
            return Err(damaged.into());
        }

        let stride = width * 3;
        let mut values = vec![0_u16; stride * height];
        values
            .par_chunks_mut(stride * tile_height)
            .enumerate()
            .try_for_each(|(row, band)| {
                let tiles = (0..columns).into_par_iter().map(|column| {
                    let index = row * columns + column;
                    let end = offsets[index].checked_add(sizes[index]).ok_or(damaged)?;
                    let bytes = self.bytes.get(offsets[index]..end).ok_or(damaged)?;
                    let rows = if is_tiled {
                        tile_height
                    } else {
                        band.len() / stride
                    };
                    self.tile(bytes, tile_width * 3, rows, photo)
                        .map_err(|error| error.to_string())
                });
                for (column, tile) in tiles
                    .collect::<Result<Vec<_>, String>>()?
                    .iter()
                    .enumerate()
                {
                    let left = column * tile_width * 3;
                    let length = (tile_width * 3).min(stride - left);
                    for (output, input) in band
                        .chunks_exact_mut(stride)
                        .zip(tile.chunks_exact(tile_width * 3))
                    {
                        let output = &mut output[left..left + length];
                        match &table {
                            Some(table) => {
                                for (output, &input) in output.iter_mut().zip(input) {
                                    *output = table[usize::from(input).min(table.len() - 1)];
                                }
                            }
                            None => output.copy_from_slice(&input[..length]),
                        }
                    }
                }
                Ok::<(), String>(())
            })?;
        Ok(values)
    }

    fn tile(
        &self,
        bytes: &[u8],
        stride: usize,
        rows: usize,
        photo: &LinearPhoto,
    ) -> Result<Vec<u16>, Box<dyn Error>> {
        let values = if photo.compression == Compression::JpegXl {
            jxl::decode(bytes, photo.bits)?
        } else if photo.compression == Compression::LosslessJpeg {
            jpeg::decode(bytes)?
        } else if photo.bits == 16 {
            let pairs = bytes.as_chunks::<2>().0.iter();
            if self.is_big_endian {
                pairs.map(|v| u16::from_be_bytes(*v)).collect()
            } else {
                pairs.map(|v| u16::from_le_bytes(*v)).collect()
            }
        } else {
            // Packed from the highest bit on, and every row starts a byte.
            let bits = photo.bits as usize;
            let mut values = Vec::with_capacity(stride * rows);
            for row in bytes.chunks_exact((stride * bits).div_ceil(8)) {
                let byte = |at: usize| u32::from(row.get(at).copied().unwrap_or(0));
                values.extend((0..stride).map(|i| {
                    let (at, skipped) = (i * bits / 8, i * bits % 8);
                    let next = byte(at) << 16 | byte(at + 1) << 8 | byte(at + 2);
                    (next >> (24 - skipped - bits) & ((1 << bits) - 1)) as u16
                }));
            }
            values
        };
        // Some encoders give the JPEG image another shape.
        if values.len() < stride * rows {
            return Err("damaged DNG file".into());
        }
        Ok(values)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A DNG file with a small preview, and a photo in compressed tiles that
    /// stand out to the right and the bottom, like Apple ProRAW.
    fn tiled(values: &[u16], width: usize, height: usize, side: usize, is_big: bool) -> Vec<u8> {
        let header: &[u8] = if is_big {
            b"MM\0*\0\0\0\0"
        } else {
            b"II*\0\0\0\0\0"
        };
        let order = Tiff::new(header).unwrap();
        let mut file = header.to_vec();
        let (mut offsets, mut sizes) = (Vec::new(), Vec::new());
        for top in (0..height).step_by(side) {
            for left in (0..width).step_by(side) {
                let tile: Vec<u16> = (0..side * side * 3)
                    .map(|i| {
                        let (y, x) = (top + i / 3 / side, left + i / 3 % side);
                        if y < height && x < width {
                            values[(y * width + x) * 3 + i % 3]
                        } else {
                            0
                        }
                    })
                    .collect();
                let tile = jpeg::tests::encode(&tile, side, 3, 12, 1, 0);
                offsets.push(file.len() as u32);
                sizes.push(tile.len() as u32);
                file.extend(tile);
            }
        }
        let append = |file: &mut Vec<u8>, tags: &[(u16, u16, Vec<u32>)]| {
            let mut entries = Vec::new();
            for (tag, kind, values) in tags {
                let mut bytes: Vec<u8> = Vec::new();
                for &value in values {
                    if *kind == 3 {
                        bytes.extend(order.short_bytes(value as u16));
                    } else {
                        bytes.extend(order.long_bytes(value));
                    }
                }
                entries.extend(order.short_bytes(*tag));
                entries.extend(order.short_bytes(*kind));
                entries.extend(order.long_bytes(values.len() as u32));
                if bytes.len() <= 4 {
                    bytes.resize(4, 0);
                    entries.extend(bytes);
                } else {
                    entries.extend(order.long_bytes(file.len() as u32));
                    file.extend(bytes);
                }
            }
            let directory = file.len() as u32;
            file.extend(order.short_bytes(tags.len() as u16));
            file.extend(entries);
            file.extend([0; 4]);
            directory
        };
        let photo = append(
            &mut file,
            &[
                (WIDTH, 4, vec![width as u32]),
                (HEIGHT, 4, vec![height as u32]),
                (BITS_PER_SAMPLE, 3, vec![12; 3]),
                (COMPRESSION, 3, vec![7]),
                (PHOTOMETRIC, 3, vec![34892]),
                (SAMPLES_PER_PIXEL, 3, vec![3]),
                (TILE_WIDTH, 4, vec![side as u32]),
                (TILE_HEIGHT, 4, vec![side as u32]),
                (TILE_OFFSETS, 4, offsets),
                (TILE_BYTE_COUNTS, 4, sizes),
                (LINEARIZATION_TABLE, 3, (0..4096).map(|v| v * 16).collect()),
            ],
        );
        let first = append(
            &mut file,
            &[
                (WIDTH, 4, vec![8]),
                (HEIGHT, 4, vec![8]),
                (PHOTOMETRIC, 3, vec![6]),
                (SUB_DIRECTORIES, 4, vec![photo]),
            ],
        );
        file[4..8].copy_from_slice(&order.long_bytes(first));
        file
    }

    #[test]
    fn decodes_compressed_tiles() {
        let (width, height) = (50, 35);
        let values: Vec<u16> = (0..width * height * 3)
            .map(|i| (i * 7 % 4096) as u16)
            .collect();
        for is_big in [false, true] {
            let file = tiled(&values, width, height, 16, is_big);
            assert!(is_linear(&file));
            let converted = uncompressed(&file).unwrap();
            let source = Tiff::new(&converted).unwrap();
            let photo = source.linear_photo().unwrap();
            assert_eq!(photo.compression, Compression::None);
            assert_eq!((photo.width, photo.height, photo.bits), (width, height, 16));
            let expected: Vec<u16> = values.iter().map(|v| v * 16).collect();
            assert_eq!(source.values(&photo).unwrap(), expected);
            assert_eq!(source.value(photo.directory, WHITE_LEVEL), Some(4095));
        }
    }

    #[test]
    fn damaged_files_are_errors() {
        let file = tiled(&[100; 20 * 20 * 3], 20, 20, 16, false);
        for length in [0, 4, 8, 100, file.len() - 30] {
            assert!(!is_linear(&file[..length]));
            assert!(uncompressed(&file[..length]).is_err());
        }
        // No byte may cause a panic.
        let mut file = file;
        for index in 8..file.len() {
            let original = file[index];
            file[index] ^= 0xFF;
            let _ = uncompressed(&file);
            file[index] = original;
        }
    }
}
