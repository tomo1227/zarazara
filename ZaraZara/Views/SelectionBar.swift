import SwiftUI

/// The actions on the chosen photos, floating over the grid.
struct SelectionBar: View {
  let count: Int
  let canDenoise: Bool
  let onDenoise: () -> Void
  let onRemove: () -> Void

  var body: some View {
    GlassEffectContainer {
      HStack {
        Button(role: .destructive, action: onRemove) {
          icon("Remove", systemImage: "trash", color: count == 0 ? .secondary.opacity(0.5) : .red)
        }
        .disabled(count == 0)
        .help("Removes the chosen photos from ZaraZara")
        Spacer()
        Text("\(count) selected")
          .font(.subheadline.weight(.semibold))
          .monospacedDigit()
          .contentTransition(.numericText(value: Double(count)))
          .animation(.snappy, value: count)
          .padding(.horizontal, 16)
          .padding(.vertical, 10)
          .glassEffect()
        Spacer()
        Button(action: onDenoise) {
          icon(
            "Denoise", systemImage: "wand.and.stars",
            color: canDenoise ? .primary : .secondary.opacity(0.5))
        }
        .disabled(!canDenoise)
        .help("Denoises the chosen photos")
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.glass)
      .buttonBorderShape(.circle)
      .controlSize(.large)
    }
    .frame(maxWidth: 420)
    .padding(.horizontal, 20)
    .padding(.vertical, 8)
  }

  private func icon(_ title: LocalizedStringKey, systemImage: String, color: Color) -> some View {
    Label(title, systemImage: systemImage)
      .foregroundStyle(color)
      #if os(macOS)
        // Large controls are much smaller on the Mac than on the iPhone.
        .font(.title2.weight(.medium))
        .frame(width: 36, height: 36)
      #endif
  }
}
