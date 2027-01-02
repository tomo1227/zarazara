//! Lossless JPEG (ITU T.81, process 14), as DNG files use it.

use std::error::Error;

/// For every 16 bits that may come next, the length of the code they start
/// with, or 0, and its value.
type Codes = Vec<(u8, u8)>;

/// Returns the values of all components, interleaved, in rows.
pub fn decode(bytes: &[u8]) -> Result<Vec<u16>, Box<dyn Error>> {
    let mut tables: [Option<Codes>; 4] = [None, None, None, None];
    let mut frame: Option<Frame> = None;
    let mut restart_interval = 0;
    if !bytes.starts_with(&[0xFF, 0xD8]) {
        return Err("not a JPEG image".into());
    }
    let mut at = 2;
    loop {
        let &[0xFF, marker] = bytes.get(at..at + 2).ok_or("damaged JPEG image")? else {
            return Err("damaged JPEG image".into());
        };
        if marker == 0xFF {
            at += 1;
            continue;
        }
        let size = bytes.get(at + 2..at + 4).ok_or("damaged JPEG image")?;
        let end = at + 2 + usize::from(u16::from_be_bytes([size[0], size[1]]));
        let content = bytes.get(at + 4..end).ok_or("damaged JPEG image")?;
        at = end;
        match marker {
            0xC4 => read_tables(content, &mut tables)?,
            0xC3 => frame = Some(Frame::new(content)?),
            0xDD => {
                let interval = content.get(..2).ok_or("damaged JPEG image")?;
                restart_interval = usize::from(u16::from_be_bytes([interval[0], interval[1]]));
            }
            0xDA => {
                let frame = frame.ok_or("damaged JPEG image")?;
                return frame.decode_scan(content, &tables, restart_interval, &bytes[at..]);
            }
            // Frames of other kinds.
            0xC0..=0xCF => return Err("the JPEG image is not lossless".into()),
            _ => {}
        }
    }
}

fn read_tables(mut content: &[u8], tables: &mut [Option<Codes>; 4]) -> Result<(), Box<dyn Error>> {
    while !content.is_empty() {
        let counts = content.get(1..17).ok_or("damaged JPEG table")?;
        let total: usize = counts.iter().map(|&v| usize::from(v)).sum();
        let values = content.get(17..17 + total).ok_or("damaged JPEG table")?;
        let mut codes = Vec::with_capacity(1 << 16);
        let mut values_left = values.iter();
        for (length, &count) in (1_u8..).zip(counts) {
            for &value in values_left.by_ref().take(usize::from(count)) {
                if value > 16 {
                    return Err("damaged JPEG table".into());
                }
                codes.resize(codes.len() + (1 << (16 - length)), (length, value));
            }
        }
        if codes.len() > 1 << 16 {
            return Err("damaged JPEG table".into());
        }
        codes.resize(1 << 16, (0, 0));
        *tables
            .get_mut(usize::from(content[0]))
            .ok_or("damaged JPEG table")? = Some(codes);
        content = &content[17 + total..];
    }
    Ok(())
}

struct Frame {
    precision: u32,
    width: usize,
    height: usize,
    components: Vec<u8>,
}

impl Frame {
    fn new(content: &[u8]) -> Result<Self, Box<dyn Error>> {
        let &[precision, h1, h0, w1, w0, count, ref rest @ ..] = content else {
            return Err("damaged JPEG image".into());
        };
        let components = rest.as_chunks::<3>().0;
        if !(2..=16).contains(&precision)
            || !(1..=4).contains(&count)
            || components.len() != usize::from(count)
            || components.iter().any(|component| component[1] != 0x11)
        {
            return Err("unsupported JPEG image".into());
        }
        Ok(Self {
            precision: precision.into(),
            width: u16::from_be_bytes([w1, w0]).into(),
            height: u16::from_be_bytes([h1, h0]).into(),
            components: components.iter().map(|component| component[0]).collect(),
        })
    }

    fn decode_scan(
        &self,
        header: &[u8],
        tables: &[Option<Codes>; 4],
        restart_interval: usize,
        data: &[u8],
    ) -> Result<Vec<u16>, Box<dyn Error>> {
        let count = self.components.len();
        let &[predictor, _, shift] = header.get(1 + count * 2..).ok_or("damaged JPEG image")?
        else {
            return Err("damaged JPEG image".into());
        };
        let shift = u32::from(shift & 15);
        let selectors = header[1..1 + count * 2].as_chunks::<2>().0;
        if usize::from(header[0]) != count
            || selectors
                .iter()
                .zip(&self.components)
                .any(|(a, b)| a[0] != *b)
            || !(1..=7).contains(&predictor)
            || shift >= self.precision
            || self.width == 0
            || self.height == 0
        {
            return Err("unsupported JPEG image".into());
        }
        let codes = selectors
            .iter()
            .map(|selector| tables.get(usize::from(selector[1] >> 4))?.as_ref())
            .collect::<Option<Vec<_>>>()
            .ok_or("damaged JPEG image")?;

        let stride = self.width * count;
        let start = 1_i32 << (self.precision - shift - 1);
        let mut bits = Bits::new(data);
        let mut values = vec![0_u16; stride * self.height];
        // Predictions start over after a restart, like at the top.
        let mut first_row = 0;
        for y in 0..self.height {
            for x in 0..self.width {
                let pixel = y * self.width + x;
                let is_restart =
                    restart_interval > 0 && pixel > 0 && pixel.is_multiple_of(restart_interval);
                if is_restart {
                    // Encoders only do this between rows.
                    if x > 0 {
                        return Err("unsupported JPEG image".into());
                    }
                    bits.restart()?;
                    first_row = y;
                }
                for (component, codes) in codes.iter().enumerate() {
                    let index = pixel * count + component;
                    let value = |index: usize| i32::from(values[index]);
                    let prediction = match (x, y == first_row) {
                        (0, true) => start,
                        (0, false) => value(index - stride),
                        (_, true) => value(index - count),
                        _ => {
                            let left = value(index - count);
                            let above = value(index - stride);
                            let corner = value(index - stride - count);
                            match predictor {
                                1 => left,
                                2 => above,
                                3 => corner,
                                4 => left + above - corner,
                                5 => left + ((above - corner) >> 1),
                                6 => above + ((left - corner) >> 1),
                                _ => (left + above) >> 1,
                            }
                        }
                    };
                    values[index] = (prediction + bits.difference(codes)?) as u16;
                }
            }
        }
        if shift > 0 {
            values.iter_mut().for_each(|value| *value <<= shift);
        }
        Ok(values)
    }
}

/// Reads the compressed data up to the next marker.
struct Bits<'a> {
    data: &'a [u8],
    at: usize,
    buffer: u64,
    /// The bits in the buffer, and how many of them are after the end.
    count: u32,
    missing: u32,
}

impl<'a> Bits<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            at: 0,
            buffer: 0,
            count: 0,
            missing: 0,
        }
    }

    fn fill(&mut self) {
        while self.count <= 56 {
            let byte = match (self.data.get(self.at), self.data.get(self.at + 1)) {
                // Followed by a zero, which is not part of the data.
                (Some(0xFF), Some(0)) => {
                    self.at += 2;
                    0xFF
                }
                (Some(0xFF), _) | (None, _) => {
                    self.missing += 8;
                    0
                }
                (Some(&byte), _) => {
                    self.at += 1;
                    byte
                }
            };
            self.buffer = self.buffer << 8 | u64::from(byte);
            self.count += 8;
        }
    }

    /// The difference from the prediction.
    fn difference(&mut self, codes: &Codes) -> Result<i32, Box<dyn Error>> {
        if self.count < 32 {
            self.fill();
        }
        let next = (self.buffer >> (self.count - 16)) as u16;
        let (length, size) = codes[usize::from(next)];
        if length == 0 {
            return Err("damaged JPEG data".into());
        }
        self.count -= u32::from(length);
        let size = u32::from(size);
        let difference = match size {
            0 => 0,
            16 => 32768,
            _ => {
                self.count -= size;
                let value = (self.buffer >> self.count) as i32 & ((1 << size) - 1);
                if value < 1 << (size - 1) {
                    value - (1 << size) + 1
                } else {
                    value
                }
            }
        };
        if self.count < self.missing {
            return Err("the JPEG data ends too early".into());
        }
        Ok(difference)
    }

    fn restart(&mut self) -> Result<(), Box<dyn Error>> {
        let marker = self.data[self.at.min(self.data.len())..]
            .windows(2)
            .position(|v| v[0] == 0xFF && (0xD0..=0xD7).contains(&v[1]))
            .ok_or("damaged JPEG data")?;
        *self = Self {
            at: self.at + marker + 2,
            ..Self::new(self.data)
        };
        Ok(())
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Encodes with codes of five bits for all sizes of differences.
    pub(crate) fn encode(
        values: &[u16],
        width: usize,
        count: usize,
        precision: u8,
        predictor: u8,
        restart_rows: usize,
    ) -> Vec<u8> {
        let (stride, height) = (width * count, values.len() / width / count);
        let mut file = vec![0xFF, 0xD8, 0xFF, 0xC4, 0, 36, 0];
        file.extend((1..=16).map(|length| if length == 5 { 17 } else { 0 }));
        file.extend(0..17);
        file.extend([0xFF, 0xC3, 0, 8 + count as u8 * 3, precision]);
        file.extend((height as u16).to_be_bytes());
        file.extend((width as u16).to_be_bytes());
        file.push(count as u8);
        file.extend((0..count as u8).flat_map(|id| [id, 0x11, 0]));
        if restart_rows > 0 {
            file.extend([0xFF, 0xDD, 0, 4]);
            file.extend(((restart_rows * width) as u16).to_be_bytes());
        }
        file.extend([0xFF, 0xDA, 0, 6 + count as u8 * 2, count as u8]);
        file.extend((0..count as u8).flat_map(|id| [id, 0]));
        file.extend([predictor, 0, 0]);

        let (mut buffer, mut bits) = (0_u64, 0);
        let mut write = |file: &mut Vec<u8>, value: u64, size: u32| {
            buffer = buffer << size | value;
            bits += size;
            while bits >= 8 {
                bits -= 8;
                let byte = (buffer >> bits) as u8;
                file.push(byte);
                if byte == 0xFF {
                    file.push(0);
                }
            }
            bits
        };
        let mut first_row = 0;
        for (index, &value) in values.iter().enumerate() {
            let (x, y) = (index / count % width, index / stride);
            if restart_rows > 0 && index > 0 && index % (stride * restart_rows) == 0 {
                let rest = write(&mut file, 0, 0);
                if rest > 0 {
                    write(&mut file, (1 << (8 - rest)) - 1, 8 - rest);
                }
                file.extend([0xFF, 0xD0]);
                first_row = y;
            }
            let at = |index: usize| i32::from(values[index]);
            let prediction = match (x, y == first_row) {
                (0, true) => 1 << (precision - 1),
                (0, false) => at(index - stride),
                (_, true) => at(index - count),
                _ => {
                    let left = at(index - count);
                    let (above, corner) = (at(index - stride), at(index - stride - count));
                    match predictor {
                        1 => left,
                        2 => above,
                        3 => corner,
                        4 => left + above - corner,
                        5 => left + ((above - corner) >> 1),
                        6 => above + ((left - corner) >> 1),
                        _ => (left + above) >> 1,
                    }
                }
            };
            let difference = i32::from((i32::from(value) - prediction) as u16 as i16);
            let size = if difference == -32768 {
                16
            } else {
                32 - difference.unsigned_abs().leading_zeros()
            };
            write(&mut file, size.into(), 5);
            if (1..16).contains(&size) {
                let code = if difference < 0 {
                    difference + (1 << size) - 1
                } else {
                    difference
                };
                write(&mut file, code as u64, size);
            }
        }
        write(&mut file, 0x7F, 7);
        file.extend([0xFF, 0xD9]);
        file
    }

    fn noise(count: usize, precision: u8) -> Vec<u16> {
        let mut seed = 7_u32;
        (0..count)
            .map(|_| {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (seed >> (32 - precision)) as u16
            })
            .collect()
    }

    #[test]
    fn decodes_every_predictor_and_restarts() {
        for precision in [12, 16] {
            let values = noise(40 * 30 * 3, precision);
            for predictor in 1..=7 {
                for restart_rows in [0, 7] {
                    let file = encode(&values, 40, 3, precision, predictor, restart_rows);
                    assert_eq!(
                        decode(&file).unwrap(),
                        values,
                        "{precision} bits, predictor {predictor}, restart {restart_rows}"
                    );
                }
            }
        }
    }

    #[test]
    fn damaged_images_are_errors() {
        let file = encode(&noise(40 * 30 * 3, 12), 40, 3, 12, 1, 0);
        for length in [0, 1, 2, 10, 60, 90, file.len() / 2] {
            assert!(decode(&file[..length]).is_err(), "{length}");
        }
        let mut file = file;
        for index in 2..90 {
            let original = file[index];
            file[index] ^= 0xFF;
            // Must not panic; the values may be wrong.
            let _ = decode(&file);
            file[index] = original;
        }
    }
}
