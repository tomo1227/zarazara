import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
  import PhotosUI
#endif

/// The grid of photos; choosing one opens it.
struct ContentView: View {
  @Environment(PhotoLibrary.self) private var library
  @State private var isPhotoShown = false
  @State private var isLicensesShown = false
  #if os(iOS)
    @State private var pickedPhotos: [PhotosPickerItem] = []
  #else
    @State private var isFileImporterPresented = false
  #endif

  var body: some View {
    NavigationStack {
      PhotoGrid()
        .navigationTitle("ZaraZara")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          ToolbarItem(placement: .primaryAction) { addButton }
          ToolbarItem(placement: .automatic) {
            Button {
              isLicensesShown = true
            } label: {
              Label("Licenses", systemImage: "doc.text")
            }
          }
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
          await library.add(filesAt: [photo.url])
          try? FileManager.default.removeItem(at: photo.url.deletingLastPathComponent())
        }
      }
    }
  #endif
}

/// A picked photo copied to a stable URL that keeps its original filename.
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
