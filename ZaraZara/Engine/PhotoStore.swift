import CoreGraphics
import Foundation
import ImageIO

/// A photo copied into the app. The original filename is kept, with
/// the extension corrected if RAW detection needs it.
struct StoredPhoto: Sendable {
  let id: String
  let url: URL
  /// The file that another app handed over for editing, to write the result
  /// back to.
  var origin: URL?
}

/// A denoised photo with the settings that produced it.
struct DenoisedPhoto: Sendable {
  let buffer: PhotoBuffer
  let tuning: Tuning
  let seconds: Double
}

/// Keeps copies of the opened photos and the last result of each, so they are
/// back after a relaunch.
///
/// Copies, not bookmarks: picked photos on iOS have no lasting URL, and on
/// macOS the originals may be moved or deleted.
struct PhotoStore: Sendable {
  private struct Manifest: Codable {
    var ids: [String]
    /// By photo ID. Earlier builds did not write it.
    var origins: [String: URL]?
  }

  private struct ResultInfo: Codable {
    let width: Int
    let height: Int
    let tuning: Tuning
    let seconds: Double
  }

  static let app: PhotoStore = {
    let directory = URL.applicationSupportDirectory
      .appending(component: Bundle.main.bundleIdentifier ?? "ZaraZara")
    return PhotoStore(
      directory: directory, results: directory.appending(component: "Results"))
  }()

  /// Holds one folder per photo, named by its ID, and the manifest.
  let directory: URL
  let results: URL

  private var manifestURL: URL { directory.appending(component: "photos.json") }

  // MARK: Photos

  /// Copies a photo into the store. Files that are not images throw.
  @concurrent
  func add(
    fileAt source: URL, origin: URL? = nil
  ) async throws -> (photo: StoredPhoto, thumbnail: CGImage) {
    let id = UUID().uuidString
    let folder = directory.appending(component: id)
    let url = folder.appending(component: PhotoLoader.storageName(forFileAt: source))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
      try FileManager.default.copyItem(at: source, to: url)
      guard let thumbnail = Self.makeThumbnail(of: url) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return (StoredPhoto(id: id, url: url, origin: origin), thumbnail)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  func remove(_ photo: StoredPhoto) {
    try? FileManager.default.removeItem(at: directory.appending(component: photo.id))
    try? FileManager.default.removeItem(at: resultURL(photo.id))
  }

  /// Whether the file the photo came from is still the same as the copy.
  @concurrent
  func isOriginUnchanged(_ photo: StoredPhoto) async -> Bool {
    guard let origin = photo.origin else { return false }
    return FileManager.default.contentsEqual(atPath: origin.path, andPath: photo.url.path)
  }

  func saveOrder(_ photos: [StoredPhoto]) {
    let origins = photos.compactMap { photo in photo.origin.map { (photo.id, $0) } }
    let manifest = Manifest(
      ids: photos.map(\.id), origins: Dictionary(uniqueKeysWithValues: origins))
    try? JSONEncoder().encode(manifest)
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
      ).first.map { StoredPhoto(id: id, url: $0, origin: manifest.origins?[id]) }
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

  /// Replaces the earlier result of the photo. The pixels are not compressed:
  /// that takes half a minute per photo to save a third of the space.
  @concurrent
  func saveResult(_ result: DenoisedPhoto, for id: String) async throws {
    try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
    // Large, and can be made again from the photo.
    var folder = results
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)

    let info = try JSONEncoder().encode(
      ResultInfo(
        width: result.buffer.width, height: result.buffer.height, tuning: result.tuning,
        seconds: result.seconds))
    // The old result stays until the new one is complete.
    let unfinished = results.appending(component: "\(UUID().uuidString).\(Self.unfinished)")
    do {
      try Data().write(to: unfinished)
      let file = try FileHandle(forWritingTo: unfinished)
      defer { try? file.close() }
      try file.write(contentsOf: withUnsafeBytes(of: UInt32(info.count).littleEndian) { Data($0) })
      try file.write(contentsOf: info)
      try result.buffer.pixels.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        try file.write(
          contentsOf: Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: bytes.count,
            deallocator: .none))
      }
      guard rename(unfinished.path, resultURL(id).path) == 0 else {
        throw CocoaError(.fileWriteUnknown)
      }
    } catch {
      try? FileManager.default.removeItem(at: unfinished)
      throw error
    }
  }

  func loadResult(for id: String) -> DenoisedPhoto? {
    guard let (info, data, start) = openResult(at: resultURL(id)) else { return nil }
    let count = info.width * info.height * 4
    let pixels = [UInt16](unsafeUninitializedCapacity: count) { buffer, initialized in
      _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer), from: start..<data.count)
      initialized = count
    }
    return DenoisedPhoto(
      buffer: PhotoBuffer(width: info.width, height: info.height, pixels: pixels),
      tuning: info.tuning, seconds: info.seconds)
  }

  /// The IDs of the photos that have a result. Deletes what an interrupted
  /// save left behind and the results of photos that are gone.
  func restoreResults() -> Set<String> {
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: results, includingPropertiesForKeys: nil)) ?? []
    var ids = Set<String>()
    for file in files {
      let id = file.deletingPathExtension().lastPathComponent
      let hasPhoto = FileManager.default.fileExists(
        atPath: directory.appending(component: id).path)
      if file.pathExtension == Self.unfinished || !hasPhoto {
        try? FileManager.default.removeItem(at: file)
      } else if openResult(at: file) != nil {
        ids.insert(id)
      }
    }
    return ids
  }

  /// Reads the settings and finds the pixels, which are not loaded yet.
  private func openResult(at url: URL) -> (info: ResultInfo, data: Data, pixels: Int)? {
    let prefix = MemoryLayout<UInt32>.size
    guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > prefix
    else { return nil }
    let length = data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    let start = prefix + Int(length)
    guard start <= data.count,
      let info = try? JSONDecoder().decode(ResultInfo.self, from: data[prefix..<start]),
      data.count - start == info.width * info.height * 4 * MemoryLayout<UInt16>.stride
    else { return nil }
    return (info, data, start)
  }

  private static let unfinished = "unfinished"

  private func resultURL(_ id: String) -> URL {
    results.appending(component: "\(id).result")
  }
}
