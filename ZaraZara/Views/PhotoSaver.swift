import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
  import Photos
#endif

/// Saves denoised photos: to the photo library on iOS, to a file on macOS.
@MainActor
@Observable
final class PhotoSaver {
  enum Phase {
    case idle
    case saving
    case saved
  }

  enum Failure: Equatable {
    /// The user has not allowed adding to the photo library.
    case notAllowed
    case other(String)
  }

  private(set) var phase: Phase = .idle
  var failure: Failure?
  /// Set after ``overwrite(_:with:countingIn:)``, until the user has seen it.
  var hasOverwritten = false
  /// The encoded photo while the user chooses where to put it.
  private(set) var file: EncodedPhoto?
  private(set) var fileName = ""

  /// Whether the user has to wait, and not the app for the user.
  var isPreparing: Bool { phase == .saving && file == nil }

  func save(_ photo: PhotoExport, name: String, countingIn pro: ProStore) {
    guard phase != .saving, pro.unlockExport() else { return }
    phase = .saving
    Task {
      do {
        #if os(iOS)
          // Asked first, so that nobody waits for a photo that cannot be saved.
          let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
          guard status == .authorized || status == .limited else {
            failure = .notAllowed
            phase = .idle
            return
          }
        #endif
        let data = try await photo.encoded()
        #if os(iOS)
          try await Self.addToLibrary(
            data, type: photo.format.type, name: "\(name).\(photo.format.fileExtension)")
          finish(countingIn: pro)
        #else
          fileName = name
          file = EncodedPhoto(data: data, type: photo.format.type)
        #endif
      } catch {
        fail(error)
      }
    }
  }

  /// Writes the result back to the file that another app handed over.
  func overwrite(_ url: URL, with buffer: PhotoBuffer, countingIn pro: ProStore) {
    guard phase != .saving, pro.unlockExport() else { return }
    phase = .saving
    Task {
      do {
        try await PhotoOverwriter.overwrite(url, with: buffer)
        finish(countingIn: pro)
        hasOverwritten = true
      } catch {
        fail(error)
      }
    }
  }

  func finish(countingIn pro: ProStore) {
    file = nil
    pro.recordExport()
    phase = .saved
    Task {
      try? await Task.sleep(for: .seconds(2))
      if phase == .saved { phase = .idle }
    }
  }

  func fail(_ error: any Error) {
    file = nil
    failure = .other(error.localizedDescription)
    phase = .idle
  }

  func cancel() {
    file = nil
    if phase == .saving { phase = .idle }
  }

  #if os(iOS)
    /// Not on the main actor: Photos runs the change block on its own queue.
    @concurrent
    private nonisolated static func addToLibrary(
      _ data: Data, type: UTType, name: String
    ) async throws {
      try await PHPhotoLibrary.shared().performChanges {
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = name
        options.contentType = type
        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
      }
    }
  #endif
}

/// A photo that is ready to be written to the file the user chooses.
struct EncodedPhoto: FileDocument {
  static let readableContentTypes = ExportFormat.allCases.map(\.type)

  let data: Data
  let type: UTType

  init(data: Data, type: UTType) {
    self.data = data
    self.type = type
  }

  init(configuration: ReadConfiguration) throws {
    data = configuration.file.regularFileContents ?? Data()
    type = configuration.contentType
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

/// Saves when pressed. Holding it down offers the settings for saving.
struct SaveButton: View {
  let saver: PhotoSaver
  /// Whether the result can be saved as a DNG file.
  let hasRAW: Bool
  let onSave: () -> Void
  @Environment(ProStore.self) private var pro
  @AppStorage(ExportFormat.storageKey) private var format = ExportFormat.png
  @AppStorage(ExportFormat.bitDepthKey) private var bitDepth = ExportFormat.defaultBitDepth

  var body: some View {
    if saver.isPreparing {
      ProgressView()
        .controlSize(.small)
        .accessibilityLabel("Saving…")
    } else {
      menu
    }
  }

  private var menu: some View {
    let shown = format.resolved(hasRAW: hasRAW)
    return Menu {
      Picker(
        "Format",
        selection: Binding(get: { shown }, set: { format = $0 })
      ) {
        ForEach(ExportFormat.available(hasRAW: hasRAW)) { format in
          Text(format.title).tag(format)
        }
      }
      .pickerStyle(.inline)
      Picker(
        "Bit depth",
        selection: Binding(get: { shown.resolvedBitDepth(bitDepth) }, set: { bitDepth = $0 })
      ) {
        ForEach(shown.bitDepths, id: \.self) { bits in
          Text("\(bits)-bit").tag(bits)
        }
      }
      .pickerStyle(.inline)
      if !pro.isPro {
        Section { Text("Free exports left today: \(pro.freeExportsLeft())") }
      }
    } label: {
      if saver.phase == .saved {
        Label("Saved", systemImage: "checkmark")
      } else {
        Label("Save", systemImage: "square.and.arrow.down")
      }
    } primaryAction: {
      onSave()
    }
    #if os(iOS)
      // Stays open, to choose both the format and the bit depth.
      .menuActionDismissBehavior(.disabled)
    #else
      .help("Save to a file (hold to choose the format)")
    #endif
  }
}

extension View {
  /// Shows what ``PhotoSaver`` has to ask or report.
  func photoSaving(_ saver: PhotoSaver) -> some View {
    modifier(PhotoSaving(saver: saver))
  }
}

private struct PhotoSaving: ViewModifier {
  let saver: PhotoSaver
  @Environment(ProStore.self) private var pro
  @Environment(\.openURL) private var openURL

  func body(content: Content) -> some View {
    content
      .sensoryFeedback(.success, trigger: saver.phase) { _, new in new == .saved }
      #if os(macOS)
        .fileExporter(
          isPresented: Binding(get: { saver.file != nil }, set: { _ in }),
          document: saver.file,
          contentTypes: saver.file.map { [$0.type] } ?? [],
          defaultFilename: saver.fileName
        ) { result in
          switch result {
          case .success: saver.finish(countingIn: pro)
          case .failure(let error): saver.fail(error)
          }
        } onCancellation: {
          saver.cancel()
        }
      #endif
      .alert(
        "The original file was overwritten.",
        isPresented: Binding(
          get: { saver.hasOverwritten }, set: { saver.hasOverwritten = $0 })
      ) {
      } message: {
        // Lightroom only takes the result after this.
        Text("Return to the app it came from. In Lightroom, choose Finish to add the result.")
      }
      .alert(
        "The photo could not be saved.",
        isPresented: Binding(
          get: { saver.failure != nil }, set: { if !$0 { saver.failure = nil } }),
        presenting: saver.failure
      ) { failure in
        #if os(iOS)
          if failure == .notAllowed, let url = URL(string: UIApplication.openSettingsURLString) {
            Button("Open Settings") { openURL(url) }
            Button("Cancel", role: .cancel) {}
          }
        #endif
      } message: { failure in
        switch failure {
        case .notAllowed: Text("Allow ZaraZara to add photos in Settings.")
        case .other(let reason): Text(reason)
        }
      }
  }
}
