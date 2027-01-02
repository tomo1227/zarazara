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
  /// How much edges are sharpened after denoising. 0 leaves them as they are.
  var sharpness: Double = 0.5
  /// Whether edges keep more of what denoising would remove.
  var protectsEdges = true

  /// The values that affect the result, with ignored ones set to defaults.
  var effective: Tuning {
    var tuning = self
    if !algorithm.usesDetailPreservation { tuning.detailPreservation = Tuning().detailPreservation }
    if !algorithm.usesNoiseSigma { tuning.manualNoiseSigma = nil }
    return tuning
  }
}

// In an extension, so that the memberwise initializer stays.
extension Tuning {
  /// Results saved by earlier builds lack sharpness and edge protection, as
  /// there was none.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      algorithm: try container.decode(DenoiseAlgorithm.self, forKey: .algorithm),
      luminanceStrength: try container.decode(Double.self, forKey: .luminanceStrength),
      chromaStrength: try container.decode(Double.self, forKey: .chromaStrength),
      detailPreservation: try container.decode(Double.self, forKey: .detailPreservation),
      manualNoiseSigma: try container.decodeIfPresent(Double.self, forKey: .manualNoiseSigma),
      sharpness: try container.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0,
      protectsEdges: try container.decodeIfPresent(Bool.self, forKey: .protectsEdges) ?? false)
  }
}
