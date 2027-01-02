import SwiftUI

/// The selected photo with its settings, and the actions on it.
struct PhotoDetailView: View {
  @Environment(PhotoLibrary.self) private var library
  @Environment(PhotoProcessor.self) private var processor
  @Environment(TuningModel.self) private var tuning
  @Environment(ProStore.self) private var pro
  @AppStorage(ExportFormat.storageKey) private var format = ExportFormat.png
  @AppStorage(ExportFormat.bitDepthKey) private var bitDepth = ExportFormat.defaultBitDepth
  @State private var saver = PhotoSaver()
  @State private var sharer = PhotoSharer()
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
      .photoSaving(saver)
      .photoSharing(sharer)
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
      #if os(macOS)
        if let origin = library.selected?.stored.origin {
          Button("Overwrite original", systemImage: "square.and.arrow.down.on.square") {
            guard let result = processor.result else { return }
            saver.overwrite(origin, with: result, countingIn: pro)
          }
          .help("Overwrite the opened file, to return the result to the app it came from")
          .disabled(processor.result == nil || saver.phase == .saving)
        }
      #endif
      SaveButton(saver: saver, hasRAW: processor.rawResult != nil, onSave: save)
        .disabled(processor.result == nil || saver.phase == .saving)
      ShareButton(isPreparing: sharer.isPreparing, onShare: share)
        .disabled(processor.result == nil || sharer.isPreparing)
    }
  }

  private var denoisedPhoto: PhotoExport? {
    processor.result.map {
      let raw = processor.rawResult
      let format = format.resolved(hasRAW: raw != nil)
      return PhotoExport(
        buffer: $0, format: format, bitDepth: format.resolvedBitDepth(bitDepth),
        propertiesPlist: processor.source?.metadataPlist, raw: raw)
    }
  }

  /// The name of the selected photo without its extension.
  private var exportName: String {
    ((library.selected?.name ?? "ZaraZara") as NSString).deletingPathExtension
  }

  private func save() {
    guard let denoisedPhoto else { return }
    saver.save(denoisedPhoto, name: exportName, countingIn: pro)
  }

  private func share() {
    guard let denoisedPhoto else { return }
    sharer.share(denoisedPhoto, name: exportName, allowedBy: pro)
  }
}
