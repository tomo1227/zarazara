import CoreImage
import Foundation
import ZarazaraRust

/// Denoising algorithms provided by the shared Rust engine.
enum DenoiseAlgorithm: String, CaseIterable, Codable, Identifiable, Sendable {
  case bilateral
  case median
  case nonLocalMeans = "nlm"
  case wavelet
  case bm3d
  case totalVariation = "tv"
  case dncnn
  case ffdnet
  case drunet
  case yond
  case nonlocal

  var id: String { rawValue }

  var title: String {
    switch self {
    case .bilateral: String(localized: "Bilateral")
    case .median: String(localized: "Median")
    case .nonLocalMeans: String(localized: "Non-local means")
    case .wavelet: String(localized: "Wavelet")
    case .bm3d: String(localized: "BM3D")
    case .totalVariation: String(localized: "Total variation")
    case .dncnn, .ffdnet, .drunet, .yond, .nonlocal: networkTitle
    }
  }

  private var networkTitle: String {
    switch self {
    case .dncnn: String(localized: "DnCNN")
    case .ffdnet: String(localized: "FFDNet")
    case .drunet: String(localized: "DRUNet")
    case .yond: String(localized: "Pro RAW Denoise (RAW only)")
    default: String(localized: "Learned nonlocal (RAW only)")
    }
  }

  var detail: String {
    switch self {
    case .bilateral:
      String(localized: "Fast edge-preserving filter. A good first pass for most photos.")
    case .median:
      String(localized: "Removes salt-and-pepper noise but can erase fine detail.")
    case .nonLocalMeans:
      String(localized: "Compares similar patches. Slow on large images.")
    case .wavelet:
      String(localized: "Multi-scale thresholding. Opaque images only.")
    case .bm3d:
      String(localized: "Block-matching on luma and chroma. Needs at least 8×8 pixels.")
    case .totalVariation:
      String(localized: "Edge-preserving regularization. May flatten fine texture.")
    case .dncnn, .ffdnet, .drunet, .yond, .nonlocal:
      networkDetail
    }
  }

  private var networkDetail: String {
    switch self {
    case .dncnn:
      String(localized: "Neural network that judges the noise by itself. Runs on the GPU.")
    case .ffdnet:
      String(localized: "Neural network guided by the noise level. Runs on the GPU.")
    case .drunet:
      String(
        localized:
          "Larger neural network guided by the noise level. Slower than FFDNet. Runs on the GPU.")
    case .yond:
      String(
        localized:
          "Neural network that cleans the sensor values before the photo is developed. For Bayer RAW files. Runs on the GPU."
      )
    default:
      String(
        localized:
          "Neural network that filters similar parts of the sensor image together. Slower than Pro RAW Denoise. For Bayer RAW files. Runs on the GPU."
      )
    }
  }
}

extension DenoiseAlgorithm {
  /// Whether the noise sigma affects the result. DnCNN and the RAW
  /// networks get their own estimate.
  var usesNoiseSigma: Bool { self != .median && self != .dncnn && !needsRAW }

  /// Whether the algorithm works on the sensor values of a RAW file.
  var needsRAW: Bool { self == .yond || self == .nonlocal }

  /// Whether detail preservation affects the result.
  var usesDetailPreservation: Bool { detailEffect != nil }

  /// Whether a neural network on the GPU does the filtering.
  var isNetwork: Bool { [.dncnn, .ffdnet, .drunet, .yond, .nonlocal].contains(self) }

  /// The network that filters developed photos, or `nil` if there is none.
  func makeNetwork(side: Int) throws -> (any TileNetwork)? {
    switch self {
    case .dncnn: try DenoisingNetwork(model: .dncnn, side: side)
    case .ffdnet: try DenoisingNetwork(model: .ffdnet, side: side)
    case .drunet: try GraphNetwork.drunet(side: side)
    default: nil
    }
  }

  /// What raising detail preservation does, or `nil` if it has no effect.
  var detailEffect: String? {
    switch self {
    case .bilateral:
      String(localized: "Higher values average only pixels of similar brightness and color.")
    case .median, .dncnn:
      nil
    case .nonLocalMeans:
      String(localized: "Higher values average only patches that match more closely.")
    case .wavelet:
      String(localized: "Higher values lower the threshold below which detail is removed.")
    case .bm3d, .ffdnet, .drunet, .yond, .nonlocal:
      String(localized: "Higher values assume less noise, so less is filtered out.")
    case .totalVariation:
      String(localized: "Higher values reduce how strongly variation is smoothed.")
    }
  }
}

enum EngineError: LocalizedError, Equatable {
  case invalidArgument
  case processing(String)
  case cancelled

  var errorDescription: String? {
    switch self {
    case .invalidArgument:
      String(localized: "The image or settings are invalid.")
    case .processing(let message):
      String(localized: "Denoising failed: \(message)")
    case .cancelled:
      String(localized: "Denoising was cancelled.")
    }
  }
}

extension DenoiseAlgorithm {
  /// FFI algorithm constant from the Rust engine, which ignores it for networks.
  var ffiValue: UInt32 {
    switch self {
    case .bilateral, .dncnn, .ffdnet, .drunet, .yond, .nonlocal: UInt32(ZARAZARA_BILATERAL)
    case .median: UInt32(ZARAZARA_MEDIAN)
    case .nonLocalMeans: UInt32(ZARAZARA_NON_LOCAL_MEANS)
    case .wavelet: UInt32(ZARAZARA_WAVELET)
    case .bm3d: UInt32(ZARAZARA_BM3D)
    case .totalVariation: UInt32(ZARAZARA_TOTAL_VARIATION)
    }
  }
}

/// A photo decoded into straight-alpha RGBA16, the format the engine consumes.
struct PhotoBuffer: Sendable {
  var width: Int
  var height: Int
  var pixels: [UInt16]

  var sampleCount: Int { width * height * 4 }
}

enum Engine {
  /// Denoises a photo and then sharpens its edges. Call from a background executor;
  /// it can take seconds to minutes depending on algorithm and image size.
  /// `progress` receives a fraction in `0...1` from the denoising thread.
  /// `rawFile` is the file `input` was developed from, if it is a RAW file,
  /// and `rawDecoder` the version that developed it.
  static func denoise(
    _ input: PhotoBuffer,
    settings: Tuning,
    rawFile: URL? = nil,
    rawDecoder: CIRAWDecoderVersion? = nil,
    progress: (@Sendable (Double) -> Void)? = nil
  ) throws -> PhotoBuffer {
    var output = try removeNoise(
      from: input, settings: settings, rawFile: rawFile, rawDecoder: rawDecoder,
      progress: progress)
    try sharpen(&output, amount: settings.sharpness)
    return output
  }

  /// Sharpens edges in place, and leaves areas that only hold noise alone.
  static func sharpen(_ photo: inout PhotoBuffer, amount: Double) throws {
    guard amount > 0 else { return }
    let (width, height) = (photo.width, photo.height)
    try check(
      photo.pixels.withUnsafeMutableBufferPointer {
        zarazara_sharpen_rgba16($0.baseAddress, $0.count, width, height, Float(amount))
      })
  }

  private static func removeNoise(
    from input: PhotoBuffer, settings: Tuning, rawFile: URL?,
    rawDecoder: CIRAWDecoderVersion?, progress: (@Sendable (Double) -> Void)?
  ) throws -> PhotoBuffer {
    if settings.algorithm.needsRAW {
      guard let rawFile else { throw RawMosaic.unsupported }
      return try denoiseRAW(
        fileAt: rawFile, decoder: rawDecoder, photo: input, settings: settings,
        progress: progress)
    }
    let rustSettings = ZarazaraSettings(
      algorithm: settings.algorithm.ffiValue,
      luminance_strength: Float(settings.luminanceStrength),
      chroma_strength: Float(settings.chromaStrength),
      detail_preservation: Float(settings.detailPreservation),
      noise_sigma: settings.algorithm.usesNoiseSigma
        ? settings.manualNoiseSigma.map(Float.init) ?? -1.0 : -1.0,
      protects_edges: settings.protectsEdges
    )
    let network = try settings.algorithm.makeNetwork(side: Int(ZARAZARA_NETWORK_TILE_SIDE))
    var output = [UInt16](repeating: 0, count: input.sampleCount)
    // The context survives the whole synchronous call; the callbacks only
    // borrow it, and it is released when the engine returns.
    let context = Unmanaged.passRetained(CallContext(progress: progress, network: network))
    defer { context.release() }
    let status = input.pixels.withUnsafeBufferPointer { source in
      output.withUnsafeMutableBufferPointer { destination in
        if network == nil {
          zarazara_denoise_rgba16_progress(
            source.baseAddress, destination.baseAddress, input.sampleCount, input.width,
            input.height, rustSettings, reportProgress, context.toOpaque())
        } else {
          zarazara_denoise_rgba16_network(
            source.baseAddress, destination.baseAddress, input.sampleCount, input.width,
            input.height, rustSettings, runNetwork, !settings.algorithm.usesNoiseSigma,
            reportProgress, context.toOpaque())
        }
      }
    }
    try check(status)
    return PhotoBuffer(width: input.width, height: input.height, pixels: output)
  }

  /// Throws the error behind a status code of the Rust engine.
  static func check(_ status: Int32) throws {
    switch Int(status) {
    case 0:
      return
    case 1:
      throw EngineError.invalidArgument
    case 2:
      throw EngineError.processing(
        String(localized: "The engine rejected the image for the chosen algorithm.")
      )
    default:
      throw EngineError.processing(
        String(localized: "The engine reported an internal error.")
      )
    }
  }
}

/// Carries Swift state across the C callback boundary.
final class CallContext {
  let progress: (@Sendable (Double) -> Void)?
  let network: (any TileNetwork)?
  /// Takes the noise of every pixel instead of one level.
  let mapNetwork: (any TileNetwork)?

  init(
    progress: (@Sendable (Double) -> Void)?, network: (any TileNetwork)?,
    mapNetwork: (any TileNetwork)? = nil
  ) {
    self.progress = progress
    self.network = network
    self.mapNetwork = mapNetwork
  }

  static func borrow(_ context: UnsafeMutableRawPointer?) -> CallContext? {
    context.map { Unmanaged<CallContext>.fromOpaque($0).takeUnretainedValue() }
  }
}

func reportProgress(_ fraction: Float, _ context: UnsafeMutableRawPointer?) {
  CallContext.borrow(context)?.progress?(Double(fraction))
}

func runNetwork(
  _ values: UnsafeMutablePointer<Float>?, _ side: Int, _ sigma: Float,
  _ context: UnsafeMutableRawPointer?
) -> Int32 {
  guard let values, let network = CallContext.borrow(context)?.network,
    network.denoise(values, sigma: sigma)
  else { return 1 }
  return 0
}

func runMapNetwork(
  _ values: UnsafeMutablePointer<Float>?, _ side: Int, _ sigma: Float,
  _ context: UnsafeMutableRawPointer?
) -> Int32 {
  guard let values, let network = CallContext.borrow(context)?.mapNetwork,
    network.denoise(values, sigma: sigma)
  else { return 1 }
  return 0
}
