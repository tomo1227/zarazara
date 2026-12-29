import SwiftUI

/// What the comparison shows, kept while the photo is denoised again.
struct ComparisonState: Equatable {
  enum Baseline: Hashable {
    case original
    case previousResult
  }

  var split = 0.5
  var zoom = PhotoZoom()
  var isMonochrome = false
  var baseline = Baseline.original
}

/// The photo area: the comparison, or the photo alone until it is denoised.
/// Its size never depends on the texts around it.
struct CompareCanvas: View {
  @Environment(PhotoProcessor.self) private var processor
  @Binding var state: ComparisonState

  var body: some View {
    ZStack {
      if let original = processor.comparedImage ?? processor.previewImage {
        CompareSlider(
          baseline: baseline ?? original, denoised: processor.shownResult?.image,
          split: $state.split, zoom: $state.zoom
        )
      }
    }
    .grayscale(state.isMonochrome ? 1 : 0)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  /// The previous result, if it is selected and differs from the shown one.
  private var baseline: CGImage? {
    guard state.baseline == .previousResult, processor.result != nil else { return nil }
    return processor.previousImage
  }
}

/// Zooms the photo, and compares it with the denoised one if there is one.
private struct CompareSlider: View {
  let baseline: CGImage
  let denoised: CGImage?
  @Binding var split: Double
  @Binding var zoom: PhotoZoom
  #if os(iOS)
    @State private var touches = CompareTouches()
  #else
    /// Zoom when the running pinch began.
    @State private var pinchStart: PhotoZoom?
  #endif

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        if let denoised {
          photo(denoised, size: proxy.size)
        }
        photo(baseline, size: proxy.size)
          .clipShape(HorizontalClipping(fraction: denoised == nil ? 1 : split))
        if denoised != nil {
          divider(in: proxy.size)
        }
      }
      .contentShape(Rectangle())
      #if os(iOS)
        .gesture(
          TouchesGesture { points in
            if points.isEmpty {
              touches = CompareTouches()
            } else {
              var newSplit = split
              touches.update(points, in: proxy.size, split: &newSplit, zoom: &zoom)
              if denoised != nil { split = newSplit }
            }
          }
        )
      #else
        .gesture(drag(in: proxy.size))
        .simultaneousGesture(pinch(in: proxy.size))
        .background {
          ScrollReader { translation in
            guard zoom.isActive else { return false }
            zoom = zoom.panned(by: translation, in: proxy.size)
            return true
          }
        }
      #endif
      .accessibilityElement()
      .accessibilityLabel(
        denoised == nil ? Text("Imported photo") : Text("Before and after comparison")
      )
      .accessibilityValue(
        denoised == nil ? Text(verbatim: "") : Text("Split at \(Int(split * 100)) percent")
      )
      .accessibilityAdjustableAction { direction in
        guard denoised != nil else { return }
        switch direction {
        case .increment: split = min(split + 0.05, 1)
        case .decrement: split = max(split - 0.05, 0)
        @unknown default: break
        }
      }
    }
    .aspectRatio(
      CGFloat(baseline.width) / CGFloat(baseline.height),
      contentMode: .fit
    )
    // Square corners: the edges of the photo are part of the comparison.
    .clipped()
  }

  private func photo(_ image: CGImage, size: CGSize) -> some View {
    Image(decorative: image, scale: 1)
      .resizable()
      .scaledToFit()
      .frame(width: size.width, height: size.height)
      .scaleEffect(zoom.scale)
      .offset(zoom.offset)
  }

  private func divider(in size: CGSize) -> some View {
    Rectangle()
      .fill(.white)
      .frame(width: 2)
      .shadow(radius: 1)
      // Stays fully visible at both edges.
      .position(x: min(max(size.width * split, 1), max(size.width - 1, 1)), y: size.height / 2)
  }

  #if os(macOS)
    private func drag(in size: CGSize) -> some Gesture {
      DragGesture(minimumDistance: 0)
        .onChanged { value in
          guard pinchStart == nil, denoised != nil else { return }
          split = min(max(value.location.x / size.width, 0), 1)
        }
    }

    private func pinch(in size: CGSize) -> some Gesture {
      MagnifyGesture()
        .onChanged { value in
          let start = pinchStart ?? zoom
          pinchStart = start
          zoom = start.magnified(by: value.magnification, at: value.startLocation, in: size)
        }
        .onEnded { _ in pinchStart = nil }
    }
  #endif
}

private struct HorizontalClipping: Shape {
  let fraction: Double

  func path(in rect: CGRect) -> Path {
    Path(CGRect(x: 0, y: 0, width: rect.width * fraction, height: rect.height))
  }
}
