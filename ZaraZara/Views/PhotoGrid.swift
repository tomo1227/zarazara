import SwiftUI

/// The top screen: nothing but the opened photos.
struct PhotoGrid: View {
  @Environment(PhotoLibrary.self) private var library
  @AppStorage(GridTileSize.storageKey) private var tileSize = GridTileSize.medium
  @AppStorage(GridOptionsMenu.hidesDenoisedKey) private var hidesDenoised = false
  private static let spacing: CGFloat = 2
  #if os(macOS)
    /// The photo marked with the arrow keys, once they are used.
    @State private var markedID: LibraryPhoto.ID?
    @State private var width: CGFloat = 0
  #endif

  private var visiblePhotos: [LibraryPhoto] {
    hidesDenoised ? library.pendingPhotos : library.photos
  }

  var body: some View {
    if library.photos.isEmpty {
      ContentUnavailableView(
        "No photo yet",
        systemImage: "photo.on.rectangle",
        description: Text("Choose a photo from your library to get started.")
      )
    } else if visiblePhotos.isEmpty {
      ContentUnavailableView {
        Label("All photos are denoised", systemImage: "checkmark.circle")
      } description: {
        Text("Denoised photos are hidden.")
      } actions: {
        Button("Show denoised photos") { hidesDenoised = false }
      }
    } else {
      #if os(macOS)
        ScrollViewReader { proxy in
          grid
            .background { keyActions }
            .onChange(of: markedID) { _, id in
              if let id { proxy.scrollTo(id) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
          proxy.size.width
        } action: {
          width = $0
        }
        .onChange(of: library.selectedID) { _, id in
          // Coming back, the mark is on the photo that was shown last.
          if let id, markedID != nil { markedID = id }
        }
      #else
        grid
      #endif
    }
  }

  private var grid: some View {
    ScrollView {
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: tileSize.minimumWidth), spacing: Self.spacing)],
        spacing: Self.spacing
      ) {
        ForEach(visiblePhotos) { photo in
          PhotoTile(photo: photo)
            .aspectRatio(1, contentMode: .fit)
            #if os(macOS)
              .overlay {
                Rectangle()
                .strokeBorder(Color.accentColor, lineWidth: photo.id == markedID ? 4 : 0)
                .allowsHitTesting(false)
              }
            #endif
        }
      }
    }
  }

  #if os(macOS)
    private var columnCount: Int {
      tileSize.columnCount(width: width, spacing: Self.spacing)
    }

    private var keyActions: some View {
      Group {
        KeyAction(.leftArrow) { move(by: -1) }
        KeyAction(.rightArrow) { move(by: 1) }
        KeyAction(.upArrow) { move(by: -columnCount) }
        KeyAction(.downArrow) { move(by: columnCount) }
        KeyAction(.return) {
          // The marked photo may have been hidden since.
          if let markedID, visiblePhotos.contains(where: { $0.id == markedID }) {
            library.select(markedID)
          }
        }
      }
      // The grid stays alive below an open photo.
      .disabled(library.selectedID != nil)
    }

    private func move(by offset: Int) {
      let photos = visiblePhotos
      guard !photos.isEmpty else { return }
      let index = photos.firstIndex { $0.id == markedID }
      let target = Self.index(
        movingFrom: index, by: offset, count: photos.count, columns: columnCount)
      markedID = photos[target].id
    }

    /// The first move marks the first photo. Moving down to a last row that
    /// is too short goes to its end; other moves out of the grid stay put.
    static func index(movingFrom index: Int?, by offset: Int, count: Int, columns: Int) -> Int {
      guard let index else { return 0 }
      let target = index + offset
      if target < 0 { return index }
      if target < count { return target }
      return index / columns < (count - 1) / columns ? count - 1 : index
    }
  #endif
}
