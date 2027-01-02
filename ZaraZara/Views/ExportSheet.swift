import SwiftUI
import UniformTypeIdentifiers

/// Renders the denoised photo to a file and offers to share it.
struct ExportSheet: View {
  let photo: PhotoExport
  @Environment(\.dismiss) private var dismiss
  @Environment(ProStore.self) private var pro
  @State private var fileURL: URL?
  @State private var errorText: String?

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        if let fileURL {
          ShareLink(item: fileURL, preview: SharePreview("Denoised photo")) {
            Label("Share", systemImage: "square.and.arrow.up")
          }
          .buttonStyle(.borderedProminent)
        } else if let errorText {
          Text(errorText)
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
        } else {
          ProgressView("Preparing export…")
        }
      }
      .padding()
      .navigationTitle("Share")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
        }
      }
      .task {
        await render()
      }
    }
  }

  private func render() async {
    do {
      let data = try await photo.encoded()
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZaraZara-\(UUID().uuidString).\(photo.format.fileExtension)")
      try data.write(to: url)
      fileURL = url
      pro.recordExport()
    } catch {
      errorText = error.localizedDescription
    }
  }
}

/// A denoised photo with all that is needed to write it to a file.
struct PhotoExport: Identifiable, Sendable {
  let id = UUID()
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
