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
  #if os(iOS)
    @State private var isManualShown = false
  #endif
  @State private var batchRequest: BatchRequest?
  @State private var isDropTargeted = false
  private let filter = StoredPhotoFilter()
  @State private var isSelecting = false
  @State private var selection = Set<LibraryPhoto.ID>()
  @State private var isSelectionRemoveShown = false
  #if os(iOS)
    @State private var pickedPhotos: [PhotosPickerItem] = []
  #else
    @State private var isFileImporterPresented = false
  #endif

  var body: some View {
    @Bindable var pro = pro
    NavigationStack {
      PhotoGrid(selection: $selection, isSelecting: isSelecting)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if let batch = library.batch {
            BatchBar(batch: batch)
          } else if isSelecting {
            SelectionBar(
              count: shownSelection.count,
              canDenoise: library.canDenoise(in: shownSelection, redoing: true),
              onDenoise: {
                if pro.unlockBatch() { batchRequest = BatchRequest(photoIDs: shownSelection) }
              },
              onRemove: { isSelectionRemoveShown = true })
          }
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
        .sheet(item: $batchRequest) { BatchSheet(request: $0) }
        .confirmationDialog(
          "Remove selected photos?", isPresented: $isSelectionRemoveShown,
          titleVisibility: .visible
        ) {
          Button("Remove", role: .destructive) {
            library.removePhotos(shownSelection)
            selection = []
          }
        } message: {
          Text("Removes them from ZaraZara. The original files are not touched.")
        }
        .toolbar {
          #if os(iOS)
            ToolbarItem(placement: .title) { LaunchTitle() }
          #endif
          if isSelecting {
            // Only what helps to choose photos.
            ToolbarItem(placement: .primaryAction) { selectAllButton }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { selectButton }
          } else {
            ToolbarItem(placement: .primaryAction) { addButton }
            ToolbarItem(placement: .primaryAction) { batchButton }
            ToolbarItem(placement: .primaryAction) { selectButton }
            ToolbarItem(placement: .automatic) {
              FilterMenu().disabled(library.photos.isEmpty)
            }
            #if os(macOS)
              ToolbarItem(placement: .automatic) {
                GridOptionsMenu().disabled(library.photos.isEmpty)
              }
            #endif
            ToolbarItem(placement: .automatic) { moreMenu }
          }
        }
        .sheet(isPresented: $isLicensesShown) {
          LicensesView()
        }
        #if os(iOS)
          .sheet(isPresented: $isManualShown) { ManualView() }
        #endif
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
      if pro.unlockBatch() {
        batchRequest = BatchRequest(photoIDs: Set(library.photos.map(\.id)))
      }
    }
    .disabled(!library.canProcessBatch)
  }

  /// The chosen photos the grid shows. A filter may hide some of the chosen.
  private var shownSelection: Set<LibraryPhoto.ID> {
    selection.intersection(library.photos(matching: filter.value).map(\.id))
  }

  private var selectButton: some View {
    Button(
      isSelecting ? "Done" : "Select", systemImage: isSelecting ? "xmark" : "checkmark.circle"
    ) {
      withAnimation(.snappy) {
        isSelecting.toggle()
        selection = []
      }
    }
    .help(isSelecting ? "Done" : "Select")
    // Leaving the mode must stay possible after the last photo is removed.
    .disabled(library.photos.isEmpty && !isSelecting)
  }

  private var selectAllButton: some View {
    let visible = Set(library.photos(matching: filter.value).map(\.id))
    let isAllSelected = !visible.isEmpty && shownSelection == visible
    return Button(
      isAllSelected ? "Deselect All" : "Select All",
      systemImage: isAllSelected ? "checklist.unchecked" : "checklist.checked"
    ) {
      selection = isAllSelected ? [] : visible
    }
    .help(isAllSelected ? "Deselect All" : "Select All")
    .disabled(visible.isEmpty)
  }

  private var moreMenu: some View {
    Menu("More", systemImage: "ellipsis") {
      #if os(iOS)
        // One more button in the bar would leave no room for the title.
        GridOptionsMenu().disabled(library.photos.isEmpty)
        Divider()
      #endif
      if pro.isPro {
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
          Link("Manage subscription", destination: url)
        }
      } else {
        Button("ZaraZara Pro", systemImage: "sparkles") { pro.isPaywallShown = true }
      }
      #if os(iOS)
        // The Mac has it in the Help menu.
        Button("Manual", systemImage: "book") { isManualShown = true }
      #endif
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
