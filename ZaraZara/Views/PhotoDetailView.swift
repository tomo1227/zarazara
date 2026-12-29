import SwiftUI

/// The selected photo with its settings, and the actions on it.
struct PhotoDetailView: View {
  @Environment(PhotoLibrary.self) private var library
  @Environment(PhotoProcessor.self) private var processor
  @Environment(TuningModel.self) private var tuning
  @Environment(ProStore.self) private var pro
  @State private var exportItem: PhotoExportItem?
  @State private var comparison = ComparisonState()
  @FocusState private var isPanelFocused: Bool

  var body: some View {
    PhotoCompareView(comparison: $comparison, isPanelFocused: $isPanelFocused)
      .navigationTitle(library.selected?.name ?? "")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar { toolbarContent }
      // Denoising again keeps the zoomed spot; another photo starts over.
      .onChange(of: library.selectedID) { comparison = ComparisonState() }
      .sheet(item: $exportItem) { item in
        ExportSheet(
          buffer: item.buffer, format: item.format, propertiesPlist: item.propertiesPlist)
      }
      #if os(macOS)
        .background {
          OptionKeyReader {
            if processor.originalImage != nil { comparison.isMonochrome.toggle() }
          }
          Group {
            KeyAction(.leftArrow) { library.selectNeighbor(-1) }
            KeyAction(.rightArrow) { library.selectNeighbor(1) }
          }
          // While disabled, the arrow keys operate the focused slider.
          .disabled(isPanelFocused)
        }
      #endif
  }

  @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
    ToolbarItem(placement: .primaryAction) {
      Toggle(
        "Black & white", systemImage: "circle.lefthalf.filled", isOn: $comparison.isMonochrome
      )
      .disabled(processor.originalImage == nil)
      #if os(macOS)
        .help("Black & white (Option key)")
      #endif
    }
    ToolbarSpacer(.fixed, placement: .primaryAction)
    ToolbarItemGroup(placement: .primaryAction) {
      Button("Denoise", systemImage: "wand.and.stars") {
        guard pro.unlock(tuning.value.algorithm) else { return }
        processor.process(with: tuning.value)
      }
      .disabled(!library.canProcess)
      Menu("Export", systemImage: "square.and.arrow.up") {
        Button("PNG (16-bit)") {
          export(as: .png)
        }
        Button("JPEG (8-bit)") {
          export(as: .jpeg)
        }
        if !pro.isPro {
          Section { Text("Free exports left today: \(pro.freeExportsLeft())") }
        }
      }
      .disabled(processor.result == nil)
    }
  }

  /// Exports the denoised photo; a sheet reports progress and offers sharing.
  private func export(as format: ExportFormat) {
    guard let result = processor.result, pro.unlockExport() else { return }
    exportItem = PhotoExportItem(
      buffer: result,
      format: format,
      propertiesPlist: processor.source?.metadataPlist)
  }
}

private struct PhotoExportItem: Identifiable {
  let id = UUID()
  let buffer: PhotoBuffer
  let format: ExportFormat
  let propertiesPlist: Data?
}
