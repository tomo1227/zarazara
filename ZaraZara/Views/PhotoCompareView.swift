import SwiftUI

/// The photo next to the side panel in wide windows, above it otherwise.
struct PhotoCompareView: View {
  @Environment(PhotoProcessor.self) private var processor
  @Binding var comparison: ComparisonState
  var isPanelFocused: FocusState<Bool>.Binding

  var body: some View {
    GeometryReader { proxy in
      let isWide = proxy.size.width >= 640 && proxy.size.width > proxy.size.height
      let layout =
        isWide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
      layout {
        VStack(spacing: 0) {
          canvas
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(isWide ? 12 : 0)
            // Sets the edges of white or black photos off from the window.
            .background(.quaternary.opacity(0.5))
          Divider()
          PhotoStrip()
        }
        Divider()
        SidePanel(comparison: $comparison)
          .focused(isPanelFocused)
          .frame(
            width: isWide ? 320 : nil,
            height: isWide ? nil : min(360, proxy.size.height * 0.45))
      }
    }
  }

  @ViewBuilder private var canvas: some View {
    if case .failed(let message) = processor.phase {
      ContentUnavailableView {
        Label(message, systemImage: "exclamationmark.triangle")
      } actions: {
        // Without a decoded photo there is nothing to return to.
        if processor.original != nil {
          Button("Dismiss") { processor.dismissError() }
        }
      }
    } else if processor.phase == .loading, processor.previewImage == nil {
      ProgressView("Loading photo…")
    } else {
      CompareCanvas(state: $comparison)
        .overlay { progress }
    }
  }

  @ViewBuilder private var progress: some View {
    if processor.phase == .loading {
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
        Text("Loading photo…")
          .font(.callout)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(.regularMaterial, in: Capsule())
      .frame(maxHeight: .infinity, alignment: .bottom)
      .padding(.bottom, 12)
    } else if case .processing(let algorithm) = processor.phase {
      VStack(spacing: 12) {
        ProgressView(value: processor.progress)
          .frame(width: 200)
        Text("Denoising with \(algorithm.title)… \(Int((processor.progress * 100).rounded()))%")
          .font(.callout)
          .monospacedDigit()
      }
      .padding()
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
  }
}
