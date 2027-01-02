import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import ZaraZara

final class PhotoLoaderTests: XCTestCase {
  // MARK: - RAW detection

  func testIsRawDetectsCameraRawExtensions() {
    for filename in ["a.arw", "a.cr2", "a.cr3", "a.dng", "a.nef", "a.orf", "a.raf", "a.rw2"] {
      XCTAssertTrue(
        PhotoLoader.isRaw(filenameExtension: (filename as NSString).pathExtension),
        "\(filename) should be detected as RAW")
    }
  }

  func testIsRawRejectsNonRawExtensions() {
    for filename in ["a.heic", "a.jpg", "a.jpeg", "a.png", "a.tif", "a.tiff", "noext"] {
      XCTAssertFalse(
        PhotoLoader.isRaw(filenameExtension: (filename as NSString).pathExtension),
        "\(filename) should not be detected as RAW")
    }
  }

  // MARK: - Loading JPEGs

  func testLoadJpegProducesUprightBuffer() throws {
    let source = try makePhoto()
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)

    XCTAssertEqual(loaded.buffer.width, 4)
    XCTAssertEqual(loaded.buffer.height, 2)
    XCTAssertEqual(loaded.buffer.pixels.count, 4 * 2 * 4)
    XCTAssertFalse(loaded.isRAW)
    XCTAssertNotNil(loaded.exif)
    XCTAssertEqual(loaded.exif?.fNumber ?? 0, 4.0, accuracy: 0.001)
    XCTAssertNotNil(loaded.metadataPlist)
    XCTAssertEqual(loaded.exifOrientation, 1)
  }

  func testLoadRotatedJpegSwapsDisplaySizeAndUprightsPixels() throws {
    // Orientation 6 (90° CW): a 64x32 landscape becomes a 32x64 portrait.
    // Upright cell centers (16 px cells, buffer width 32) sit at
    // (cy * 16 + 8) * 32 + cx * 16 + 8. Column 0 top→bottom: red, green,
    // blue, cyan; column 1: magenta, yellow, gray, white.
    //
    // Colors are asserted as dominant-channel ranges instead of exact
    // values: `CIContext.createCGImage` at 16 bpc shifts cell colors by
    // platform- and position-dependent fractions (pure red renders as 49151
    // on macOS, 57342 on the iOS simulator).
    let source = try makePhoto(orientation: 6, cellSize: 16)
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)

    XCTAssertEqual(loaded.exifOrientation, 6)
    XCTAssertEqual(loaded.buffer.width, 32)
    XCTAssertEqual(loaded.buffer.height, 64)
    let pixels = loaded.buffer.pixels
    assertCell(pixels, at: 264, red: Self.bright, green: Self.dark, blue: Self.dark)
    assertCell(pixels, at: 280, red: Self.bright, green: Self.dark, blue: 20_000...65_535)
    assertCell(pixels, at: 776, red: Self.dark, green: Self.bright, blue: 0...44_000)
    assertCell(pixels, at: 792, red: Self.bright, green: Self.bright, blue: Self.dark)
    assertCell(pixels, at: 1288, red: Self.dark, green: 0...16_383, blue: Self.bright)
    assertCell(pixels, at: 1304, red: Self.mid, green: Self.mid, blue: Self.mid)
    assertCell(pixels, at: 1800, red: 0...20_000, green: Self.bright, blue: Self.bright)
    assertCell(pixels, at: 1816, red: Self.bright, green: Self.bright, blue: Self.bright)
  }

  func testLoadRotatedJpegOrientation8SwapsSizeAndUprightsPixels() throws {
    // Orientation 8 (90° CCW): a 64x32 landscape becomes a 32x64 portrait.
    // Column 0 top→bottom: white, gray, yellow, magenta; column 1: cyan,
    // blue, green, red. See the orientation 6 test for why colors are
    // asserted as ranges.
    let source = try makePhoto(orientation: 8, cellSize: 16)
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)

    XCTAssertEqual(loaded.exifOrientation, 8)
    XCTAssertEqual(loaded.buffer.width, 32)
    XCTAssertEqual(loaded.buffer.height, 64)
    let pixels = loaded.buffer.pixels
    assertCell(pixels, at: 264, red: Self.bright, green: Self.bright, blue: Self.bright)
    assertCell(pixels, at: 280, red: 0...20_000, green: Self.bright, blue: Self.bright)
    assertCell(pixels, at: 776, red: Self.mid, green: Self.mid, blue: Self.mid)
    assertCell(pixels, at: 792, red: Self.dark, green: 0...16_383, blue: Self.bright)
    assertCell(pixels, at: 1288, red: Self.bright, green: Self.bright, blue: Self.dark)
    assertCell(pixels, at: 1304, red: Self.dark, green: Self.bright, blue: 0...44_000)
    assertCell(pixels, at: 1800, red: Self.bright, green: Self.dark, blue: 20_000...65_535)
    assertCell(pixels, at: 1816, red: Self.bright, green: Self.dark, blue: Self.dark)
  }

  func testLoadPreservesFilenameAndMatchesDataLoad() throws {
    let source = try makePhoto()
    let byData = try PhotoLoader.load(data: source.data, filename: source.filename)
    let byFile = try PhotoLoader.load(fileAt: source.url)

    XCTAssertEqual(byData.filename, source.filename)
    XCTAssertEqual(byFile.filename, source.filename)
    XCTAssertEqual(byData.buffer.width, byFile.buffer.width)
    XCTAssertEqual(byData.buffer.height, byFile.buffer.height)
    XCTAssertEqual(byData.buffer.pixels, byFile.buffer.pixels)
  }

  // MARK: - RAW decoder

  func testRawDecoderIsNilForOtherFiles() async throws {
    let decoder = try await PhotoLoader.rawDecoder(forFileAt: makePhoto().url)
    XCTAssertNil(decoder)
  }

  /// Version 8 of Apple's decoder turns the night sky magenta.
  func testDarkAreasOfHighISOPhotoAreNotMagenta() async throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../testdata/ALP00690.ARW").standardizedFileURL
    try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "No sample photo")
    let decoder = try await PhotoLoader.rawDecoder(forFileAt: url)
    try XCTSkipUnless(decoder == .version9, "Version 9 is not available")
    let loaded = try PhotoLoader.load(fileAt: url, rawDecoder: decoder)
    XCTAssertEqual(loaded.rawDecoder, .version9)
    XCTAssertEqual(loaded.buffer.width, 6000)
    XCTAssertEqual(loaded.buffer.height, 4000)
    var sums = [0.0, 0.0, 0.0]
    for y in 1000..<1200 {
      for x in 4500..<4700 {
        for channel in 0..<3 {
          sums[channel] += Double(loaded.buffer.pixels[(y * 6000 + x) * 4 + channel])
        }
      }
    }
    XCTAssertLessThan(sums[0], sums[1] * 1.5, "red against green")
  }

  /// The preview is there first, and the developed photo replaces it.
  @MainActor
  func testRawPreviewIsShownUntilThePhotoIsDeveloped() async throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../testdata/ALP05485.ARW").standardizedFileURL
    try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "No sample photo")
    let processor = PhotoProcessor()
    let start = ContinuousClock.now
    processor.load(fileAt: url)
    while processor.isBusy, processor.previewImage == nil {
      try await Task.sleep(for: .milliseconds(5))
    }
    print("Preview after", ContinuousClock.now - start)
    let preview = try XCTUnwrap(processor.previewImage)
    XCTAssertEqual(processor.phase, .loading)
    XCTAssertLessThan(preview.width, preview.height)
    await processor.waitUntilSettled()
    print("Photo after", ContinuousClock.now - start)
    XCTAssertNil(processor.previewImage)
    let photo = try XCTUnwrap(processor.originalImage)
    XCTAssertEqual(photo.width, 4000)
    XCTAssertEqual(photo.height, 6000)
  }

  /// The iOS photo picker names RAW files `.jpeg`.
  func testRawFileNamedJpegIsStoredAsRaw() async throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent()
      .appending(path: "../testdata/ALP00690.ARW").standardizedFileURL
    try XCTSkipUnless(FileManager.default.isReadableFile(atPath: url.path), "No sample photo")
    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let picked = folder.appending(component: "ALP00690.jpeg")
    try FileManager.default.copyItem(at: url, to: picked)

    let store = PhotoStore(
      directory: folder.appending(component: "Photos"),
      results: folder.appending(component: "Results"))
    let photo = try await store.add(fileAt: picked).photo

    XCTAssertEqual(photo.url.lastPathComponent, "ALP00690.arw")
    let decoder = try await PhotoLoader.rawDecoder(forFileAt: photo.url)
    XCTAssertNotNil(decoder)
  }

  func testStorageNameIsKeptForOtherFiles() throws {
    let photo = try makePhoto().url
    XCTAssertEqual(PhotoLoader.storageName(forFileAt: photo), photo.lastPathComponent)
    let missing = URL(filePath: "/nonexistent/a.ARW")
    XCTAssertEqual(PhotoLoader.storageName(forFileAt: missing), "a.ARW")
  }

  func testOtherFilesHaveNoEmbeddedPreview() async throws {
    let preview = await PhotoLoader.embeddedPreview(ofFileAt: try makePhoto().url)
    XCTAssertNil(preview)
  }

  // MARK: - Corrupt input

  func testLoadCorruptDataThrowsInsteadOfCrashing() {
    let corrupt = Data([0x00, 0x01, 0x02, 0x03])
    XCTAssertThrowsError(try PhotoLoader.load(data: corrupt, filename: "broken.jpg"))
    XCTAssertThrowsError(try PhotoLoader.load(data: corrupt, filename: "broken.arw"))
  }

  // MARK: - EXIF inheritance on export

  func testExportInheritsExifAndForcesOrientationUpright() throws {
    let source = try makePhoto(orientation: 6)
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)

    let png = try PhotoCodec.encodePNG(loaded.buffer, propertiesPlist: loaded.metadataPlist)
    let jpeg = try PhotoCodec.encodeJPEG(loaded.buffer, propertiesPlist: loaded.metadataPlist)
    let tiff = try PhotoCodec.encodeTIFF(loaded.buffer, propertiesPlist: loaded.metadataPlist)
    let heic = try PhotoCodec.encodeHEIC(loaded.buffer, propertiesPlist: loaded.metadataPlist)
    let psd = try PhotoCodec.encodePSD(loaded.buffer, propertiesPlist: loaded.metadataPlist)
    for data in [png, jpeg, tiff, heic, psd] {
      let properties = try XCTUnwrap(imageProperties(of: data))
      XCTAssertEqual(properties[kCGImagePropertyOrientation as String] as? Int, 1)
      let exif = try XCTUnwrap(
        properties[kCGImagePropertyExifDictionary as String] as? [String: Any])
      XCTAssertEqual(
        exif[kCGImagePropertyExifFNumber as String] as? Double ?? 0, 4.0, accuracy: 0.001)
      let tiff = try XCTUnwrap(
        properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any])
      XCTAssertEqual(tiff[kCGImagePropertyTIFFOrientation as String] as? Int, 1)
    }
  }

  func testExportHasTheChosenBitDepthAndAlphaOnlyIfNeeded() async throws {
    var buffer = PhotoBuffer(
      width: 64, height: 64, pixels: [UInt16](repeating: .max, count: 64 * 64 * 4))
    for format in ExportFormat.allCases where format != .dng {
      for depth in format.bitDepths {
        let data = try await PhotoExport(buffer: buffer, format: format, bitDepth: depth).encoded()
        let properties = try XCTUnwrap(imageProperties(of: data))
        let name = "\(format.title) \(depth)"
        XCTAssertEqual(properties[kCGImagePropertyDepth as String] as? Int, depth, name)
        XCTAssertNotEqual(properties[kCGImagePropertyHasAlpha as String] as? Bool, true, name)
      }
    }
    for channel in 0..<4 { buffer.pixels[channel] = 0 }
    let properties = try XCTUnwrap(imageProperties(of: PhotoCodec.encodePNG(buffer)))
    XCTAssertEqual(properties[kCGImagePropertyHasAlpha as String] as? Bool, true)
  }

  func testEightBitExportKeepsTheColors() throws {
    let color: [UInt16] = [10_000, 30_000, 50_000, .max]
    let pixels = (0..<64 * 64).flatMap { _ in color }
    let buffer = PhotoBuffer(width: 64, height: 64, pixels: pixels)
    let files = [
      try PhotoCodec.encodePNG(buffer, bitDepth: 8), try PhotoCodec.encodeTIFF(buffer, bitDepth: 8),
      try PhotoCodec.encodePSD(buffer, bitDepth: 8), try PhotoCodec.encodeHEIC(buffer, bitDepth: 8),
    ]
    for (file, accuracy) in zip(files, [257, 257, 257, 1028]) {
      let decoded = try PhotoCodec.decode(data: file)
      for channel in 0..<4 {
        XCTAssertEqual(
          Int(decoded.pixels[channel]), Int(color[channel]), accuracy: accuracy)
      }
    }
  }

  func testBitDepthFollowsTheFormat() {
    XCTAssertEqual(ExportFormat.allCases.map { $0.resolvedBitDepth(16) }, [16, 16, 16, 16, 10, 8])
    XCTAssertEqual(ExportFormat.allCases.map { $0.resolvedBitDepth(10) }, [16, 16, 16, 16, 10, 8])
    XCTAssertEqual(ExportFormat.allCases.map { $0.resolvedBitDepth(8) }, [16, 8, 8, 8, 8, 8])
    XCTAssertEqual(ExportFormat.jpeg.title, "JPEG (.jpg)")
  }

  func testDNGIsOnlyOfferedWithSensorValues() {
    XCTAssertTrue(ExportFormat.available(hasRAW: true).contains(.dng))
    XCTAssertFalse(ExportFormat.available(hasRAW: false).contains(.dng))
    XCTAssertEqual(ExportFormat.dng.resolved(hasRAW: false), .png)
    XCTAssertEqual(ExportFormat.dng.resolved(hasRAW: true), .dng)
    XCTAssertEqual(ExportFormat.tiff.resolved(hasRAW: false), .tiff)
  }

  func testEncodeWithoutPlistKeepsDefaultBehavior() throws {
    let source = try makePhoto()
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)
    let jpeg = try PhotoCodec.encodeJPEG(loaded.buffer)

    let properties = try XCTUnwrap(imageProperties(of: jpeg))
    // ImageIO synthesizes an Exif dictionary with pixel dimensions even
    // without properties, so check for an inherited field instead.
    let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
    XCTAssertNil(exif?[kCGImagePropertyExifFNumber as String])
    XCTAssertNotEqual(properties[kCGImagePropertyOrientation as String] as? Int, 6)
  }

  func testDisplayImageIs16Bpc() throws {
    let source = try makePhoto()
    let loaded = try PhotoLoader.load(data: source.data, filename: source.filename)
    let display = try XCTUnwrap(loaded.buffer.displayImage)
    XCTAssertEqual(display.width, 4)
    XCTAssertEqual(display.height, 2)
    XCTAssertEqual(display.bitsPerComponent, 16)
  }

  // MARK: - Helpers

  /// Dominant-channel thresholds for cell-color assertions. 16 bpc
  /// `createCGImage` output shifts colors by platform-dependent fractions,
  /// so tests assert ranges rather than exact values.
  private static let bright: ClosedRange<UInt16> = 45_000...65_535
  private static let mid: ClosedRange<UInt16> = 24_000...41_000
  private static let dark: ClosedRange<UInt16> = 0...8_192

  private func imageProperties(of data: Data) throws -> [String: Any] {
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    return try XCTUnwrap(properties)
  }

  /// Builds a small photo made of 4 columns x 2 rows of solid cells: the
  /// image's bottom row is red, green, blue, cyan and its top row is magenta,
  /// yellow, gray, white, with the given EXIF orientation and F-number
  /// metadata. `cellSize` scales each cell in pixels.
  private func makePhoto(orientation: Int = 1, cellSize: Int = 1) throws -> (
    data: Data, filename: String, url: URL
  ) {
    let width = 4 * cellSize
    let height = 2 * cellSize
    // CGContext y = 0 is the image bottom, so cell row 0 lands at the bottom.
    let cellColors: [[(r: Double, g: Double, b: Double)]] = [
      [(1, 0, 0), (0, 1, 0), (0, 0, 1), (0, 1, 1)],
      [(1, 0, 1), (1, 1, 0), (0.5, 0.5, 0.5), (1, 1, 1)],
    ]

    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 16,
        bytesPerRow: width * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for (row, colors) in cellColors.enumerated() {
      for (column, color) in colors.enumerated() {
        context.setFillColor(
          CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1))
        context.fill(
          CGRect(x: column * cellSize, y: row * cellSize, width: cellSize, height: cellSize))
      }
    }
    let rendered = try XCTUnwrap(context.makeImage())
    let data = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, rendered,
      [
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifISOSpeedRatings: [100],
          kCGImagePropertyExifExposureTime: 0.5,
          kCGImagePropertyExifFNumber: 4.0,
          kCGImagePropertyExifFocalLength: 24.0,
        ],
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: orientation],
      ] as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(destination))

    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("ZaraZaraTest-\(UUID().uuidString).jpg")
    try (data as Data).write(to: url)
    return (data as Data, url.lastPathComponent, url)
  }

  private func assertCell(
    _ pixels: [UInt16], at index: Int, red: ClosedRange<UInt16>, green: ClosedRange<UInt16>,
    blue: ClosedRange<UInt16>, file: StaticString = #filePath, line: UInt = #line
  ) {
    let base = index * 4
    XCTAssertTrue(
      red.contains(pixels[base]), "red at \(index): \(pixels[base])",
      file: file, line: line)
    XCTAssertTrue(
      green.contains(pixels[base + 1]), "green at \(index): \(pixels[base + 1])",
      file: file, line: line)
    XCTAssertTrue(
      blue.contains(pixels[base + 2]), "blue at \(index): \(pixels[base + 2])",
      file: file, line: line)
  }
}
