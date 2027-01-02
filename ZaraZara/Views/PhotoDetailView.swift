import SwiftUI

/// The selected photo with its settings, and the actions on it.
struct PhotoDetailView: View {
  @Environment(PhotoLibrary.self) private var library
  @Environment(PhotoProcessor.self) private var processor
  @Environment(TuningModel.self) private var tuning
  @Environment(ProStore.self) private var pro
  @AppStorage(ExportFormat.storageKey) private var format = ExportFormat.png
  @State private var sharedPhoto: PhotoExport?
  @State private var saver = PhotoSaver()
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
      .sheet(item: $sharedPhoto) { ExportSheet(photo: $0) }
      .photoSaving(saver)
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
      SaveButton(phase: saver.phase, onSave: save)
        .disabled(processor.result == nil || saver.phase == .saving)
      Button("Share", systemImage: "square.and.arrow.up") {
        if pro.unlockExport() { sharedPhoto = denoisedPhoto }
      }
      .disabled(processor.result == nil)
    }
  }

  private var denoisedPhoto: PhotoExport? {
    processor.result.map {
      PhotoExport(buffer: $0, format: format, propertiesPlist: processor.source?.metadataPlist)
    }
  }

  private func save() {
    guard let photo = denoisedPhoto, let selected = library.selected else { return }
    let name = (selected.name as NSString).deletingPathExtension
    saver.save(photo, name: name, countingIn: pro)
  }
}
