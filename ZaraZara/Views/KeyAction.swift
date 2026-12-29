#if os(macOS)
  import SwiftUI

  /// Runs an action on a key press without a visible control. Put it in the
  /// background of the view it belongs to.
  struct KeyAction: View {
    let key: KeyEquivalent
    let action: () -> Void

    init(_ key: KeyEquivalent, action: @escaping () -> Void) {
      self.key = key
      self.action = action
    }

    var body: some View {
      Button(action: action) { Text(verbatim: "") }
        .keyboardShortcut(key, modifiers: [])
        .opacity(0)
        .accessibilityHidden(true)
    }
  }
#endif
