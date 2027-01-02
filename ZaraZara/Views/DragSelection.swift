import SwiftUI

/// Chooses all photos between the one where a drag began and the one below
/// the finger or the mouse. Going back restores the photos that were passed.
struct DragSelection {
  private let anchor: Int
  private let base: Set<LibraryPhoto.ID>
  /// A drag that begins on a chosen photo takes photos out instead.
  private let isRemoving: Bool

  init(from anchor: Int, in ids: [LibraryPhoto.ID], selection: Set<LibraryPhoto.ID>) {
    self.anchor = anchor
    base = selection
    isRemoving = ids.indices.contains(anchor) && selection.contains(ids[anchor])
  }

  func selection(to index: Int, in ids: [LibraryPhoto.ID]) -> Set<LibraryPhoto.ID> {
    // Photos may have been removed since the drag began.
    let range = (min(anchor, index)...max(anchor, index)).clamped(to: 0...max(ids.count - 1, 0))
    let passed = ids.isEmpty ? [] : ids[range]
    return isRemoving ? base.subtracting(passed) : base.union(passed)
  }

  /// The photo at a point in a grid of square tiles, or the closest one.
  /// Calculated, as the grid only makes the tiles that are on screen.
  static func index(
    at point: CGPoint, width: CGFloat, columns: Int, spacing: CGFloat, count: Int
  ) -> Int {
    let step = (width + spacing) / CGFloat(columns)
    guard step > 0, count > 0 else { return 0 }
    let column = min(max(Int(point.x / step), 0), columns - 1)
    let row = max(Int(point.y / step), 0)
    return min(row * columns + column, count - 1)
  }
}

#if os(iOS)
  /// A drag with one finger that sets out sideways. Others scroll the grid.
  struct SidewaysDrag: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChange: (_ start: CGPoint, _ location: CGPoint) -> Void
    let onEnd: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
      let recognizer = UIPanGestureRecognizer()
      recognizer.maximumNumberOfTouches = 1
      recognizer.delegate = context.coordinator
      recognizer.isEnabled = isEnabled
      return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
      recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
      switch recognizer.state {
      case .began, .changed:
        let location = context.converter.localLocation
        // The finger has already moved a little when the drag is recognized.
        let moved = context.converter.localTranslation ?? .zero
        onChange(CGPoint(x: location.x - moved.x, y: location.y - moved.y), location)
      default:
        onEnd()
      }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
      func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: pan.view)
        return abs(velocity.x) > abs(velocity.y)
      }

      /// Scrolling waits until the drag turns out not to go sideways.
      func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
      ) -> Bool {
        other is UIPanGestureRecognizer && other.view is UIScrollView
      }
    }
  }
#endif
