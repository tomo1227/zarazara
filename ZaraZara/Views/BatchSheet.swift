import SwiftUI

/// The photos that the user asked to denoise together.
struct BatchRequest: Identifiable {
  let id = UUID()
  let photoIDs: Set<LibraryPhoto.ID>
}

/// Chooses the algorithm and its settings before several photos are denoised.
struct BatchSheet: View {
  let request: BatchRequest
  @Environment(PhotoLibrary.self) private var library
  @Environment(TuningModel.self) private var tuning
  @Environment(\.dismiss) private var dismiss
  @State private var isRedoing = false

  private var photos: [LibraryPhoto] {
    library.photos.filter { request.photoIDs.contains($0.id) }
  }

  /// RAW algorithms would only report an error for the other photos.
  private var usablePhotos: [LibraryPhoto] {
    photos.filter { $0.isRAW || !tuning.value.algorithm.needsRAW }
  }

  private var targetIDs: Set<LibraryPhoto.ID> {
    Set(usablePhotos.filter { isRedoing || !$0.isDenoised }.map(\.id))
  }

  var body: some View {
    NavigationStack {
      TuningPanel(offersRAW: photos.contains(where: \.isRAW))
        .safeAreaInset(edge: .bottom, spacing: 0) { summary }
        .navigationTitle("Denoise photos")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Denoise", action: start)
              .disabled(!library.canDenoise(in: targetIDs, redoing: isRedoing))
          }
        }
    }
    #if os(macOS)
      .frame(width: 460, height: 560)
    #endif
  }

  private var summary: some View {
    VStack(alignment: .leading, spacing: 8) {
      if photos.contains(where: \.isDenoised) {
        Toggle("Denoise again photos that already have a result", isOn: $isRedoing)
      }
      Text("Photos to denoise: \(targetIDs.count)")
        .monospacedDigit()
      if usablePhotos.count < photos.count {
        Text("This algorithm skips photos that are not RAW files.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .font(.callout)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
    .padding(.vertical, 12)
    .background(.bar)
  }

  private func start() {
    let ids = targetIDs
    let isRedoing = isRedoing
    Task { await library.processBatch(with: tuning.value, in: ids, redoing: isRedoing) }
    dismiss()
  }
}
