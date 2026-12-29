import Foundation

/// Tunable denoising parameters, mirroring the CLI and engine settings.
struct Tuning: Codable, Equatable, Sendable {
  var algorithm: DenoiseAlgorithm = .bilateral
  /// How much of the filtered luminance is mixed into the photo.
  var luminanceStrength: Double = 0.8
  /// How much of the filtered color is mixed into the photo.
  var chromaStrength: Double = 0.9
  /// Ignored unless ``DenoiseAlgorithm/usesDetailPreservation``.
  var detailPreservation: Double = 0.7
  /// `nil` estimates the noise sigma from the image. Ignored unless
  /// ``DenoiseAlgorithm/usesNoiseSigma``.
  var manualNoiseSigma: Double?

  /// The values that affect the result, with ignored ones set to defaults.
  var effective: Tuning {
    var tuning = self
    if !algorithm.usesDetailPreservation { tuning.detailPreservation = Tuning().detailPreservation }
    if !algorithm.usesNoiseSigma { tuning.manualNoiseSigma = nil }
    return tuning
  }
}
