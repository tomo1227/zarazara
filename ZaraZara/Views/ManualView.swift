import SwiftUI
import WebKit

/// The user manual bundled with the app, in the language of the app.
struct ManualView: View {
  static let windowID = "manual"
  static let url = Bundle.main.url(forResource: "Manual", withExtension: "html")

  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var page: WebPage?

  var body: some View {
    content
      .task {
        guard page == nil, let url = Self.url else { return }
        let page = WebPage(navigationDecider: ManualLinks { openURL($0) })
        page.load(URLRequest(url: url))
        self.page = page
      }
  }

  @ViewBuilder private var manual: some View {
    if let page {
      WebView(page)
    } else {
      Color.clear
    }
  }

  private var content: some View {
    #if os(macOS)
      manual
        .frame(minWidth: 420, minHeight: 360)
    #else
      NavigationStack {
        manual
          .ignoresSafeArea(edges: .bottom)
          .navigationTitle("Manual")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { dismiss() }
            }
          }
      }
    #endif
  }
}

/// Opens links to websites outside the app, as the manual has no way back.
struct ManualLinks: WebPage.NavigationDeciding {
  let open: @MainActor (URL) -> Void

  mutating func decidePolicy(
    for action: WebPage.NavigationAction, preferences: inout WebPage.NavigationPreferences
  ) async -> WKNavigationActionPolicy {
    guard let url = action.request.url, !url.isFileURL else { return .allow }
    open(url)
    return .cancel
  }
}

#if os(macOS)
  /// Opens the manual from the Help menu. The standard item there only reports
  /// that the app has no help book.
  struct ManualCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
      CommandGroup(replacing: .help) {
        Button("ZaraZara Manual") { openWindow(id: ManualView.windowID) }
          .keyboardShortcut("?", modifiers: .command)
      }
    }
  }
#endif
