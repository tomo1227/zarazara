import SwiftUI

/// A slider from 0 to 1 between its value and its maximum. Double-tapping the
/// thumb restores the default value.
struct ResettableSlider: View {
  let title: LocalizedStringResource
  @Binding var value: Double
  let defaultValue: Double
  let step: Double

  @State private var width: CGFloat = 0

  var body: some View {
    HStack(spacing: 8) {
      Text(value, format: .number.precision(.fractionLength(2)))
        .monospacedDigit()
        .accessibilityHidden(true)
      slider
      Text("1")
        .accessibilityHidden(true)
    }
  }

  private var slider: some View {
    Slider(value: $value, in: 0...1, step: step) { Text(title) }
      .labelsHidden()
      .onGeometryChange(for: CGFloat.self) { proxy in
        proxy.size.width
      } action: {
        width = $0
      }
      #if os(macOS)
        .background {
          DoubleClickReader(accepts: isOnThumb) { value = defaultValue }
        }
      #else
        .simultaneousGesture(
          SpatialTapGesture(count: 2).onEnded { tap in
            if isOnThumb(tap.location.x) { value = defaultValue }
          })
      #endif
  }

  private func isOnThumb(_ x: CGFloat) -> Bool {
    SliderThumb.contains(x, value: value, width: width)
  }
}

/// Where the thumb of a slider from 0 to 1 is.
enum SliderThumb {
  #if os(macOS)
    private static let radius: CGFloat = 10
    private static let reach: CGFloat = 14
  #else
    private static let radius: CGFloat = 16
    private static let reach: CGFloat = 26
  #endif

  /// The thumb stays inside the track, so its center stops short of the ends.
  static func center(value: Double, width: CGFloat) -> CGFloat {
    radius + value * max(0, width - 2 * radius)
  }

  static func contains(_ x: CGFloat, value: Double, width: CGFloat) -> Bool {
    abs(x - center(value: value, width: width)) <= reach
  }
}

#if os(macOS)
  /// Reports double-clicks that start on an accepted spot. The slider tracks
  /// the mouse itself, so SwiftUI gestures on it are not reliable.
  struct DoubleClickReader: NSViewRepresentable {
    /// Whether a click at this horizontal position counts.
    let accepts: (CGFloat) -> Bool
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> DoubleClickReaderView { DoubleClickReaderView() }

    func updateNSView(_ view: DoubleClickReaderView, context: Context) {
      view.accepts = accepts
      view.onDoubleClick = onDoubleClick
    }
  }

  final class DoubleClickReaderView: NSView {
    var accepts: (CGFloat) -> Bool = { _ in false }
    var onDoubleClick: () -> Void = {}
    /// A first click beside the thumb moves the thumb below the pointer, and
    /// the second one must not count then.
    private var isArmed = false
    private var monitor: Any?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
        self?.uses(event) == true ? nil : event
      }
    }

    private func uses(_ event: NSEvent) -> Bool {
      let point = convert(event.locationInWindow, from: nil)
      let isHit = event.window === window && bounds.contains(point) && accepts(point.x)
      if event.clickCount == 2, isArmed, isHit {
        isArmed = false
        onDoubleClick()
        return true
      }
      isArmed = event.clickCount == 1 && isHit
      return false
    }
  }
#endif
