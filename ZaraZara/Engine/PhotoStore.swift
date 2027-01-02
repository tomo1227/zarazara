import CoreGraphics
import Foundation
import ImageIO

/// A photo copied into the app. The original filename is kept, with
/// the extension corrected if RAW detection needs it.
struct StoredPhoto: Sendable {
  let id: String
  let url: URL
}

/// A denoised photo with the settings that produced it.
struct DenoisedPhoto: Sendable {
  let buffer: PhotoBuffer
  let tuning: Tuning
  let seconds: Double
}

/// Keeps copies of the opened photos so they are back after a relaunch, and
/// the results of photos that are not on screen until the app quits.
///
/// Copies, not bookmarks: picked photos on iOS have no lasting URL, and on
/// macOS the originals may be moved or deleted.
struct PhotoStore: Sendable {
  private struct Manifest: Codable {
    var ids: [String]
  }

  private struct ResultInfo: Codable {
    let width: Int
    let height: Int
    let tuning: Tuning
    let seconds: Double
  }

  static let app = PhotoStore(
    directory: .applicationSupportDirectory
      .appending(component: Bundle.main.bundleIdentifier ?? "ZaraZara"),
    results: .temporaryDirectory.appending(component: "ZaraZara-Results"))

  /// Holds one folder per photo, named by its ID, and the manifest.
  let directory: URL
  let results: URL

  private var manifestURL: URL { directory.appending(component: "photos.json") }

  // MARK: Photos

  /// Copies a photo into the store. Files that are not images throw.
  @concurrent
  func add(fileAt source: URL) async throws -> (photo: StoredPhoto, thumbnail: CGImage) {
    let id = UUID().uuidString
    let folder = directory.appending(component: id)
    let url = folder.appending(component: PhotoLoader.storageName(forFileAt: source))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
      try FileManager.default.copyItem(at: source, to: url)
      guard let thumbnail = Self.makeThumbnail(of: url) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return (StoredPhoto(id: id, url: url), thumbnail)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  func remove(_ photo: StoredPhoto) {
    try? FileManager.default.removeItem(at: directory.appending(component: photo.id))
    try? FileManager.default.removeItem(at: resultURL(photo.id, "json"))
    try? FileManager.default.removeItem(at: resultURL(photo.id, "raw"))
  }

  func saveOrder(_ ids: [String]) {
    try? JSONEncoder().encode(Manifest(ids: ids))
      .write(to: manifestURL, options: .atomic)
  }

  func load() -> [StoredPhoto] {
    // Without a manifest there may be the one photo that earlier builds kept.
    let manifest =
      (try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL)))
      ?? Manifest(ids: ["LastPhoto"])
    return manifest.ids.compactMap { id in
      try? FileManager.default.contentsOfDirectory(
        at: directory.appending(component: id), includingPropertiesForKeys: nil,
        options: .skipsHiddenFiles
      ).first.map { StoredPhoto(id: id, url: $0) }
    }
  }

  @concurrent
  func thumbnail(of photo: StoredPhoto) async -> CGImage? {
    Self.makeThumbnail(of: photo.url)
  }

  @concurrent
  func exif(of photo: StoredPhoto) async -> PhotoExif? {
    PhotoExif(fileAt: photo.url)
  }

  private static func makeThumbnail(of url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 512,
      ] as CFDictionary)
  }

  // MARK: Results

  /// Writes the raw pixels: encoding 16-bit PNG would take seconds per photo.
  @concurrent
  func saveResult(_ result: DenoisedPhoto, for id: String) async throws {
    try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
    try result.buffer.pixels.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress else { return }
      try Data(
        bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes.count,
        deallocator: .none
      ).write(to: resultURL(id, "raw"), options: .atomic)
    }
    let info = ResultInfo(
      width: result.buffer.width, height: result.buffer.height, tuning: result.tuning,
      seconds: result.seconds)
    try JSONEncoder().encode(info).write(to: resultURL(id, "json"), options: .atomic)
  }

  func loadResult(for id: String) -> DenoisedPhoto? {
    guard
      let json = try? Data(contentsOf: resultURL(id, "json")),
      let info = try? JSONDecoder().decode(ResultInfo.self, from: json),
      let data = try? Data(contentsOf: resultURL(id, "raw"), options: .mappedIfSafe)
    else { return nil }
    let count = info.width * info.height * 4
    guard data.count == count * MemoryLayout<UInt16>.stride else { return nil }
    let pixels = [UInt16](unsafeUninitializedCapacity: count) { buffer, initialized in
      _ = data.copyBytes(to: buffer)
      initialized = count
    }
    return DenoisedPhoto(
      buffer: PhotoBuffer(width: info.width, height: info.height, pixels: pixels),
      tuning: info.tuning, seconds: info.seconds)
  }

  func removeAllResults() {
    try? FileManager.default.removeItem(at: results)
  }

  private func resultURL(_ id: String, _ fileExtension: String) -> URL {
    results.appending(component: "\(id).\(fileExtension)")
  }
}
