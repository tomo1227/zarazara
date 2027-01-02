import SwiftUI

/// A photo's thumbnail filling the space it is given, as a button.
struct PhotoTile: View {
  @Environment(PhotoLibrary.self) private var library
  let photo: LibraryPhoto
  var showsName = false
  var showsExif = false
  var captionFont = Font.caption2
  /// In selection mode a tap toggles the photo instead of opening it.
  var isSelecting = false
  var isChecked = false
  var onToggle: () -> Void = {}

  var body: some View {
    Button {
      if isSelecting { onToggle() } else { library.select(photo.id) }
    } label: {
      Color.secondary.opacity(0.2)
        .overlay {
          if let thumbnail = photo.thumbnail {
            Image(decorative: thumbnail, scale: 1)
              .resizable()
              .scaledToFill()
          }
        }
        .overlay(alignment: .bottom) { caption }
        // The caption may need the whole width and most of the height.
        .overlay(alignment: showsName || showsExif ? .topTrailing : .bottomTrailing) {
          status.padding(4)
        }
        .overlay { Color.white.opacity(isChecked ? 0.35 : 0) }
        .overlay(alignment: .topLeading) { check }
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
    .accessibilityAddTraits(isChecked ? .isSelected : [])
  }

  @ViewBuilder private var check: some View {
    if isSelecting {
      Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
        .font(.title2)
        .symbolRenderingMode(.palette)
        .foregroundStyle(.white, Color.accentColor)
        .shadow(color: .black.opacity(0.4), radius: 2)
        .padding(8)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder private var caption: some View {
    let exif = showsExif ? photo.exif?.texts ?? [] : []
    if showsName || !exif.isEmpty {
      VStack(alignment: .leading, spacing: 1) {
        if showsName {
          // A slightly smaller name reads better than one broken in the middle.
          ViewThatFits(in: .horizontal) {
            Text(verbatim: photo.name)
            Text(verbatim: photo.name).font(.system(size: 9))
            Text(verbatim: photo.name).font(.system(size: 9))
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        if !exif.isEmpty {
          Text(verbatim: exif.map(Self.unbreakable).joined(separator: "  "))
            .monospacedDigit()
            .minimumScaleFactor(0.7)
        }
      }
      .font(captionFont)
      .foregroundStyle(.white.opacity(0.85))
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 5)
      .padding(.vertical, 3)
      .background(.black.opacity(0.5))
      .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
  }

  /// Lines break between the values, not at the space or slash in one.
  private static func unbreakable(_ text: String) -> String {
    text.replacing(" ", with: "\u{A0}").replacing("/", with: "/\u{2060}")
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
