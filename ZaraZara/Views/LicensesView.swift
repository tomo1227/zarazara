import SwiftUI

/// The third-party notices bundled with the app: the model weights, the Rust
/// libraries linked into the engine, and their license texts.
struct LicensesView: View {
  @Environment(\.dismiss) private var dismiss

  private static let notices: String = {
    guard
      let url = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else {
      return String(localized: "The license notices could not be loaded.")
    }
    return text
  }()

  var body: some View {
    NavigationStack {
      ScrollView {
        Text(verbatim: Self.notices)
          .font(.system(.footnote, design: .monospaced))
          .frame(maxWidth: .infinity, alignment: .leading)
          .textSelection(.enabled)
          .padding()
      }
      .navigationTitle("Licenses")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    #if os(macOS)
      .frame(minWidth: 560, minHeight: 480)
    #endif
  }
}
