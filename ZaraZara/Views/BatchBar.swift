import SwiftUI

/// The progress of denoising all photos, below the grid.
struct BatchBar: View {
  @Environment(PhotoLibrary.self) private var library
  let batch: PhotoLibrary.Batch

  var body: some View {
    HStack(spacing: 12) {
      ProgressView(value: Double(batch.finished), total: Double(batch.total)) {
        Text("Denoised \(batch.finished) of \(batch.total)")
          .font(.callout)
          .monospacedDigit()
      }
      Button(batch.isStopping ? "Stopping…" : "Stop") { library.stopBatch() }
        .disabled(batch.isStopping)
        .help("Stops after the current photo")
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
    .background(.bar)
    #if os(iOS)
      // A locked device would suspend the run.
      .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
      .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    #endif
  }
}
