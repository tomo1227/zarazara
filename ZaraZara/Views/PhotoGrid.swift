import SwiftUI

/// The top screen: nothing but the opened photos.
struct PhotoGrid: View {
  @Environment(PhotoLibrary.self) private var library
  private nonisolated static let spacing: CGFloat = 2
  #if os(macOS)
    private nonisolated static let minimumWidth: CGFloat = 180
    /// The photo marked with the arrow keys, once they are used.
    @State private var markedID: LibraryPhoto.ID?
    @State private var columnCount = 1
  #else
    private nonisolated static let minimumWidth: CGFloat = 110
  #endif

  var body: some View {
    if library.photos.isEmpty {
      ContentUnavailableView(
        "No photo yet",
        systemImage: "photo.on.rectangle",
        description: Text("Choose a photo from your library to get started.")
      )
    } else {
      #if os(macOS)
        ScrollViewReader { proxy in
          grid
            .background { keyActions }
            .onChange(of: markedID) { _, id in
              if let id { proxy.scrollTo(id) }
            }
        }
        .onGeometryChange(for: Int.self) { proxy in
          // As many columns as the adaptive grid item makes.
          max(1, Int((proxy.size.width + Self.spacing) / (Self.minimumWidth + Self.spacing)))
        } action: {
          columnCount = $0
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
        columns: [GridItem(.adaptive(minimum: Self.minimumWidth), spacing: Self.spacing)],
        spacing: Self.spacing
      ) {
        ForEach(library.photos) { photo in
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
    private var keyActions: some View {
      Group {
        KeyAction(.leftArrow) { move(by: -1) }
        KeyAction(.rightArrow) { move(by: 1) }
        KeyAction(.upArrow) { move(by: -columnCount) }
        KeyAction(.downArrow) { move(by: columnCount) }
        KeyAction(.return) {
          if let markedID { library.select(markedID) }
        }
      }
      // The grid stays alive below an open photo.
      .disabled(library.selectedID != nil)
    }

    private func move(by offset: Int) {
      let index = library.photos.firstIndex { $0.id == markedID }
      let target = Self.index(
        movingFrom: index, by: offset, count: library.photos.count, columns: columnCount)
      markedID = library.photos[target].id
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
