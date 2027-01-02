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
        Button("Remove", systemImage: "trash", role: .destructive, action: onRemove)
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
        Button("Denoise", systemImage: "wand.and.stars", action: onDenoise)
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
}
