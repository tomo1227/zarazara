import SwiftUI

@main
struct ZaraZaraApp: App {
  @State private var library = PhotoLibrary(store: .app)
  @State private var tuning = TuningModel()

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environment(library)
        .environment(library.processor)
        .environment(tuning)
        .task { await library.restore() }
        #if os(macOS)
          .frame(minWidth: 760, minHeight: 480)
        #endif
    }
    #if os(macOS)
      .defaultSize(width: 1200, height: 800)
    #endif
  }
}
