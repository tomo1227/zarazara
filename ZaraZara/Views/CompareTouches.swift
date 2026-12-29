import SwiftUI

/// Turns touches on the comparison into divider and zoom changes: one finger
/// moves the divider, two fingers move and scale the photo.
struct CompareTouches {
  /// Movement after which a lone finger is certainly dragging the divider.
  private static let dragThreshold: CGFloat = 10

  /// The first finger's landing point and the divider position before it.
  private var landing: (point: CGPoint, split: Double)?
  private var isDragging = false
  private var isTransforming = false
  private var lastPair: (CGPoint, CGPoint)?

  mutating func update(
    _ points: [CGPoint], in size: CGSize, split: inout Double, zoom: inout PhotoZoom
  ) {
    if points.count >= 2 {
      let pair = (points[0], points[1])
      if !isTransforming {
        isTransforming = true
        // The first finger of a pair lands early and must not move the divider.
        if let landing, !isDragging { split = landing.split }
      }
      if let lastPair { zoom = zoom.following(from: lastPair, to: pair, in: size) }
      lastPair = pair
    } else if let point = points.first {
      lastPair = nil
      // The finger left over from a pair does nothing until it is lifted.
      guard !isTransforming, size.width > 0 else { return }
      let start = landing ?? (point, split)
      landing = start
      if hypot(point.x - start.point.x, point.y - start.point.y) > Self.dragThreshold {
        isDragging = true
      }
      split = min(max(point.x / size.width, 0), 1)
    }
  }
}

#if os(iOS)
  /// Reports up to two touches in the view's coordinates; empty once lifted.
  struct TouchesGesture: UIGestureRecognizerRepresentable {
    let onChange: ([CGPoint]) -> Void

    func makeUIGestureRecognizer(context: Context) -> TouchesRecognizer {
      TouchesRecognizer()
    }

    func handleUIGestureRecognizerAction(_ recognizer: TouchesRecognizer, context: Context) {
      switch recognizer.state {
      case .began, .changed:
        onChange(
          recognizer.activeTouches.map {
            context.converter.convert(globalPoint: $0.location(in: nil))
          })
      default:
        onChange([])
      }
    }
  }

  /// Recognizes from the first touch until the last one is lifted.
  final class TouchesRecognizer: UIGestureRecognizer {
    private(set) var activeTouches: [UITouch] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      for touch in touches {
        if activeTouches.count < 2 {
          activeTouches.append(touch)
        } else {
          ignore(touch, for: event)
        }
      }
      state = state == .possible ? .began : .changed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
      state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      activeTouches.removeAll(where: touches.contains)
      state = activeTouches.isEmpty ? .ended : .changed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      activeTouches.removeAll(where: touches.contains)
      state = activeTouches.isEmpty ? .cancelled : .changed
    }

    override func reset() {
      super.reset()
      activeTouches = []
    }
  }
#else
  /// Reports two-finger trackpad scrolling over the view. It watches events
  /// instead of taking part in hit testing, so clicks still reach SwiftUI.
  struct ScrollReader: NSViewRepresentable {
    /// Returns whether the scroll was used.
    let onScroll: (CGSize) -> Bool

    func makeNSView(context: Context) -> ScrollReaderView { ScrollReaderView() }

    func updateNSView(_ view: ScrollReaderView, context: Context) {
      view.onScroll = onScroll
    }
  }

  final class ScrollReaderView: NSView {
    var onScroll: (CGSize) -> Bool = { _ in false }
    private var monitor: Any?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
        self?.uses(event) == true ? nil : event
      }
    }

    private func uses(_ event: NSEvent) -> Bool {
      guard event.window === window, bounds.contains(convert(event.locationInWindow, from: nil))
      else { return false }
      return onScroll(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
    }
  }
#endif
