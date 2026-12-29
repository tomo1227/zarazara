import SwiftUI

/// The panel beside the photo: the denoising settings, or the photo's info.
struct SidePanel: View {
  private enum Tab: Hashable {
    case settings
    case info
  }

  @Binding var comparison: ComparisonState
  @State private var tab = Tab.settings

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Picker("Panel", selection: $tab) {
          Text("Settings").tag(Tab.settings)
          Text("Info").tag(Tab.info)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #if os(macOS)
          .help("Switch between settings and info (I key)")
        #endif
        resetZoomButton
      }
      .padding(.horizontal)
      .padding(.vertical, 10)
      switch tab {
      case .settings: TuningPanel()
      case .info: InfoPanel(baseline: $comparison.baseline)
      }
    }
    #if os(macOS)
      .background {
        Button("Info") { tab = tab == .info ? .settings : .info }
        .keyboardShortcut("i", modifiers: [])
        .opacity(0)
        .accessibilityHidden(true)
      }
    #endif
  }

  /// Keeps its space while hidden.
  private var resetZoomButton: some View {
    Button {
      withAnimation(.snappy) { comparison.zoom = PhotoZoom() }
    } label: {
      HStack(spacing: 4) {
        Text("\(Double(comparison.zoom.scale), specifier: "%.1f")×")
          .monospacedDigit()
        Image(systemName: "arrow.down.right.and.arrow.up.left")
          .imageScale(.small)
      }
      .font(.subheadline.weight(.medium))
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(.quaternary, in: Capsule())
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .fixedSize()
    .accessibilityLabel("Reset zoom")
    .help("Reset zoom")
    // While disabled, Space keeps operating the focused control.
    .keyboardShortcut(.space, modifiers: [])
    .disabled(!comparison.zoom.isActive)
    .opacity(comparison.zoom.isActive ? 1 : 0)
    .accessibilityHidden(!comparison.zoom.isActive)
  }
}
