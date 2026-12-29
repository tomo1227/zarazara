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

  /// As many columns as an adaptive grid item makes.
  func columnCount(width: CGFloat, spacing: CGFloat) -> Int {
    max(1, Int((width + spacing) / (minimumWidth + spacing)))
  }
}

/// Chooses the size of the photos in the grid and which ones it shows.
struct GridOptionsMenu: View {
  static let hidesDenoisedKey = "gridHidesDenoised"

  @AppStorage(GridTileSize.storageKey) private var tileSize = GridTileSize.medium
  @AppStorage(Self.hidesDenoisedKey) private var hidesDenoised = false

  var body: some View {
    Menu("View options", systemImage: "square.grid.2x2") {
      Picker("Photo size", selection: $tileSize) {
        ForEach(GridTileSize.allCases) { size in
          Text(size.title).tag(size)
        }
      }
      .pickerStyle(.inline)
      Toggle("Hide denoised photos", isOn: $hidesDenoised)
    }
  }
}
