import SwiftUI

/// The top screen: nothing but the opened photos.
struct PhotoGrid: View {
  @Environment(PhotoLibrary.self) private var library
  /// The photos chosen in selection mode.
  @Binding var selection: Set<LibraryPhoto.ID>
  let isSelecting: Bool
  @AppStorage(GridTileSize.storageKey) private var tileSize = GridTileSize.medium
  @AppStorage(GridOptionsMenu.showsNamesKey) private var showsNames = false
  @AppStorage(GridOptionsMenu.showsExifKey) private var showsExif = false
  private let filter = StoredPhotoFilter()
  private static let spacing: CGFloat = 2
  /// The size when the current pinch began.
  @State private var pinchStart: GridTileSize?
  /// Keeps the same photos on screen while their size changes.
  @State private var centeredID: LibraryPhoto.ID?
  @State private var width: CGFloat = 0
  @State private var drag: DragSelection?
  #if os(macOS)
    /// The photo marked with the arrow keys, once they are used.
    @State private var markedID: LibraryPhoto.ID?
  #endif

  private var visiblePhotos: [LibraryPhoto] {
    library.photos(matching: filter.value)
  }

  var body: some View {
    if library.photos.isEmpty {
      ContentUnavailableView(
        "No photo yet",
        systemImage: "photo.on.rectangle",
        description: Text("Choose photos or drop them here to get started.")
      )
    } else if visiblePhotos.isEmpty {
      ContentUnavailableView {
        Label("No matching photos", systemImage: "line.3.horizontal.decrease.circle")
      } description: {
        Text("The filter hides all photos.")
      } actions: {
        Button("Clear filter") { filter.value = PhotoFilter() }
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
          PhotoTile(
            photo: photo, showsName: showsNames, showsExif: showsExif,
            captionFont: tileSize.captionFont, isSelecting: isSelecting,
            isChecked: selection.contains(photo.id)
          ) {
            toggle(photo.id)
          }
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
      .scrollTargetLayout()
      .onGeometryChange(for: CGFloat.self) { proxy in
        proxy.size.width
      } action: {
        width = $0
      }
      #if os(iOS)
        .gesture(
          SidewaysDrag(isEnabled: isSelecting) {
            dragSelect(from: $0, to: $1)
          } onEnd: {
            drag = nil
          })
      #else
        // Before the photos, which would be toggled when the button is released.
        .highPriorityGesture(
          DragGesture(minimumDistance: 5)
            .onChanged { dragSelect(from: $0.startLocation, to: $0.location) }
            .onEnded { _ in drag = nil },
          isEnabled: isSelecting)
      #endif
    }
    .scrollPosition(id: $centeredID, anchor: .center)
    #if os(iOS)
      // Before the photos, which would open when the fingers are lifted.
      .highPriorityGesture(pinch)
      .gesture(TwoFingerTap { toggleInfo() })
    #else
      // A pinch on the trackpad presses nothing. With priority, it would hold
      // back a drag of the mouse until the button is released.
      .simultaneousGesture(pinch)
    #endif
  }

  private var pinch: some Gesture {
    MagnifyGesture()
      .onChanged { value in
        let start = pinchStart ?? tileSize
        pinchStart = start
        let size = start.magnified(by: value.magnification)
        if size != tileSize { withAnimation(.snappy) { tileSize = size } }
      }
      .onEnded { _ in pinchStart = nil }
  }

  private var columnCount: Int {
    tileSize.columnCount(width: width, spacing: Self.spacing)
  }

  private func dragSelect(from start: CGPoint, to location: CGPoint) {
    let ids = visiblePhotos.map(\.id)
    func index(at point: CGPoint) -> Int {
      DragSelection.index(
        at: point, width: width, columns: columnCount, spacing: Self.spacing, count: ids.count)
    }
    let drag = drag ?? DragSelection(from: index(at: start), in: ids, selection: selection)
    self.drag = drag
    let dragged = drag.selection(to: index(at: location), in: ids)
    if dragged != selection { selection = dragged }
  }

  private func toggle(_ id: LibraryPhoto.ID) {
    if selection.contains(id) {
      selection.remove(id)
    } else {
      selection.insert(id)
    }
  }

  /// Hides what is written on the photos, or shows all of it.
  private func toggleInfo() {
    let isShown = showsNames || showsExif
    showsNames = !isShown
    showsExif = !isShown
  }

  #if os(macOS)
    private var keyActions: some View {
      Group {
        KeyAction(.leftArrow) { move(by: -1) }
        KeyAction(.rightArrow) { move(by: 1) }
        KeyAction(.upArrow) { move(by: -columnCount) }
        KeyAction(.downArrow) { move(by: columnCount) }
        KeyAction("i") { toggleInfo() }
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

#if os(iOS)
  /// A tap with two fingers. It cancels the touches of what is below.
  private struct TwoFingerTap: UIGestureRecognizerRepresentable {
    let action: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UITapGestureRecognizer {
      let recognizer = UITapGestureRecognizer()
      recognizer.numberOfTouchesRequired = 2
      return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UITapGestureRecognizer, context: Context) {
      action()
    }
  }
#endif
