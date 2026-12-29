import PhotosUI
import SwiftUI

/// Export options sheet: renders the denoised buffer to a file.
struct ExportSheet: View {
  let buffer: PhotoBuffer
  let format: ExportFormat
  /// Serialized metadata of the original photo, inherited on export.
  var propertiesPlist: Data?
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
      .navigationTitle("Export")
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
      let format = format
      let data = try await Task.detached(priority: .userInitiated) {
        switch format {
        case .png: try PhotoCodec.encodePNG(buffer, propertiesPlist: propertiesPlist)
        case .jpeg: try PhotoCodec.encodeJPEG(buffer, propertiesPlist: propertiesPlist)
        }
      }.value
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZaraZara-\(UUID().uuidString).\(format.fileExtension)")
      try data.write(to: url)
      fileURL = url
      pro.recordExport()
    } catch {
      errorText = error.localizedDescription
    }
  }
}

enum ExportFormat {
  case png
  case jpeg

  var fileExtension: String {
    switch self {
    case .png: "png"
    case .jpeg: "jpg"
    }
  }
}
