import SwiftUI

@main
struct ZaraZaraApp: App {
  @State private var library = PhotoLibrary(store: .app)
  @State private var tuning = TuningModel()
  @State private var pro = ProStore()
  @State private var launch = LaunchState()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      ContentView()
        .overlay { LaunchOverlay() }
        .environment(launch)
        .environment(library)
        .environment(library.processor)
        .environment(tuning)
        .environment(pro)
        .task { await library.restore() }
        .task { await pro.observeTransactions() }
        .onChange(of: scenePhase) { _, phase in
          if phase == .active { Task { await pro.refresh() } }
        }
        #if os(macOS)
          .frame(minWidth: 760, minHeight: 480)
          // For apps such as Lightroom that open a photo here to edit it.
          .onOpenURL { url in
            guard url.isFileURL else { return }
            Task { await library.open(url) }
          }
          // In the window that is there, instead of a new one.
          .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        #endif
    }
    #if os(macOS)
      .defaultSize(width: 1200, height: 800)
      .commands { ManualCommands() }
    #endif
    #if os(macOS)
      Window("ZaraZara Manual", id: ManualView.windowID) {
        ManualView()
      }
      .defaultSize(width: 720, height: 800)
      .restorationBehavior(.disabled)
      // Photos from other apps belong in the main window.
      .handlesExternalEvents(matching: [])
    #endif
  }
}
