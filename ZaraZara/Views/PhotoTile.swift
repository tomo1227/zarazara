import SwiftUI

/// A photo's thumbnail filling the space it is given, as a button.
struct PhotoTile: View {
  @Environment(PhotoLibrary.self) private var library
  let photo: LibraryPhoto

  var body: some View {
    Button {
      library.select(photo.id)
    } label: {
      Color.secondary.opacity(0.2)
        .overlay {
          if let thumbnail = photo.thumbnail {
            Image(decorative: thumbnail, scale: 1)
              .resizable()
              .scaledToFill()
          }
        }
        .overlay(alignment: .bottomTrailing) { status.padding(4) }
        .clipped()
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .contextMenu {
      Button("Remove", systemImage: "trash", role: .destructive) {
        library.remove(photo.id)
      }
    }
    .help(photo.name)
    .accessibilityLabel(photo.name)
    .accessibilityValue(photo.isDenoised ? Text("Denoised photo") : Text(verbatim: ""))
  }

  @ViewBuilder private var status: some View {
    if photo.processor.isProcessing {
      ProgressView()
        .controlSize(.mini)
        .padding(2)
        .background(.regularMaterial, in: Circle())
    } else if photo.isDenoised {
      Image(systemName: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(.white, Color.accentColor)
    }
  }
}
