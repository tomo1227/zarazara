import CoreGraphics
import Foundation
import Observation

/// Decodes one photo at a time: switching quickly through RAW files must not
/// pile up decodes. Those cancelled while waiting are skipped.
private actor PhotoDecoder {
  struct Loaded: Sendable {
    let source: PhotoSource
    let image: CGImage?
    let result: DenoisedPhoto?
    let resultImage: CGImage?
    let convertedImage: CGImage?
    let becomesLinear: Bool
  }

  static let shared = PhotoDecoder()

  func load(
    fileAt url: URL, savedResult: @Sendable () -> DenoisedPhoto?
  ) async throws -> Loaded {
    try Task.checkCancellation()
    let rawDecoder = try await PhotoLoader.rawDecoder(forFileAt: url)
    // Others may have been decoded during a download.
    try Task.checkCancellation()
    let source = try PhotoLoader.load(fileAt: url, rawDecoder: rawDecoder)
    let result = savedResult()
    var convertedImage: CGImage?
    if let result, RawConverter.isNeeded(for: url, algorithm: result.tuning.algorithm) {
      convertedImage = try? RawConverter.withConverted(fileAt: url, decoder: rawDecoder) {
        $0.source.buffer.displayImage
      }
    }
    let becomesLinear =
      source.isRAW
      && (try? Data(contentsOf: url, options: .mappedIfSafe)).map(RawConverter.becomesLinear)
        == true
    return Loaded(
      source: source, image: source.buffer.displayImage, result: result,
      resultImage: result?.buffer.displayImage, convertedImage: convertedImage,
      becomesLinear: becomesLinear)
  }
}

/// Loads a photo, runs the denoiser in the background, and tracks progress.
@MainActor
@Observable
final class PhotoProcessor {
  enum Phase: Equatable {
    case idle
    case loading
    case processing(algorithm: DenoiseAlgorithm)
    case done
    case failed(String)
  }

  private(set) var phase: Phase = .idle
  private(set) var original: PhotoBuffer?
  private(set) var result: PhotoBuffer?
  /// Settings that produced ``result``; the panel may have changed since.
  private(set) var resultTuning: Tuning?
  /// The result before the current one, for comparing settings.
  private(set) var previousImage: CGImage?
  private(set) var previousTuning: Tuning?
  /// Rendered once per photo: redrawing must not convert the pixels again.
  private(set) var originalImage: CGImage?
  private(set) var resultImage: CGImage?
  /// The camera's preview of a RAW file, until ``originalImage`` is there.
  private(set) var previewImage: CGImage?
  /// The photo that the shown result was made from, if it was developed from
  /// a converted RAW file and so differs from ``originalImage``.
  private var convertedImage: CGImage?
  private(set) var elapsedSeconds: Double?
  /// Fraction (0...1) of the current denoise run, for progress display.
  private(set) var progress: Double = 0
  /// Metadata of the loaded photo, kept for EXIF display and export.
  private(set) var source: PhotoSource?

  private var task: Task<Void, Never>?
  private var previewTask: Task<Void, Never>?
  private var fileURL: URL?
  /// Whether a DNG file of the result would have all colors in every pixel.
  private var becomesLinear = false
  /// Called when a denoise run ends with a result or an error.
  @ObservationIgnored var onFinish: (() -> Void)?
  /// Identifies ``result`` until it is on disk.
  private(set) var unsavedResultID: UUID?

  var canProcess: Bool {
    switch phase {
    case .idle, .done, .failed:
      original != nil
    case .loading, .processing:
      false
    }
  }

  /// The result to show. While denoising again it is the last one, so the
  /// comparison stays in place until the new result arrives.
  var shownResult: (image: CGImage, tuning: Tuning)? {
    if let resultImage, let resultTuning { return (resultImage, resultTuning) }
    if case .processing = phase, let previousImage, let previousTuning {
      return (previousImage, previousTuning)
    }
    return nil
  }

  /// The photo before denoising, to compare with ``shownResult``.
  var comparedImage: CGImage? {
    shownResult == nil ? originalImage : convertedImage ?? originalImage
  }

  var isBusy: Bool {
    switch phase {
    case .loading, .processing:
      true
    case .idle, .done, .failed:
      false
    }
  }

  var isProcessing: Bool {
    if case .processing = phase { true } else { false }
  }

  var denoised: DenoisedPhoto? {
    guard let result, let resultTuning, let elapsedSeconds else { return nil }
    return DenoisedPhoto(buffer: result, tuning: resultTuning, seconds: elapsedSeconds)
  }

  /// What a DNG file of the result is made from, if that is possible.
  var rawResult: RawResult? {
    guard result != nil, let resultTuning, let fileURL, source?.isRAW == true,
      RawConverter.canExport(
        fileURL, isLinear: becomesLinear, algorithm: resultTuning.algorithm)
    else { return nil }
    return RawResult(file: fileURL, tuning: resultTuning)
  }

  /// Loads a photo through ``PhotoLoader``, with its earlier result if there
  /// is one. The filename keeps RAW detection and the type hint working.
  func load(
    fileAt url: URL, savedResult: @escaping @Sendable () -> DenoisedPhoto? = { nil }
  ) {
    reset()
    fileURL = url
    phase = .loading
    // Does not wait for the photos that are decoded before this one.
    previewTask = Task {
      let preview = await PhotoLoader.embeddedPreview(ofFileAt: url)
      guard !Task.isCancelled, phase == .loading else { return }
      previewImage = preview
    }
    task = Task {
      do {
        let loaded = try await PhotoDecoder.shared.load(fileAt: url, savedResult: savedResult)
        guard !Task.isCancelled else { return }
        source = loaded.source
        becomesLinear = loaded.becomesLinear
        original = loaded.source.buffer
        originalImage = loaded.image
        previewImage = nil
        if let saved = loaded.result {
          result = saved.buffer
          resultImage = loaded.resultImage
          convertedImage = loaded.convertedImage
          resultTuning = saved.tuning
          elapsedSeconds = saved.seconds
        }
        phase = loaded.result == nil ? .idle : .done
      } catch {
        guard !Task.isCancelled else { return }
        phase = .failed(error.localizedDescription)
      }
    }
  }

  func process(with tuning: Tuning) {
    guard let original, !isBusy else { return }
    cancel()
    if let resultImage {
      previousImage = resultImage
      previousTuning = resultTuning
    }
    clearResult()
    phase = .processing(algorithm: tuning.algorithm)
    let rawFile = source?.isRAW == true ? fileURL : nil
    let rawDecoder = source?.rawDecoder
    let source = original
    task = Task {
      do {
        let startedAt = Date()
        let (output, seconds, image, converted) = try await Task.detached(
          priority: .userInitiated
        ) {
          let report: @Sendable (Double) -> Void = { fraction in
            // Called on the denoising thread; hop to the main actor. The
            // task may already be cancelled, which is fine: updates are
            // harmless while the run unwinds.
            Task { @MainActor in
              guard !Task.isCancelled else { return }
              self.progress = fraction
            }
          }
          let output: PhotoBuffer
          var converted: CGImage?
          if let rawFile, RawConverter.isNeeded(for: rawFile, algorithm: tuning.algorithm) {
            (output, converted) = try RawConverter.withConverted(
              fileAt: rawFile, decoder: rawDecoder
            ) {
              let photo = $0.source.buffer
              return (
                try Engine.denoise(
                  photo, settings: tuning, rawFile: $0.url, rawDecoder: rawDecoder,
                  progress: report),
                photo.displayImage
              )
            }
          } else {
            output = try Engine.denoise(
              source, settings: tuning, rawFile: rawFile, rawDecoder: rawDecoder,
              progress: report)
          }
          let seconds = Date().timeIntervalSince(startedAt)
          return (output, seconds, output.displayImage, converted)
        }.value
        guard !Task.isCancelled else { return }
        result = output
        resultImage = image
        convertedImage = converted
        resultTuning = tuning
        elapsedSeconds = seconds
        unsavedResultID = UUID()
        phase = .done
        onFinish?()
      } catch is CancellationError {
      } catch {
        guard !Task.isCancelled else { return }
        phase = .failed(error.localizedDescription)
        onFinish?()
      }
    }
  }

  /// Ignored if there is a newer result by now.
  func markSaved(_ id: UUID) {
    if unsavedResultID == id { unsavedResultID = nil }
  }

  /// Returns when the current load or denoise run has ended.
  func waitUntilSettled() async {
    await task?.value
  }

  func cancel() {
    task?.cancel()
    task = nil
    previewTask?.cancel()
    previewTask = nil
    previewImage = nil
    if isBusy { phase = .idle }
  }

  /// Returns to the photo, or to the empty state if none was loaded.
  func dismissError() {
    if case .failed = phase { phase = .idle }
  }

  func reset() {
    cancel()
    fileURL = nil
    becomesLinear = false
    source = nil
    original = nil
    originalImage = nil
    previousImage = nil
    previousTuning = nil
    convertedImage = nil
    clearResult()
    phase = .idle
  }

  private func clearResult() {
    result = nil
    resultImage = nil
    resultTuning = nil
    elapsedSeconds = nil
    unsavedResultID = nil
    progress = 0
  }
}
