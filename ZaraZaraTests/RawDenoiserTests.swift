import ImageIO
import XCTest

@testable import ZaraZara

final class RawDenoiserTests: XCTestCase {
  // MARK: - Finding the sensor values

  func testReadsAndReplacesOnlyTheSensorValues() throws {
    for bigEndian in [false, true] {
      let values = (0..<24).map { UInt16($0 * 300) }
      let original = makeRAW(width: 6, height: 4, values: values, bigEndian: bigEndian)
      let mosaic = try RawMosaic(data: original)
      XCTAssertEqual(mosaic.width, 6)
      XCTAssertEqual(mosaic.height, 4)
      XCTAssertEqual(mosaic.white, 16383)
      XCTAssertEqual(mosaic.black, [512, 513, 514, 515])
      XCTAssertEqual(mosaic.values(in: original), values)

      var changed = original
      mosaic.replace(values.reversed(), in: &changed)
      XCTAssertEqual(mosaic.values(in: changed), values.reversed())
      XCTAssertEqual(changed.count, original.count)
      mosaic.replace(values, in: &changed)
      XCTAssertEqual(changed, original)
    }
  }

  func testStrengthsMixTheSensorValues() throws {
    let original = [UInt16](repeating: 1000, count: 24)
    let denoised = (0..<24).map { UInt16(900 + $0 * 10) }
    let mosaic = try RawMosaic(data: makeRAW(width: 6, height: 4, values: original))
    func mixed(_ luminance: Double, _ chroma: Double) -> [UInt16] {
      var values = denoised
      let settings = Tuning(
        algorithm: .yond, luminanceStrength: luminance, chromaStrength: chroma)
      Engine.mix(original, into: &values, of: mosaic, settings: settings)
      return values
    }
    XCTAssertEqual(mixed(0, 0), original)
    XCTAssertEqual(mixed(1, 1), denoised)
    // Without color changes, all values of a block change by the same amount.
    let gray = mixed(1, 0)
    XCTAssertEqual(Set([gray[0], gray[1], gray[6], gray[7]]).count, 1)
    XCTAssertNotEqual(gray[0], 1000)
  }

  func testReplacingClearsTheChecksum() throws {
    let values = [UInt16](repeating: 600, count: 24)
    let checksum = Data(repeating: 0xAB, count: 16)
    var data = makeRAW(
      width: 6, height: 4, values: values, checksum: [UInt32](repeating: 0xAB, count: 16))
    XCTAssertNotNil(data.range(of: checksum))
    let count = data.count
    try RawMosaic(data: data).replace(values, in: &data)
    XCTAssertNil(data.range(of: checksum))
    XCTAssertEqual(data.count, count)
  }

  func testPatternStartsAtTheActiveArea() throws {
    let values = [UInt16](repeating: 600, count: 24)
    func mosaic(_ pattern: [UInt8], area: [UInt32]? = nil) throws -> RawMosaic {
      try RawMosaic(
        data: makeRAW(width: 6, height: 4, values: values, pattern: pattern, activeArea: area))
    }
    for (pattern, x, y) in [
      ([0, 1, 1, 2], 0, 0), ([1, 0, 2, 1], 1, 0), ([1, 2, 0, 1], 0, 1), ([2, 1, 1, 0], 1, 1),
    ] as [([UInt8], Int, Int)] {
      let mosaic = try mosaic(pattern)
      XCTAssertEqual(mosaic.red.x, x)
      XCTAssertEqual(mosaic.red.y, y)
    }
    let shifted = try mosaic([0, 1, 1, 2], area: [0, 1, 4, 6])
    XCTAssertEqual(shifted.red.x, 1)
    XCTAssertEqual(shifted.red.y, 0)
    XCTAssertEqual(shifted.black, [513, 512, 515, 514])
  }

  func testUnsupportedFilesThrow() {
    let values = [UInt16](repeating: 600, count: 24)
    let unsupported = [
      Data(), Data([1, 2, 3]), Data([0x49, 0x49, 42, 0, 255, 255, 255, 255]),
      makeRAW(width: 6, height: 4, values: values, compression: 7),
      makeRAW(width: 6, height: 4, values: values, pattern: [0, 1, 2, 1]),
      // Packed 12-bit or truncated values.
      makeRAW(width: 6, height: 4, values: values.dropLast(6)),
      makeRAW(width: 6, height: 4, values: values).prefix(40),
    ]
    for data in unsupported {
      XCTAssertThrowsError(try RawMosaic(data: data)) { error in
        XCTAssertEqual(error as? EngineError, RawMosaic.unsupported)
      }
    }
  }

  func testDevelopedPhotosAreRejected() {
    let photo = PhotoBuffer(width: 2, height: 2, pixels: [UInt16](repeating: .max, count: 16))
    for algorithm in [DenoiseAlgorithm.yond, .nonlocal] {
      XCTAssertThrowsError(try Engine.denoise(photo, settings: Tuning(algorithm: algorithm))) {
        XCTAssertEqual($0 as? EngineError, RawMosaic.unsupported)
      }
    }
  }

  // MARK: - Denoising

  func testNoiseIsRemovedForEveryPattern() throws {
    try XCTSkipUnless(DenoisingNetwork.isSupported, "MPSGraph needs a real GPU")
    let (width, height) = (400, 300)
    // A bright square on a dark ramp, with a color of its own.
    func clean(_ index: Int, red: (x: Int, y: Int)) -> Double {
      let (x, y) = (index % width, index / width)
      let isRed = x % 2 == red.x && y % 2 == red.y
      let isBlue = x % 2 != red.x && y % 2 != red.y
      let isInside = (100..<200).contains(x) && (100..<200).contains(y)
      let level = isInside ? 3000.0 : 200 + Double(x) * 2
      return level * (isRed ? 0.5 : isBlue ? 0.7 : 1)
    }
    for pattern in [[0, 1, 1, 2], [1, 0, 2, 1], [1, 2, 0, 1], [2, 1, 1, 0]] as [[UInt8]] {
      let place = pattern.firstIndex(of: 0)!
      let red = (x: place % 2, y: place / 2)
      var random = Gaussian()
      let noisy = (0..<width * height).map { index in
        let level = clean(index, red: red)
        let noise = random.next() * (level * 40 + 10_000).squareRoot()
        return UInt16(clamping: Int(512 + level + noise))
      }
      let file = makeRAW(
        width: width, height: height, values: noisy, pattern: pattern, black: [512, 512, 512, 512])
      let mosaic = try RawMosaic(data: file)
      func error(_ values: [UInt16]) -> Double {
        let squares = values.indices.reduce(0.0) {
          $0 + pow(Double(values[$1]) - 512 - clean($1, red: red), 2)
        }
        return (squares / Double(values.count)).squareRoot()
      }
      for algorithm in [DenoiseAlgorithm.yond, .nonlocal] {
        var values = mosaic.values(in: file)
        try Engine.denoise(&values, of: mosaic, settings: Tuning(algorithm: algorithm))
        XCTAssertLessThan(
          error(values), error(noisy) * 0.2, "\(algorithm.rawValue) on \(pattern)")
      }
    }
  }

  /// The whole path of the app, with a photo taken at ISO 102400.
  func testHighISOPhotoIsDenoised() throws {
    try XCTSkipUnless(DenoisingNetwork.isSupported, "MPSGraph needs a real GPU")
    let url = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../testdata/ALP00690.ARW").standardizedFileURL
    try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "No sample photo")
    let photo = try PhotoLoader.load(fileAt: url).buffer
    for algorithm in [DenoiseAlgorithm.yond, .nonlocal] {
      let result = try Engine.denoise(photo, settings: Tuning(algorithm: algorithm), rawFile: url)
      let name = algorithm.rawValue
      XCTAssertEqual(result.width, photo.width, name)
      XCTAssertEqual(result.height, photo.height, name)
      // Grain in the night sky, and the brightness of the lit pavement.
      XCTAssertLessThan(
        grain(result, x: 4500, y: 1000), grain(photo, x: 4500, y: 1000) * 0.4, name)
      XCTAssertEqual(
        mean(result, x: 4000, y: 3300) / mean(photo, x: 4000, y: 3300), 1, accuracy: 0.03, name)
    }
  }

  // MARK: - Linear files

  func testLinearFilesAreDenoisedWithoutChangingTheBrightness() throws {
    let (width, height) = (300, 200)
    let levels: [Double] = [0, 150, 3000, 20_000]
    func clean(_ index: Int) -> Double {
      let pixel = index / 3
      return levels[pixel % width * levels.count / width] * [0.5, 1, 0.7][index % 3]
    }
    var random = Gaussian()
    let noisy = (0..<width * height * 3).map { index in
      let noise = random.next() * (clean(index) * 20 + 10_000).squareRoot()
      return UInt16(clamping: Int((4000 + clean(index) + noise).rounded()))
    }
    let file = makeRAW(
      width: width, height: height, values: noisy, black: [4000, 4000, 4000], isLinear: true)
    XCTAssertTrue(RawConverter.becomesLinear(file))
    XCTAssertThrowsError(try RawMosaic(data: file))
    let url = URL.temporaryDirectory.appending(component: "\(UUID().uuidString).dng")
    defer { try? FileManager.default.removeItem(at: url) }
    try file.write(to: url)
    func error(_ values: [UInt16]) -> Double {
      let squares = values.indices.reduce(0.0) {
        $0 + pow(Double(values[$1]) - 4000 - clean($1), 2)
      }
      return (squares / Double(values.count)).squareRoot()
    }
    for algorithm in [DenoiseAlgorithm.bm3d, .wavelet, .nonLocalMeans] {
      let name = algorithm.rawValue
      XCTAssertTrue(RawConverter.canExport(url, isLinear: true, algorithm: algorithm))
      XCTAssertFalse(RawConverter.canExport(url, isLinear: false, algorithm: algorithm))
      let data = try Engine.denoisedDNG(
        fileAt: url,
        settings: Tuning(algorithm: algorithm, luminanceStrength: 1, chromaStrength: 1))
      XCTAssertEqual(data.count, file.count, name)
      let values = try LinearRaw(data: data).values(in: data)
      XCTAssertLessThan(error(values), error(noisy) * 0.6, name)
      // In the darkest quarter, where cutting off the noise would show.
      var difference = 0.0
      var count = 0.0
      for index in values.indices where clean(index) == 0 {
        difference += Double(values[index]) - Double(noisy[index])
        count += 1
      }
      XCTAssertEqual(difference / count, 0, accuracy: 15, name)
    }
  }

  func testNoStrengthKeepsTheLinearValues() throws {
    let values = (0..<64 * 64 * 3).map { UInt16($0 * 5) }
    let file = makeRAW(
      width: 64, height: 64, values: values, black: [0, 0, 0], isLinear: true, bigEndian: true)
    let photo = try LinearRaw(data: file)
    var changed = photo.values(in: file)
    XCTAssertEqual(changed, values)
    try photo.denoise(&changed) { $0 }
    for (before, after) in zip(values, changed) {
      XCTAssertEqual(Int(before), Int(after), accuracy: 2)
    }
  }

  /// Only the export, without developing the photo. Uses the same file as the
  /// next test.
  func testLinearFixtureIsDenoised() throws {
    guard let path = ProcessInfo.processInfo.environment["ZARAZARA_LINEAR_RAW_FIXTURE"] else {
      throw XCTSkip("No sample photo")
    }
    let url = URL(filePath: path)
    let original = try Data(contentsOf: url, options: .mappedIfSafe)
    XCTAssertTrue(RawConverter.becomesLinear(original))
    let data = try Engine.denoisedDNG(fileAt: url, settings: Tuning(algorithm: .wavelet))
    if let output = ProcessInfo.processInfo.environment["ZARAZARA_LINEAR_DNG_OUTPUT"] {
      try data.write(to: URL(filePath: output))
    }
    let converted = try RawConverter.dng(from: original)
    let photo = try LinearRaw(data: data)
    // Some rows in the middle are enough.
    let start = photo.width * 3 * (photo.height / 2)
    let rows = start..<start + photo.width * 3 * 200
    let before = photo.values(in: converted)[rows]
    let after = photo.values(in: data)[rows]
    func mean(_ values: ArraySlice<UInt16>) -> Double {
      values.reduce(0) { $0 + Double($1) } / Double(values.count)
    }
    XCTAssertEqual(mean(after) / mean(before), 1, accuracy: 0.01)
    func grain(_ values: ArraySlice<UInt16>) -> Double {
      zip(values, values.dropFirst(3)).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) }
    }
    XCTAssertLessThan(grain(after), grain(before))
  }

  /// Set `TEST_RUNNER_ZARAZARA_LINEAR_RAW_FIXTURE` to an Apple ProRAW file
  /// or, on macOS, a noisy X-Trans file.
  @MainActor
  func testResultIsExportedAsLinearDNG() async throws {
    guard let path = ProcessInfo.processInfo.environment["ZARAZARA_LINEAR_RAW_FIXTURE"] else {
      throw XCTSkip("No sample photo")
    }
    let url = URL(filePath: path)
    let processor = PhotoProcessor()
    processor.load(fileAt: url)
    await processor.waitUntilSettled()
    let original = try XCTUnwrap(processor.original, "\(processor.phase)")
    // The networks for mosaics still reject the file.
    processor.process(with: Tuning(algorithm: .yond))
    await processor.waitUntilSettled()
    XCTAssertNil(processor.rawResult)

    processor.process(with: Tuning(algorithm: .wavelet))
    await processor.waitUntilSettled()
    let result = try XCTUnwrap(processor.result)
    let raw = try XCTUnwrap(processor.rawResult)
    let data = try await PhotoExport(buffer: result, format: .dng, bitDepth: 16, raw: raw)
      .encoded()
    // The version that gets an image, which is not always the newest.
    let decoder = processor.source?.rawDecoder
    let opened = try PhotoLoader.load(data: data, filename: "a.dng", rawDecoder: decoder)
    XCTAssertEqual(opened.buffer.width, original.width)
    XCTAssertEqual(opened.buffer.height, original.height)
    XCTAssertEqual(opened.exif?.iso, processor.source?.exif?.iso)
    let noisy = try PhotoLoader.load(
      data: RawConverter.dng(from: Data(contentsOf: url)), filename: "a.dng", rawDecoder: decoder
    ).buffer
    let (x, y) = (original.width / 2, original.height / 2)
    XCTAssertLessThan(grain(opened.buffer, x: x, y: y), grain(noisy, x: x, y: y))
    XCTAssertEqual(
      mean(opened.buffer, x: x, y: y) / mean(noisy, x: x, y: y), 1, accuracy: 0.03)
  }

  #if os(macOS)
    /// Saves through the path of the app, and opens the file again.
    @MainActor
    func testResultIsExportedAsDNG() async throws {
      try XCTSkipUnless(DenoisingNetwork.isSupported, "MPSGraph needs a real GPU")
      let url = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../testdata/ALP00690.ARW").standardizedFileURL
      try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "No sample photo")
      let processor = PhotoProcessor()
      processor.load(fileAt: url)
      await processor.waitUntilSettled()
      XCTAssertNil(processor.rawResult)
      processor.process(with: Tuning(algorithm: .yond))
      await processor.waitUntilSettled()
      let original = try XCTUnwrap(processor.original)
      let result = try XCTUnwrap(processor.result)
      let raw = try XCTUnwrap(processor.rawResult)

      let data = try await PhotoExport(buffer: result, format: .dng, bitDepth: 16, raw: raw)
        .encoded()
      XCTAssertLessThan(data.count, 55_000_000)
      let opened = try PhotoLoader.load(data: data, filename: "a.dng")
      XCTAssertEqual(opened.buffer.width, original.width, accuracy: 32)
      XCTAssertEqual(opened.buffer.height, original.height, accuracy: 32)
      XCTAssertLessThan(
        grain(opened.buffer, x: 4500, y: 1000), grain(original, x: 4500, y: 1000) * 0.6)
      XCTAssertEqual(
        mean(opened.buffer, x: 4000, y: 3300) / mean(result, x: 4000, y: 3300), 1, accuracy: 0.15)
      XCTAssertEqual(opened.exif?.iso, 102_400)
      let source = try XCTUnwrap(
        CGImageSourceCreateWithData(
          data as CFData, [kCGImageSourceTypeIdentifierHint: "com.adobe.raw-image"] as CFDictionary)
      )
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
      let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
      let before = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
      let beforeExif =
        (CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [String: Any])?[
          kCGImagePropertyExifDictionary as String] as? [String: Any]
      let date = kCGImagePropertyExifDateTimeOriginal as String
      XCTAssertNotNil(exif?[date])
      XCTAssertEqual(exif?[date] as? String, beforeExif?[date] as? String)
      let lens = kCGImagePropertyExifLensModel as String
      XCTAssertEqual(exif?[lens] as? String, beforeExif?[lens] as? String)
    }

    func testOnlyCompressedFilesAreConverted() throws {
      let url = URL.temporaryDirectory.appending(component: "\(UUID().uuidString).arw")
      defer { try? FileManager.default.removeItem(at: url) }
      let values = [UInt16](repeating: 600, count: 24)
      try makeRAW(width: 6, height: 4, values: values).write(to: url)
      XCTAssertFalse(RawConverter.isNeeded(for: url, algorithm: .yond))
      // What Sony cameras write for compressed ARW files.
      try makeRAW(width: 6, height: 4, values: values, compression: 32767).write(to: url)
      XCTAssertTrue(RawConverter.isNeeded(for: url, algorithm: .yond))
      XCTAssertTrue(RawConverter.isNeeded(for: url, algorithm: .nonlocal))
      XCTAssertFalse(RawConverter.isNeeded(for: url, algorithm: .bm3d))
      XCTAssertThrowsError(try RawConverter.dng(from: Data("not a RAW file".utf8)))
    }

    /// Set `TEST_RUNNER_ZARAZARA_COMPRESSED_RAW_FIXTURE` to a noisy file, such
    /// as CR3 or compressed ARW.
    @MainActor
    func testCompressedRAWIsDenoised() async throws {
      try XCTSkipUnless(DenoisingNetwork.isSupported, "MPSGraph needs a real GPU")
      guard let path = ProcessInfo.processInfo.environment["ZARAZARA_COMPRESSED_RAW_FIXTURE"] else {
        throw XCTSkip("No sample photo")
      }
      let processor = PhotoProcessor()
      processor.load(fileAt: URL(filePath: path))
      await processor.waitUntilSettled()
      let original = try XCTUnwrap(processor.original)
      XCTAssertIdentical(processor.comparedImage, processor.originalImage)

      processor.process(with: Tuning(algorithm: .yond))
      await processor.waitUntilSettled()
      XCTAssertEqual(processor.phase, .done)
      let result = try XCTUnwrap(processor.result)
      XCTAssertEqual(result.width, original.width)
      XCTAssertEqual(result.height, original.height)
      let (x, y) = (original.width / 2, original.height / 2)
      XCTAssertLessThan(grain(result, x: x, y: y), grain(original, x: x, y: y) * 0.75)
      XCTAssertNotIdentical(processor.comparedImage, processor.originalImage)

      // Another photo saves the result; coming back restores the comparison.
      let saved = try XCTUnwrap(processor.denoised)
      processor.load(fileAt: URL(filePath: path), savedResult: { saved })
      await processor.waitUntilSettled()
      XCTAssertNotIdentical(processor.comparedImage, processor.originalImage)
    }
  #endif

  private func greens(_ photo: PhotoBuffer, x: Int, y: Int) -> [[Double]] {
    (y..<y + 200).map { row in
      (x..<x + 200).map { Double(photo.pixels[(row * photo.width + $0) * 4 + 1]) }
    }
  }

  private func mean(_ photo: PhotoBuffer, x: Int, y: Int) -> Double {
    greens(photo, x: x, y: y).joined().reduce(0, +) / 40_000
  }

  /// Mean difference between neighbors.
  private func grain(_ photo: PhotoBuffer, x: Int, y: Int) -> Double {
    greens(photo, x: x, y: y).reduce(0) { sum, row in
      sum + zip(row, row.dropFirst()).reduce(0) { $0 + abs($1.0 - $1.1) }
    }
  }
}

private struct Gaussian {
  private var state: UInt64 = 7

  private mutating func uniform() -> Double {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return (Double(state >> 33) + 1) / Double(1 << 31)
  }

  mutating func next() -> Double {
    (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())
  }
}

/// A TIFF file with one uncompressed mosaic in two strips.
private func makeRAW(
  width: Int, height: Int, values: some Collection<UInt16>, pattern: [UInt8] = [0, 1, 1, 2],
  black: [UInt16] = [512, 513, 514, 515], activeArea: [UInt32]? = nil, compression: UInt32 = 1,
  checksum: [UInt32]? = nil, isLinear: Bool = false,
  bigEndian: Bool = false
) -> Data {
  func bytes(_ value: UInt32, _ size: Int) -> [UInt8] {
    let little = (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    return bigEndian ? little.reversed() : little
  }
  let pixels = values.flatMap { bytes(UInt32($0), 2) }
  let split = min(width * 2, pixels.count)
  // Tag, type, size of the type and values.
  var tags: [(tag: UInt32, type: UInt32, size: Int, values: [UInt32])] = [
    (256, 4, 4, [UInt32(width)]), (257, 4, 4, [UInt32(height)]),
    (258, 3, 2, isLinear ? [16, 16, 16] : [14]),
    (259, 3, 2, [compression]), (262, 3, 2, [isLinear ? 34892 : 32803]),
    (273, 4, 4, [8, UInt32(8 + split)]), (277, 3, 2, [isLinear ? 3 : 1]),
    (279, 4, 4, [UInt32(split), UInt32(pixels.count - split)]),
    (50713, 3, 2, isLinear ? [1, 1] : [2, 2]), (50714, 3, 2, black.map { UInt32($0) }),
    (50717, 4, 4, [isLinear ? 65535 : 16383]),
  ]
  if !isLinear {
    tags += [(33421, 3, 2, [2, 2]), (33422, 1, 1, pattern.map { UInt32($0) })]
  }
  if let activeArea { tags.append((50829, 4, 4, activeArea)) }
  if let checksum { tags.append((51111, 1, 1, checksum)) }
  let directory = 8 + pixels.count
  var extra = [UInt8]()
  var entries = bytes(UInt32(tags.count), 2)
  let extraStart = directory + 2 + tags.count * 12 + 4
  for tag in tags {
    var content = tag.values.flatMap { bytes($0, tag.size) }
    entries += bytes(tag.tag, 2) + bytes(tag.type, 2) + bytes(UInt32(tag.values.count), 4)
    if content.count > 4 {
      entries += bytes(UInt32(extraStart + extra.count), 4)
      extra += content
    } else {
      content += [UInt8](repeating: 0, count: 4 - content.count)
      entries += content
    }
  }
  let magic: [UInt8] = bigEndian ? [0x4D, 0x4D, 0, 42] : [0x49, 0x49, 42, 0]
  return Data(magic + bytes(UInt32(directory), 4) + pixels + entries + bytes(0, 4) + extra)
}
