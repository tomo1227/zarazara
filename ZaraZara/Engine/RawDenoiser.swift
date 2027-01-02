import CoreImage
import Foundation
import ZarazaraRust

/// Denoises the sensor values of a RAW file before it is developed.
extension Engine {
  /// Share of the progress bar for denoising; the rest is for developing.
  private static let denoisingShare = 0.9

  /// Develops a denoised copy of the file the same way as the original and
  /// mixes it into `photo`, the developed original.
  static func denoiseRAW(
    fileAt url: URL, decoder: CIRAWDecoderVersion?, photo: PhotoBuffer, settings: Tuning,
    progress: (@Sendable (Double) -> Void)?
  ) throws -> PhotoBuffer {
    var data = try Data(contentsOf: url)
    let mosaic = try RawMosaic(data: data)
    var values = mosaic.values(in: data)
    try denoise(&values, of: mosaic, settings: settings) { progress?($0 * denoisingShare) }
    mosaic.replace(values, in: &data)
    values = []
    let developed = try PhotoLoader.load(
      data: data, filename: url.lastPathComponent, rawDecoder: decoder
    ).buffer
    guard developed.width == photo.width, developed.height == photo.height else {
      throw EngineError.processing(String(localized: "The photo could not be decoded."))
    }
    let result = mix(developed, into: photo, settings: settings)
    progress?(1)
    return result
  }

  /// A denoised copy of a RAW file as a DNG file, which other apps develop.
  static func denoisedDNG(fileAt url: URL, settings: Tuning) throws -> Data {
    guard settings.algorithm.needsRAW else {
      return try denoisedLinearDNG(fileAt: url, settings: settings)
    }
    var data = try Data(contentsOf: url)
    if !RawConverter.isDNG(url) || (try? RawMosaic(data: data)) == nil {
      data = try RawConverter.dng(from: data)
    }
    let mosaic = try RawMosaic(data: data)
    let original = mosaic.values(in: data)
    var values = original
    try denoise(&values, of: mosaic, settings: settings)
    mix(original, into: &values, of: mosaic, settings: settings)
    mosaic.replace(values, in: &data)
    return data
  }

  /// The same for files without a Bayer pattern. The algorithms for developed
  /// photos run on the linear colors of the sensor, so the result is only
  /// close to what the app shows.
  private static func denoisedLinearDNG(fileAt url: URL, settings: Tuning) throws -> Data {
    // Not mapped, as the values are replaced in place.
    var data = try Data(contentsOf: url)
    if (try? LinearRaw(data: data)) == nil { data = try RawConverter.dng(from: data) }
    let photo = try LinearRaw(data: data)
    var values = photo.values(in: data)
    try photo.denoise(&values) {
      try removeNoise(from: $0, settings: settings, rawFile: nil, rawDecoder: nil, progress: nil)
    }
    photo.replace(values, in: &data)
    return data
  }

  /// Applies the strengths to the sensor values, one 2x2 block at a time. Only
  /// close to what the app shows, which mixes the developed photos.
  static func mix(
    _ original: [UInt16], into values: inout [UInt16], of mosaic: RawMosaic, settings: Tuning
  ) {
    let luminance = Float(settings.luminanceStrength)
    let chroma = Float(settings.chromaStrength)
    let (width, height) = (mosaic.width, mosaic.height)
    let (redX, redY) = mosaic.red
    let neutral = mosaic.neutral
    values.withUnsafeMutableBufferPointer { output in
      nonisolated(unsafe) let output = output
      original.withUnsafeBufferPointer { input in
        nonisolated(unsafe) let input = input
        // An odd last column or row stays fully denoised.
        DispatchQueue.concurrentPerform(iterations: height / 2) { block in
          let top = block * 2
          for left in stride(from: 0, to: width - 1, by: 2) {
            let red = (top + redY) * width + left + redX
            let blue = (top + 1 - redY) * width + left + 1 - redX
            let greens = (
              (top + redY) * width + left + 1 - redX, (top + 1 - redY) * width + left + redX
            )
            func change(_ index: Int) -> Float { Float(output[index]) - Float(input[index]) }
            let luma =
              change(red) / neutral.x * 0.299
              + (change(greens.0) + change(greens.1)) / 2 * 0.587
              + change(blue) / neutral.z * 0.114
            func apply(_ index: Int, _ gray: Float) {
              let brightness = luma * gray
              let mixed =
                Float(input[index]) + brightness * luminance
                + (change(index) - brightness) * chroma
              output[index] = UInt16(min(max(mixed.rounded(), 0), 65535))
            }
            apply(red, neutral.x)
            apply(greens.0, 1)
            apply(greens.1, 1)
            apply(blue, neutral.z)
          }
        }
      }
    }
  }

  static func denoise(
    _ values: inout [UInt16], of mosaic: RawMosaic, settings: Tuning,
    progress: (@Sendable (Double) -> Void)? = nil
  ) throws {
    // The Pro RAW Denoise network also helps to estimate the noise for the other network.
    let network = try GraphNetwork.snr(side: Int(ZARAZARA_NETWORK_TILE_SIDE))
    let mapNetwork =
      settings.algorithm == .nonlocal
      ? try GraphNetwork.nonlocal(side: Int(ZARAZARA_MAP_TILE_SIDE)) : nil
    let context = Unmanaged.passRetained(
      CallContext(progress: progress, network: network, mapNetwork: mapNetwork))
    defer { context.release() }
    let layout = ZarazaraBayer(
      width: mosaic.width, height: mosaic.height, red_x: mosaic.red.x, red_y: mosaic.red.y,
      black: (mosaic.black[0], mosaic.black[1], mosaic.black[2], mosaic.black[3]),
      white: mosaic.white)
    let status = values.withUnsafeMutableBufferPointer { buffer in
      zarazara_denoise_bayer16(
        buffer.baseAddress, buffer.count, layout, Float(settings.detailPreservation),
        settings.protectsEdges, runNetwork, mapNetwork == nil ? nil : runMapNetwork, reportProgress,
        context.toOpaque())
    }
    try check(status)
  }

  /// Applies the strengths to brightness and color, like the Rust engine.
  private static func mix(
    _ denoised: PhotoBuffer, into photo: PhotoBuffer, settings: Tuning
  ) -> PhotoBuffer {
    let luminance = Float(settings.luminanceStrength)
    let chroma = Float(settings.chromaStrength)
    var result = photo
    let rowLength = photo.width * 4
    result.pixels.withUnsafeMutableBufferPointer { output in
      nonisolated(unsafe) let output = output
      denoised.pixels.withUnsafeBufferPointer { input in
        nonisolated(unsafe) let input = input
        DispatchQueue.concurrentPerform(iterations: photo.height) { row in
          for index in stride(from: row * rowLength, to: (row + 1) * rowLength, by: 4) {
            let before = SIMD3(output[index], output[index + 1], output[index + 2])
            let after = SIMD3(input[index], input[index + 1], input[index + 2])
            let change = SIMD3<Float>(after) - SIMD3<Float>(before)
            let luma = (change * SIMD3(0.299, 0.587, 0.114)).sum()
            let mixed = SIMD3<Float>(before) + luma * luminance + (change - luma) * chroma
            let rounded = mixed.rounded(.toNearestOrEven)
              .clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 65535))
            for channel in 0..<3 { output[index + channel] = UInt16(rounded[channel]) }
          }
        }
      }
    }
    return result
  }
}
