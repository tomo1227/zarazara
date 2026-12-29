#if os(macOS)
  import SwiftUI

  /// Detects Option pressed and released on its own, so that shortcuts and
  /// Option-clicks do not count.
  struct OptionKeyTap {
    private var held: NSEvent.ModifierFlags = []
    private var isArmed = false

    /// Returns whether the change completed a tap.
    mutating func modifiersChanged(to flags: NSEvent.ModifierFlags) -> Bool {
      let flags = flags.intersection([.option, .command, .control, .shift])
      defer { held = flags }
      if flags.isEmpty {
        defer { isArmed = false }
        return isArmed
      }
      isArmed = flags == .option && held.isEmpty
      return false
    }

    /// Another key or a click used Option as a modifier.
    mutating func interrupt() {
      isArmed = false
    }
  }

  /// Calls `onTap` when Option is tapped while the view's window is key.
  struct OptionKeyReader: NSViewRepresentable {
    let onTap: () -> Void

    func makeNSView(context: Context) -> OptionKeyReaderView { OptionKeyReaderView() }

    func updateNSView(_ view: OptionKeyReaderView, context: Context) {
      view.onTap = onTap
    }
  }

  final class OptionKeyReaderView: NSView {
    var onTap: () -> Void = {}
    private var tap = OptionKeyTap()
    private var monitor: Any?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
      guard window != nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(
        matching: [
          .flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
      ) { [weak self] event in
        self?.observe(event)
        return event
      }
    }

    private func observe(_ event: NSEvent) {
      if window?.isKeyWindow != true { tap.interrupt() }
      if event.type == .flagsChanged {
        if tap.modifiersChanged(to: event.modifierFlags) { onTap() }
      } else {
        tap.interrupt()
      }
    }
  }
#endif
