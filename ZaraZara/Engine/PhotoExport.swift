import SwiftUI
import UniformTypeIdentifiers

/// A denoised photo with all that is needed to write it to a file.
struct PhotoExport: Sendable {
  let buffer: PhotoBuffer
  let format: ExportFormat
  /// One of ``ExportFormat/bitDepths``.
  let bitDepth: Int
  /// Serialized metadata of the original photo, inherited on export.
  var propertiesPlist: Data?
  /// Needed for ``ExportFormat/dng``.
  var raw: RawResult?

  @concurrent
  func encoded() async throws -> Data {
    switch format {
    case .png:
      try PhotoCodec.encodePNG(
        buffer, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
    case .tiff:
      try PhotoCodec.encodeTIFF(
        buffer, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
    case .psd:
      try PhotoCodec.encodePSD(buffer, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
    case .heic:
      try PhotoCodec.encodeHEIC(
        buffer, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
    case .jpeg: try PhotoCodec.encodeJPEG(buffer, propertiesPlist: propertiesPlist)
    case .dng: try dng()
    }
  }

  private func dng() throws -> Data {
    guard let raw else { throw RawMosaic.unsupported }
    return try Engine.denoisedDNG(fileAt: raw.file, settings: raw.tuning)
  }
}

/// A RAW file and the settings it was denoised with. The denoised sensor values
/// are not kept, so exporting them means denoising again.
struct RawResult: Sendable {
  let file: URL
  let tuning: Tuning
}

/// The file format for saving and sharing.
enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
  case dng
  case png
  case tiff
  case psd
  case heic
  case jpeg

  static let storageKey = "exportFormat"
  static let bitDepthKey = "exportBitDepth"
  static let defaultBitDepth = 16

  var id: Self { self }

  /// The formats for a result. Only some have sensor values for a DNG file.
  static func available(hasRAW: Bool) -> [ExportFormat] {
    allCases.filter { $0 != .dng || hasRAW }
  }

  /// The format to use instead of a chosen one that is not available.
  func resolved(hasRAW: Bool) -> ExportFormat {
    self == .dng && !hasRAW ? .png : self
  }

  /// The bits per channel that files of this format can have, in order.
  var bitDepths: [Int] {
    switch self {
    case .dng: [16]
    case .png, .tiff, .psd: [8, 16]
    case .heic: [8, 10]
    case .jpeg: [8]
    }
  }

  /// The bit depth to use for a chosen one: the next higher one if the format
  /// does not have it, or else its highest.
  func resolvedBitDepth(_ chosen: Int) -> Int {
    bitDepths.first { $0 >= chosen } ?? bitDepths[bitDepths.count - 1]
  }

  /// The same in every language.
  var title: String { "\(rawValue.uppercased()) (.\(fileExtension))" }

  var type: UTType {
    switch self {
    case .dng: .dng
    case .png: .png
    case .tiff: .tiff
    case .psd: PhotoCodec.psd
    case .heic: .heic
    case .jpeg: .jpeg
    }
  }

  var fileExtension: String {
    switch self {
    case .dng: "dng"
    case .png: "png"
    case .tiff: "tiff"
    case .psd: "psd"
    case .heic: "heic"
    case .jpeg: "jpg"
    }
  }
}
