import SwiftUI

/// How large the photos in the grid are.
enum GridTileSize: String, CaseIterable, Identifiable {
  case small
  case medium
  case large

  static let storageKey = "gridTileSize"

  var id: Self { self }

  var title: LocalizedStringKey {
    switch self {
    case .small: "Small"
    case .medium: "Medium"
    case .large: "Large"
    }
  }

  /// The grid fits as many columns of at least this width as it can.
  var minimumWidth: CGFloat {
    #if os(macOS)
      switch self {
      case .small: 90
      case .medium: 180
      case .large: 280
      }
    #else
      switch self {
      case .small: 70
      case .medium: 110
      case .large: 170
      }
    #endif
  }

  /// What is written on the photos. Text styles are smaller on the Mac, where
  /// larger photos leave room for larger text.
  var captionFont: Font {
    #if os(macOS)
      switch self {
      case .small: .subheadline
      case .medium: .callout
      case .large: .body
      }
    #else
      .caption2
    #endif
  }

  /// The size to show when a pinch scales photos of this size.
  func magnified(by magnification: CGFloat) -> GridTileSize {
    let width = minimumWidth * max(magnification, 0.01)
    // Compares ratios, so that both directions take the same effort.
    return Self.allCases.min {
      abs(log(width / $0.minimumWidth)) < abs(log(width / $1.minimumWidth))
    } ?? self
  }

  /// As many columns as an adaptive grid item makes.
  func columnCount(width: CGFloat, spacing: CGFloat) -> Int {
    max(1, Int((width + spacing) / (minimumWidth + spacing)))
  }
}

/// Chooses the size of the photos in the grid and what is written on them.
struct GridOptionsMenu: View {
  static let showsNamesKey = "gridShowsNames"
  static let showsExifKey = "gridShowsExif"

  @AppStorage(GridTileSize.storageKey) private var tileSize = GridTileSize.medium
  @AppStorage(Self.showsNamesKey) private var showsNames = false
  @AppStorage(Self.showsExifKey) private var showsExif = false

  var body: some View {
    Menu("View options", systemImage: "square.grid.2x2") {
      Picker("Photo size", selection: $tileSize) {
        ForEach(GridTileSize.allCases) { size in
          Text(size.title).tag(size)
        }
      }
      .pickerStyle(.inline)
      Section("Show on photos") {
        Toggle("File name", isOn: $showsNames)
        Toggle("Shooting info", isOn: $showsExif)
      }
    }
  }
}
