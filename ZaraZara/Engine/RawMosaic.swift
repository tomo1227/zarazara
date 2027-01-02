import Foundation

/// Locates the sensor values in an uncompressed Bayer RAW file, so that they
/// can be denoised in place. Everything else in the file stays the same, and
/// so does the way Apple's RAW decoder develops it.
///
/// Reads TIFF-based files such as ARW and DNG with 16 bits per value.
struct RawMosaic {
  let width: Int
  let height: Int
  /// Column and row, 0 or 1, of the red pixel in each 2x2 block.
  let red: (x: Int, y: Int)
  /// Black level of the 2x2 block in row-major order.
  let black: [Float]
  let white: Float
  /// The sensor values of a gray surface, relative to green. Only DNG files
  /// have them.
  private(set) var neutral = SIMD3<Float>(repeating: 1)
  private let strips: SensorStrips

  static var unsupported: EngineError {
    #if os(macOS)
      // Compressed files are converted first.
      .processing(
        String(localized: "This algorithm needs a Bayer RAW file, such as ARW, CR3 or DNG."))
    #else
      .processing(
        String(
          localized: "This algorithm needs an uncompressed Bayer RAW file, such as ARW or DNG."))
    #endif
  }

  init(data: Data) throws {
    let file = try TIFFFile(data: data)
    let mosaics = file.directories.compactMap { try? RawMosaic(directory: $0, file: file) }
    guard let largest = mosaics.max(by: { $0.width * $0.height < $1.width * $1.height }) else {
      throw Self.unsupported
    }
    self = largest
    if let values = file.directories.compactMap({ $0[Tag.asShotNeutral] }).first,
      values.count == 3, values.allSatisfy({ $0 > 0 })
    {
      neutral = SIMD3(Float(values[0] / values[1]), 1, Float(values[2] / values[1]))
    }
  }

  private init(directory: TIFFFile.Directory, file: TIFFFile) throws {
    func value(_ tag: UInt16) -> Int? { directory[tag]?.first.map { Int($0) } }
    let isUncompressedMosaic =
      value(Tag.photometric) == 32803 && value(Tag.compression) == 1
      && (value(Tag.samplesPerPixel) ?? 1) == 1 && directory[Tag.linearization] == nil
    guard isUncompressedMosaic, let width = value(Tag.width), let height = value(Tag.height),
      width > 0, height > 0
    else { throw Self.unsupported }

    // The color pattern and black levels start at the active area.
    let area = directory[Tag.activeArea] ?? [0, 0]
    guard directory[Tag.patternSize] == [2, 2], area.count >= 2,
      let red = Self.red(in: directory[Tag.pattern])
    else { throw Self.unsupported }
    let (top, left) = (Int(area[0]) % 2, Int(area[1]) % 2)
    let black = try Self.blackLevels(directory)
    self.width = width
    self.height = height
    self.red = ((red.x + left) % 2, (red.y + top) % 2)
    self.black = (0..<4).map { black[($0 / 2 + top) % 2 * 2 + ($0 + left) % 2] }
    let bits = min(max(value(Tag.bitsPerSample) ?? 16, 1), 16)
    white = Float(directory[Tag.whiteLevel]?.first ?? Double(1 << bits - 1))
    strips = try SensorStrips(directory: directory, file: file, size: width * height * 2)
  }

  /// Finds red in a pattern of red (0), green (1) and blue (2), and checks
  /// that blue is diagonal to it.
  private static func red(in pattern: [Double]?) -> (x: Int, y: Int)? {
    guard let pattern, pattern.count == 4, let red = pattern.firstIndex(of: 0),
      pattern[3 - red] == 2, pattern.count(where: { $0 == 1 }) == 2
    else { return nil }
    return (red % 2, red / 2)
  }

  private static func blackLevels(_ directory: TIFFFile.Directory) throws -> [Float] {
    if let sony = directory[Tag.sonyBlackLevel], sony.count == 4 { return sony.map { Float($0) } }
    let levels = (directory[Tag.blackLevel] ?? [0]).map { Float($0) }
    switch (directory[Tag.blackLevelSize] ?? [1, 1], levels.count) {
    case ([1, 1], 1): return [Float](repeating: levels[0], count: 4)
    case ([2, 2], 4): return levels
    default: throw unsupported
    }
  }

  func values(in data: Data) -> [UInt16] { strips.values(in: data) }

  /// Writes `values` to where ``values(in:)`` read them.
  func replace(_ values: [UInt16], in data: inout Data) { strips.replace(values, in: &data) }

  private enum Tag {
    static let width: UInt16 = 256
    static let height: UInt16 = 257
    static let bitsPerSample: UInt16 = 258
    static let compression: UInt16 = 259
    static let photometric: UInt16 = 262
    static let samplesPerPixel: UInt16 = 277
    static let sonyBlackLevel: UInt16 = 0x7310
    static let patternSize: UInt16 = 33421
    static let pattern: UInt16 = 33422
    static let linearization: UInt16 = 50712
    static let blackLevelSize: UInt16 = 50713
    static let blackLevel: UInt16 = 50714
    static let whiteLevel: UInt16 = 50717
    static let asShotNeutral: UInt16 = 50728
    static let activeArea: UInt16 = 50829
  }
}

/// Where a RAW file has its values, as 16-bit numbers.
struct SensorStrips {
  /// Where the rows are in the file, in order.
  private let ranges: [Range<Int>]
  private let size: Int
  private let isLittleEndian: Bool
  /// Checksums of the values, which DNG files may have.
  private let digests: [Range<Int>]

  /// `size` is the number of bytes that the values must have.
  init(directory: TIFFFile.Directory, file: TIFFFile, size: Int) throws {
    guard let offsets = directory[273], let counts = directory[279],
      offsets.count == counts.count
    else { throw RawMosaic.unsupported }
    ranges = zip(offsets, counts).map { Int($0)..<(Int($0) + Int($1)) }
    // A smaller size means packed bits; tiles have no strips at all.
    guard ranges.reduce(0, { $0 + $1.count }) == size,
      ranges.allSatisfy({ $0.upperBound <= file.data.count && $0.count % 2 == 0 })
    else { throw RawMosaic.unsupported }
    self.size = size
    isLittleEndian = file.isLittleEndian
    digests = file.digests
  }

  func values(in data: Data) -> [UInt16] {
    var values = [UInt16](repeating: 0, count: size / 2)
    values.withUnsafeMutableBytes { buffer in
      var position = 0
      for strip in ranges {
        data.copyBytes(
          to: UnsafeMutableRawBufferPointer(rebasing: buffer[position...]),
          from: data.startIndex + strip.lowerBound..<data.startIndex + strip.upperBound)
        position += strip.count
      }
    }
    if !isLittleEndian {
      for index in values.indices { values[index] = values[index].byteSwapped }
    }
    return values
  }

  /// Writes `values` to where ``values(in:)`` read them.
  func replace(_ values: [UInt16], in data: inout Data) {
    let ordered = isLittleEndian ? values : values.map(\.byteSwapped)
    ordered.withUnsafeBytes { buffer in
      var position = 0
      for strip in ranges {
        data.replaceSubrange(
          data.startIndex + strip.lowerBound..<data.startIndex + strip.upperBound,
          with: buffer[position..<position + strip.count])
        position += strip.count
      }
    }
    // Zeros mean that there is no checksum. The old one would make other apps
    // report a damaged file.
    for digest in digests {
      data.replaceSubrange(
        data.startIndex + digest.lowerBound..<data.startIndex + digest.upperBound,
        with: Data(count: digest.count))
    }
  }
}

/// The numeric tags of all directories in a TIFF file.
struct TIFFFile {
  typealias Directory = [UInt16: [Double]]

  let data: Data
  let isLittleEndian: Bool
  private(set) var directories: [Directory] = []
  private(set) var digests: [Range<Int>] = []

  init(data: Data) throws {
    self.data = data
    switch data.prefix(4) {
    case Data([0x49, 0x49, 42, 0]): isLittleEndian = true
    case Data([0x4D, 0x4D, 0, 42]): isLittleEndian = false
    default: throw RawMosaic.unsupported
    }
    // Bounded, since the links of a damaged file may form a loop.
    var pending = [try integer(at: 4, size: 4)]
    while let offset = pending.popLast(), directories.count < 32 {
      guard offset > 0, let (directory, next) = try? directory(at: offset) else { continue }
      directories.append(directory)
      digests += try self.digests(inDirectoryAt: offset)
      pending.append(next)
      pending += (directory[330] ?? []).map { Int($0) }
    }
  }

  private func integer(at offset: Int, size: Int) throws -> Int {
    guard offset >= 0, offset + size <= data.count else { throw RawMosaic.unsupported }
    let bytes = data[data.startIndex + offset..<data.startIndex + offset + size]
    let ordered = isLittleEndian ? Array(bytes.reversed()) : Array(bytes)
    return ordered.reduce(0) { $0 << 8 | Int($1) }
  }

  private func directory(at offset: Int) throws -> (Directory, next: Int) {
    let count = try integer(at: offset, size: 2)
    var directory = Directory()
    for index in 0..<count {
      let entry = offset + 2 + index * 12
      let tag = UInt16(try integer(at: entry, size: 2))
      if let values = try values(ofEntryAt: entry) { directory[tag] = values }
    }
    return (directory, try integer(at: offset + 2 + count * 12, size: 4))
  }

  /// Where RawImageDigest and NewRawImageDigest are, 16 bytes each.
  private func digests(inDirectoryAt offset: Int) throws -> [Range<Int>] {
    try (0..<integer(at: offset, size: 2)).compactMap { index in
      let entry = offset + 2 + index * 12
      guard try [50972, 51111].contains(integer(at: entry, size: 2)),
        try integer(at: entry + 4, size: 4) == 16
      else { return nil }
      let start = try integer(at: entry + 8, size: 4)
      guard start + 16 <= data.count else { return nil }
      return start..<start + 16
    }
  }

  /// `nil` for types that no tag of interest uses, and for long lists.
  private func values(ofEntryAt entry: Int) throws -> [Double]? {
    let type = try integer(at: entry + 2, size: 2)
    let count = try integer(at: entry + 4, size: 4)
    guard let size = [1: 1, 3: 2, 4: 4, 5: 8, 13: 4][type], count <= 65_536 else { return nil }
    let start = size * count <= 4 ? entry + 8 : try integer(at: entry + 8, size: 4)
    return try (0..<count).map { index in
      let position = start + index * size
      guard type == 5 else { return Double(try integer(at: position, size: size)) }
      let denominator = try integer(at: position + 4, size: 4)
      return Double(try integer(at: position, size: 4)) / Double(max(denominator, 1))
    }
  }
}
