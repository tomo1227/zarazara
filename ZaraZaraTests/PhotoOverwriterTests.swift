import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import ZaraZara

final class PhotoOverwriterTests: XCTestCase {
  func testOnlyWritableFormatsCanBeOverwritten() {
    for name in ["a.tif", "a.tiff", "a.psd", "a.jpg", "a.png"] {
      XCTAssertTrue(PhotoOverwriter.canOverwrite(URL(filePath: "/\(name)")), name)
    }
    for name in ["a.arw", "a.dng", "a.heic", "a"] {
      XCTAssertFalse(PhotoOverwriter.canOverwrite(URL(filePath: "/\(name)")), name)
    }
  }

  func testOverwritingKeepsFormatDepthAndMetadata() async throws {
    for (name, type, depth) in [
      ("a.tif", UTType.tiff, 16), ("b.tif", .tiff, 8), ("a.psd", PhotoCodec.psd, 16),
      ("a.jpg", .jpeg, 8), ("a.png", .png, 16),
    ] {
      let url = try temporaryDirectory().appending(component: name)
      try makeFile(type: type, depth: depth).write(to: url)

      try await PhotoOverwriter.overwrite(url, with: buffer(value: 40_000))

      let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
      XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier, name)
      let properties = try XCTUnwrap(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
      XCTAssertEqual(properties["Depth"] as? Int, depth, name)
      XCTAssertEqual(properties["Orientation"] as? Int ?? 1, 1, name)
      XCTAssertEqual(properties["ProfileName"] as? String, "sRGB IEC61966-2.1", name)
      XCTAssertEqual(PhotoExif(properties: properties)?.iso, 6400, name)
      let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
      XCTAssertEqual(
        CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString)
          as String?, "4", name)
      let pixel = try PhotoLoader.load(fileAt: url).buffer.pixels[0]
      XCTAssertEqual(Double(pixel), 40_000, accuracy: 600, name)
    }
  }

  func testLayersAreNotOverwritten() async throws {
    // A PSD header, no color data, no resources, and a section with layers.
    var psd = Data("8BPS".utf8) + Data([0, 1]) + Data(count: 20 + 4 + 4)
    XCTAssertFalse(PhotoOverwriter.hasLayers(psd + Data(count: 4)))
    psd += Data([0, 0, 0, 8, 0, 0, 0, 4, 0, 0, 0, 0])
    XCTAssertTrue(PhotoOverwriter.hasLayers(psd))

    let flat = try makeFile(type: .tiff, depth: 16)
    XCTAssertFalse(PhotoOverwriter.hasLayers(flat))
    // One more directory at the end, with the entry that Photoshop adds.
    let isLittleEndian = flat.starts(with: Data("II".utf8))
    func bytes(_ value: Int, _ count: Int) -> Data {
      let data = Data((0..<count).map { UInt8(value >> ($0 * 8) & 0xFF) })
      return isLittleEndian ? data : Data(data.reversed())
    }
    let old = flat[4..<8].reversed().reduce(0) { $0 << 8 | Int($1) }
    let offset = isLittleEndian ? old : flat[4..<8].reduce(0) { $0 << 8 | Int($1) }
    let count = flat[offset..<offset + 2].enumerated().reduce(0) {
      $0 | Int($1.element) << (isLittleEndian ? $1.offset * 8 : 8 - $1.offset * 8)
    }
    var layered = flat
    layered.replaceSubrange(4..<8, with: bytes(flat.count, 4))
    layered += bytes(count + 1, 2)
    layered += flat[offset + 2..<offset + 2 + count * 12]
    layered += bytes(37724, 2) + bytes(7, 2) + bytes(4, 4) + Data(count: 4) + Data(count: 4)
    XCTAssertTrue(PhotoOverwriter.hasLayers(layered))

    let url = try temporaryDirectory().appending(component: "layers.tif")
    try layered.write(to: url)
    do {
      try await PhotoOverwriter.overwrite(url, with: buffer(value: 1))
      XCTFail("The layers would be lost")
    } catch {}
    XCTAssertEqual(try Data(contentsOf: url), layered)
  }

  func testMissingFileIsNotCreated() async throws {
    let url = try temporaryDirectory().appending(component: "gone.tif")
    do {
      try await PhotoOverwriter.overwrite(url, with: buffer(value: 1))
      XCTFail("There is nothing to overwrite")
    } catch {}
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
  }

  @MainActor
  func testOpenedFileIsShownOnceAndRemembersItsOrigin() async throws {
    let folder = try temporaryDirectory()
    let store = PhotoStore(
      directory: folder.appending(component: "store"),
      results: folder.appending(component: "results"))
    let earlier = folder.appending(component: "earlier.png")
    try makeFile(type: .png, depth: 8).write(to: earlier)
    await PhotoLibrary(store: store).add(filesAt: [earlier])

    // Opened before the earlier photos are restored.
    let url = folder.appending(component: "a.tif")
    try makeFile(type: .tiff, depth: 16).write(to: url)
    let library = PhotoLibrary(store: store)
    await library.open(url)
    await library.restore()
    XCTAssertEqual(library.photos.map(\.name), ["earlier.png", "a.tif"])
    XCTAssertTrue(library.photos.allSatisfy { $0.thumbnail != nil })
    XCTAssertEqual(library.selected?.stored.origin, url)
    XCTAssertNil(library.photos[0].stored.origin)

    library.deselect()
    await library.open(url)
    XCTAssertEqual(library.photos.count, 2)
    XCTAssertEqual(library.selected?.name, "a.tif")
    XCTAssertEqual(store.load().map(\.origin), [nil, url])

    // The changed file is a new photo.
    try await PhotoOverwriter.overwrite(url, with: buffer(value: 9_000))
    await library.open(url)
    XCTAssertEqual(library.photos.count, 3)
    XCTAssertEqual(library.selectedID, library.photos[2].id)
    XCTAssertEqual(library.photos.map(\.stored.origin), [nil, nil, url])
    XCTAssertEqual(store.load().map(\.origin), [nil, nil, url])
  }

  private func buffer(value: UInt16) -> PhotoBuffer {
    PhotoBuffer(
      width: 16, height: 16,
      pixels: (0..<16 * 16 * 4).map { $0 % 4 == 3 ? .max : value })
  }

  /// A photo with a rating, as Lightroom writes it.
  private func makeFile(type: UTType, depth: Int) throws -> Data {
    let metadata = CGImageMetadataCreateMutable()
    for (path, value) in [("xmp:Rating", "4"), ("tiff:Orientation", "1")] {
      XCTAssertTrue(
        CGImageMetadataSetValueWithPath(metadata, nil, path as CFString, value as CFString))
    }
    XCTAssertTrue(
      CGImageMetadataSetValueMatchingImageProperty(
        metadata, kCGImagePropertyExifDictionary, kCGImagePropertyExifISOSpeedRatings,
        [6400] as CFArray))
    return try PhotoCodec.encode(
      buffer(value: 20_000), type: type, bitDepth: depth, metadata: metadata)
  }

  private func temporaryDirectory() throws -> URL {
    let url = URL.temporaryDirectory.appending(component: "ZaraZaraTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }
}
