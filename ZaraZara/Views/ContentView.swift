import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
  import PhotosUI
#endif

/// The grid of photos; choosing one opens it.
struct ContentView: View {
  @Environment(PhotoLibrary.self) private var library
  @State private var isPhotoShown = false
  @Environment(TuningModel.self) private var tuning
  @Environment(ProStore.self) private var pro
  @State private var isLicensesShown = false
  @State private var isBatchConfirmationShown = false
  @State private var isDropTargeted = false
  #if os(iOS)
    @State private var pickedPhotos: [PhotosPickerItem] = []
  #else
    @State private var isFileImporterPresented = false
  #endif

  var body: some View {
    @Bindable var pro = pro
    NavigationStack {
      PhotoGrid()
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if let batch = library.batch { BatchBar(batch: batch) }
        }
        #if os(macOS)
          // Files keep their name and extension, which RAW detection needs.
          .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            Task { await library.add(filesAt: files) }
            return true
          } isTargeted: {
            isDropTargeted = $0
          }
        #else
          .dropDestination(for: PhotoFile.self) { photos, _ in
            guard !photos.isEmpty else { return false }
            Task {
              for photo in photos { await add(photo) }
            }
            return true
          } isTargeted: {
            isDropTargeted = $0
          }
        #endif
        .overlay {
          Rectangle()
            .strokeBorder(Color.accentColor, lineWidth: isDropTargeted ? 4 : 0)
            .allowsHitTesting(false)
        }
        .navigationTitle("ZaraZara")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          #if os(iOS)
            ToolbarItem(placement: .title) { LaunchTitle() }
          #endif
          ToolbarItem(placement: .primaryAction) { addButton }
          ToolbarItem(placement: .primaryAction) { batchButton }
          ToolbarItem(placement: .automatic) {
            FilterMenu().disabled(library.photos.isEmpty)
          }
          ToolbarItem(placement: .automatic) {
            GridOptionsMenu().disabled(library.photos.isEmpty)
          }
          ToolbarItem(placement: .automatic) { moreMenu }
        }
        .sheet(isPresented: $isLicensesShown) {
          LicensesView()
        }
        .navigationDestination(isPresented: $isPhotoShown) {
          PhotoDetailView()
            .onDisappear {
              // Only after the transition, so the photo does not vanish in it.
              if !isPhotoShown { library.deselect() }
            }
        }
    }
    .sheet(isPresented: $pro.isPaywallShown) {
      // Restoring purchases does not always produce a transaction update.
      Task { await pro.refresh() }
    } content: {
      PaywallView()
    }
    .onChange(of: library.selectedID, initial: true) { _, id in isPhotoShown = id != nil }
    .alert(
      "Some photos could not be opened.",
      isPresented: Binding(
        get: { !library.rejectedNames.isEmpty },
        set: { if !$0 { library.rejectedNames = [] } })
    ) {
    } message: {
      Text(library.rejectedNames, format: .list(type: .and))
    }
    .alert(
      "Some photos could not be denoised.",
      isPresented: Binding(
        get: { !library.failedNames.isEmpty && library.batch == nil },
        set: { if !$0 { library.failedNames = [] } })
    ) {
    } message: {
      Text(library.failedNames, format: .list(type: .and))
    }
    #if os(macOS)
      .fileImporter(
        isPresented: $isFileImporterPresented,
        allowedContentTypes: [.image],
        allowsMultipleSelection: true
      ) { result in
        guard case .success(let urls) = result else { return }
        Task { await library.add(filesAt: urls) }
      }
    #endif
  }

  private var batchButton: some View {
    Button("Denoise all", systemImage: "wand.and.stars") {
      if pro.unlockBatch() { isBatchConfirmationShown = true }
    }
    .disabled(!library.canProcessBatch)
    .confirmationDialog(
      "Denoise all photos with \(tuning.value.algorithm.title)?",
      isPresented: $isBatchConfirmationShown, titleVisibility: .visible
    ) {
      Button("Denoise") {
        Task { await library.processBatch(with: tuning.value) }
      }
    } message: {
      Text("Uses the current settings. Photos that are already denoised are skipped.")
    }
  }

  private var moreMenu: some View {
    Menu("More", systemImage: "ellipsis") {
      if pro.isPro {
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
          Link("Manage subscription", destination: url)
        }
      } else {
        Button("ZaraZara Pro", systemImage: "sparkles") { pro.isPaywallShown = true }
      }
      Button("Licenses", systemImage: "doc.text") { isLicensesShown = true }
    }
  }

  @ViewBuilder private var addButton: some View {
    #if os(macOS)
      // A real file picker: PhotosPicker only browses the photo library,
      // where RAW/JPEG files on disk cannot be selected.
      Button {
        isFileImporterPresented = true
      } label: {
        Label("Choose photo", systemImage: "photo.on.rectangle")
      }
    #else
      PhotosPicker(selection: $pickedPhotos, matching: .images) {
        Label("Choose photo", systemImage: "photo.on.rectangle")
      }
      .onChange(of: pickedPhotos) {
        guard !pickedPhotos.isEmpty else { return }
        load(pickedPhotos)
        pickedPhotos = []
      }
    #endif
  }

  /// Adds the picked photos in order. (iOS only; macOS adds the files from
  /// the file importer directly.)
  #if os(iOS)
    private func load(_ items: [PhotosPickerItem]) {
      Task {
        for item in items {
          guard let photo = try? await item.loadTransferable(type: PhotoFile.self) else {
            library.rejectedNames.append(String(localized: "Photo"))
            continue
          }
          await add(photo)
        }
      }
    }

    /// Adds a photo and removes its temporary copy.
    private func add(_ photo: PhotoFile) async {
      await library.add(filesAt: [photo.url])
      try? FileManager.default.removeItem(at: photo.url.deletingLastPathComponent())
    }
  #endif
}

/// A picked or dropped photo copied to a stable URL that keeps its original filename.
/// `PhotosPickerItem` only offers typeless `Data`; the extension is required
/// for RAW detection and the ImageIO type hint. (iOS only.)
#if os(iOS)
  struct PhotoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(contentType: .image) { photo in
        SentTransferredFile(photo.url)
      } importing: { received in
        let folder = URL.temporaryDirectory.appending(component: "ZaraZara-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(component: received.file.lastPathComponent)
        try FileManager.default.copyItem(at: received.file, to: destination)
        return PhotoFile(url: destination)
      }
    }
  }
#endif
