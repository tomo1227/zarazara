import SwiftUI
import UniformTypeIdentifiers

/// A denoised photo with all that is needed to write it to a file.
struct PhotoExport: Sendable {
  let buffer: PhotoBuffer
  let format: ExportFormat
  /// Serialized metadata of the original photo, inherited on export.
  var propertiesPlist: Data?

  @concurrent
  func encoded() async throws -> Data {
    switch format {
    case .png: try PhotoCodec.encodePNG(buffer, propertiesPlist: propertiesPlist)
    case .jpeg: try PhotoCodec.encodeJPEG(buffer, propertiesPlist: propertiesPlist)
    }
  }
}

/// The file format for saving and sharing.
enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
  case png
  case jpeg

  static let storageKey = "exportFormat"

  var id: Self { self }

  var title: LocalizedStringKey {
    switch self {
    case .png: "PNG (16-bit)"
    case .jpeg: "JPEG (8-bit)"
    }
  }

  var type: UTType {
    switch self {
    case .png: .png
    case .jpeg: .jpeg
    }
  }

  var fileExtension: String {
    switch self {
    case .png: "png"
    case .jpeg: "jpg"
    }
  }
}
