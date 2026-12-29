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
  /// Where the rows are in the file, in order.
  private let strips: [Range<Int>]
  private let isLittleEndian: Bool

  static var unsupported: EngineError {
    .processing(
      String(
        localized: "This algorithm needs an uncompressed Bayer RAW file, such as ARW or DNG."))
  }

  init(data: Data) throws {
    let file = try TIFFFile(data: data)
    let mosaics = file.directories.compactMap { try? RawMosaic(directory: $0, file: file) }
    guard let largest = mosaics.max(by: { $0.width * $0.height < $1.width * $1.height }) else {
      throw Self.unsupported
    }
    self = largest
  }

  private init(directory: TIFFFile.Directory, file: TIFFFile) throws {
    func value(_ tag: UInt16) -> Int? { directory[tag]?.first.map { Int($0) } }
    let isUncompressedMosaic =
      value(Tag.photometric) == 32803 && value(Tag.compression) == 1
      && (value(Tag.samplesPerPixel) ?? 1) == 1 && directory[Tag.linearization] == nil
    guard isUncompressedMosaic, let width = value(Tag.width), let height = value(Tag.height),
      width > 0, height > 0, let offsets = directory[Tag.stripOffsets],
      let counts = directory[Tag.stripByteCounts], offsets.count == counts.count
    else { throw Self.unsupported }
    let strips = zip(offsets, counts).map { Int($0)..<(Int($0) + Int($1)) }
    // A smaller size means packed bits; tiles have no strips at all.
    guard strips.reduce(0, { $0 + $1.count }) == width * height * 2,
      strips.allSatisfy({ $0.upperBound <= file.data.count && $0.count % 2 == 0 })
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
    self.strips = strips
    isLittleEndian = file.isLittleEndian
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

  func values(in data: Data) -> [UInt16] {
    var values = [UInt16](repeating: 0, count: width * height)
    values.withUnsafeMutableBytes { buffer in
      var position = 0
      for strip in strips {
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
      for strip in strips {
        data.replaceSubrange(
          data.startIndex + strip.lowerBound..<data.startIndex + strip.upperBound,
          with: buffer[position..<position + strip.count])
        position += strip.count
      }
    }
  }

  private enum Tag {
    static let width: UInt16 = 256
    static let height: UInt16 = 257
    static let bitsPerSample: UInt16 = 258
    static let compression: UInt16 = 259
    static let photometric: UInt16 = 262
    static let stripOffsets: UInt16 = 273
    static let samplesPerPixel: UInt16 = 277
    static let stripByteCounts: UInt16 = 279
    static let sonyBlackLevel: UInt16 = 0x7310
    static let patternSize: UInt16 = 33421
    static let pattern: UInt16 = 33422
    static let linearization: UInt16 = 50712
    static let blackLevelSize: UInt16 = 50713
    static let blackLevel: UInt16 = 50714
    static let whiteLevel: UInt16 = 50717
    static let activeArea: UInt16 = 50829
  }
}

/// The numeric tags of all directories in a TIFF file.
private struct TIFFFile {
  typealias Directory = [UInt16: [Double]]

  let data: Data
  let isLittleEndian: Bool
  private(set) var directories: [Directory] = []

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
