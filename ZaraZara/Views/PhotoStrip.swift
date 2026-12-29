import SwiftUI

/// Thumbnails below the photo, for switching without going back to the grid.
struct PhotoStrip: View {
  @Environment(PhotoLibrary.self) private var library

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        LazyHStack(spacing: 8) {
          ForEach(library.photos) { photo in
            let isSelected = photo.id == library.selectedID
            PhotoTile(photo: photo)
              .frame(width: 72, height: 52)
              .clipShape(RoundedRectangle(cornerRadius: 6))
              .overlay {
                RoundedRectangle(cornerRadius: 6)
                  .strokeBorder(Color.accentColor, lineWidth: isSelected ? 3 : 0)
                  .allowsHitTesting(false)
              }
              .accessibilityAddTraits(isSelected ? .isSelected : [])
          }
        }
        .padding(.horizontal, 12)
      }
      .scrollIndicators(.hidden)
      .frame(height: 68)
      .onChange(of: library.selectedID, initial: true) { _, id in
        if let id { proxy.scrollTo(id) }
      }
    }
    .background(.bar)
  }
}
