import SwiftUI

/// Writes a denoised photo to a temporary file and opens the system's share
/// menu with it.
@MainActor
@Observable
final class PhotoSharer {
  private(set) var isPreparing = false
  /// The file to open the share menu with.
  fileprivate var file: URL?
  fileprivate var failure: String?

  func share(_ photo: PhotoExport, name: String, allowedBy pro: ProStore) {
    guard !isPreparing, pro.unlockExport() else { return }
    isPreparing = true
    Task {
      defer { isPreparing = false }
      do {
        file = try await Self.write(photo, name: name)
      } catch {
        failure = error.localizedDescription
      }
    }
  }

  @concurrent
  private nonisolated static func write(_ photo: PhotoExport, name: String) async throws -> URL {
    let data = try await photo.encoded()
    // A folder of its own, so that the file can keep the name of the photo.
    let folder = URL.temporaryDirectory.appending(component: "Share-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(component: "\(name).\(photo.format.fileExtension)")
    try data.write(to: file)
    return file
  }
}

struct ShareButton: View {
  let isPreparing: Bool
  let onShare: () -> Void

  var body: some View {
    Button(action: onShare) {
      if isPreparing {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Preparing export…")
      } else {
        Label("Share", systemImage: "square.and.arrow.up")
      }
    }
    .help("Share")
  }
}

extension View {
  /// Opens the share menu of ``PhotoSharer`` at the top trailing corner, below
  /// the toolbar button.
  func photoSharing(_ sharer: PhotoSharer) -> some View {
    modifier(PhotoSharing(sharer: sharer))
  }
}

private struct PhotoSharing: ViewModifier {
  let sharer: PhotoSharer
  @Environment(ProStore.self) private var pro

  func body(content: Content) -> some View {
    content
      .background(alignment: .topTrailing) {
        ShareAnchor(
          file: sharer.file, onOpen: { sharer.file = nil }, onShare: { pro.recordExport() }
        )
        .frame(width: 44, height: 1)
        .accessibilityHidden(true)
      }
      .alert(
        "The photo could not be shared.",
        isPresented: Binding(
          get: { sharer.failure != nil }, set: { if !$0 { sharer.failure = nil } }),
        presenting: sharer.failure
      ) { _ in
      } message: {
        Text($0)
      }
  }
}

// ShareLink would need the file before it is pressed.
#if os(iOS)
  private struct ShareAnchor: UIViewRepresentable {
    let file: URL?
    let onOpen: () -> Void
    let onShare: () -> Void

    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.isUserInteractionEnabled = false
      return view
    }

    func updateUIView(_ view: UIView, context: Context) {
      guard let file else { return }
      // Views must not be presented, nor state changed, during an update.
      Task {
        onOpen()
        guard var presenter = view.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        let menu = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        menu.completionWithItemsHandler = { _, isCompleted, _, _ in
          if isCompleted { onShare() }
        }
        menu.popoverPresentationController?.sourceView = view
        menu.popoverPresentationController?.sourceRect = view.bounds
        presenter.present(menu, animated: true)
      }
    }
  }
#else
  private struct ShareAnchor: NSViewRepresentable {
    let file: URL?
    let onOpen: () -> Void
    let onShare: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
      guard let file else { return }
      let coordinator = context.coordinator
      coordinator.onShare = onShare
      // Menus must not be opened, nor state changed, during an update.
      Task {
        onOpen()
        guard view.window != nil else { return }
        let picker = NSSharingServicePicker(items: [file])
        picker.delegate = coordinator
        coordinator.picker = picker
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
      }
    }

    @MainActor
    final class Coordinator: NSObject, @MainActor NSSharingServicePickerDelegate {
      var onShare: () -> Void = {}
      var picker: NSSharingServicePicker?

      func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?
      ) {
        if service != nil { onShare() }
        picker = nil
      }
    }
  }
#endif
