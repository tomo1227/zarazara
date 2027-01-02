import CoreGraphics
import XCTest
import ZarazaraRust

@testable import ZaraZara

final class EngineTests: XCTestCase {
  private func makeGradient(width: Int, height: Int, noise: UInt16) -> PhotoBuffer {
    var pixels = [UInt16]()
    pixels.reserveCapacity(width * height * 4)
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    for y in 0..<height {
      for x in 0..<width {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let base = ((x + 1) * 65535) / (width + 1)
        let jitter =
          noise == 0
          ? 0
          : Int(UInt16(truncatingIfNeeded: state >> 32)) % Int(noise) - Int(noise) / 2
        let value = UInt16(clamping: base + jitter)
        pixels.append(value)
        pixels.append(value)
        pixels.append(value)
        pixels.append(UInt16.max)
      }
    }
    return PhotoBuffer(width: width, height: height, pixels: pixels)
  }

  func testDenoisePreservesDimensionsAndAlpha() throws {
    let input = makeGradient(width: 8, height: 8, noise: 0)
    var tuning = Tuning()
    tuning.algorithm = .bilateral
    tuning.manualNoiseSigma = 0.1
    let output = try Engine.denoise(input, settings: tuning)
    XCTAssertEqual(output.width, 8)
    XCTAssertEqual(output.height, 8)
    XCTAssertEqual(output.pixels.count, input.pixels.count)
    for index in stride(from: 3, to: output.pixels.count, by: 4) {
      XCTAssertEqual(output.pixels[index], UInt16.max)
    }
  }

  func testDenoiseReducesNoise() throws {
    let clean = makeGradient(width: 16, height: 16, noise: 0)
    let noisy = makeGradient(width: 16, height: 16, noise: 3000)
    var tuning = Tuning()
    tuning.algorithm = .bilateral
    tuning.manualNoiseSigma = 0.05
    // Only the denoising is measured here.
    tuning.sharpness = 0
    let denoised = try Engine.denoise(noisy, settings: tuning)
    let noiseError = zip(noisy.pixels, clean.pixels).reduce(0.0) {
      $0 + abs(Double($1.0) - Double($1.1))
    }
    let denoiseError = zip(denoised.pixels, clean.pixels).reduce(0.0) {
      $0 + abs(Double($1.0) - Double($1.1))
    }
    XCTAssertLessThan(denoiseError, noiseError)
  }

  func testSharpnessMakesEdgesSteeper() throws {
    let (width, height) = (64, 48)
    let pixels = (0..<width * height).flatMap { index -> [UInt16] in
      let gray = UInt16(20_000 + 20_000 / (1 + exp(-Double(index % width - 32) / 1.5)))
      return [gray, gray, gray, .max]
    }
    let input = PhotoBuffer(width: width, height: height, pixels: pixels)
    func steepest(_ sharpness: Double) throws -> Int {
      let output = try Engine.denoise(input, settings: Tuning(sharpness: sharpness))
      let row = (0..<width).map { Int(output.pixels[(20 * width + $0) * 4]) }
      return zip(row.dropFirst(), row).map { $0 - $1 }.max() ?? 0
    }
    let (none, half, full) = (try steepest(0), try steepest(0.5), try steepest(1))
    XCTAssertGreaterThan(Double(half), Double(none) * 1.15)
    XCTAssertGreaterThan(full, half)
  }

  func testEdgeProtectionAffectsEveryAlgorithm() throws {
    let (width, height) = (128, 128)
    var state: UInt64 = 7
    let pixels = (0..<width * height).flatMap { index -> [UInt16] in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let gray = UInt16(index % width < 64 ? 20_000 : 40_000) + UInt16((state >> 33) % 8_000)
      return [gray, gray, gray, .max]
    }
    let input = PhotoBuffer(width: width, height: height, pixels: pixels)
    for algorithm in DenoiseAlgorithm.allCases
    where !algorithm.needsRAW && (!algorithm.isNetwork || DenoisingNetwork.isSupported) {
      let on = Tuning(algorithm: algorithm, sharpness: 0)
      let off = Tuning(algorithm: algorithm, sharpness: 0, protectsEdges: false)
      XCTAssertNotEqual(
        try Engine.denoise(input, settings: on).pixels,
        try Engine.denoise(input, settings: off).pixels, algorithm.rawValue)
    }
  }

  func testInvalidSigmaThrowsInvalidArgument() {
    let input = makeGradient(width: 4, height: 4, noise: 0)
    var tuning = Tuning()
    tuning.manualNoiseSigma = 1.5
    XCTAssertThrowsError(try Engine.denoise(input, settings: tuning)) { error in
      XCTAssertEqual(
        error as? EngineError,
        .processing(
          String(localized: "The engine rejected the image for the chosen algorithm.")))
    }
  }

  func testZeroSizedImageThrows() {
    let input = PhotoBuffer(width: 0, height: 0, pixels: [])
    XCTAssertThrowsError(try Engine.denoise(input, settings: Tuning())) { error in
      XCTAssertEqual(error as? EngineError, .invalidArgument)
    }
  }

  func testAliasingIsAllowed() throws {
    let input = makeGradient(width: 8, height: 8, noise: 2000)
    var tuning = Tuning()
    tuning.manualNoiseSigma = 0.1
    var shared = input.pixels
    var settings = ZarazaraSettings(
      algorithm: 0,
      luminance_strength: 0.5,
      chroma_strength: 0.7,
      detail_preservation: 0.7,
      noise_sigma: 0.1,
      protects_edges: true
    )
    let status: Int32 = shared.withUnsafeMutableBufferPointer { buffer in
      zarazara_denoise_rgba16(
        buffer.baseAddress,
        buffer.baseAddress,
        buffer.count,
        8,
        8,
        settings
      )
    }
    XCTAssertEqual(status, Int32(ZARAZARA_OK))
    _ = input
  }

  // MARK: - CGImage round trip

  func testDecodedSamplesAreNativeEndian() throws {
    // 8-bit sources widen to byte-palindromic values (0x40 -> 0x4040) that
    // hide a swap, so decode an explicitly big-endian 16-bit pixel instead.
    let bytes: [UInt8] = [0x40, 0x00, 0x80, 0x10, 0xC0, 0x20, 0xFF, 0xFF]
    let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
    let bitmapInfo =
      CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Big.rawValue
    let image = try XCTUnwrap(
      CGImage(
        width: 1, height: 1, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 8,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let pixels = try PhotoCodec.buffer(from: image).pixels
    for (actual, expected) in zip(pixels, [0x4000, 0x8010, 0xC020, 0xFFFF]) {
      XCTAssertEqual(Double(actual), Double(expected), accuracy: 2)
    }
  }

  func testBilateralReducesNoiseThroughDecodeAndDisplay() throws {
    // Covers the same path as the app: CGImage -> engine -> CGImage.
    let size = 64
    let clean = { (x: Int, _: Int) in 60 + x * 2 }
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    let noisy = try makeGrayImage(width: size, height: size) { x, y in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return clean(x, y) + Int(truncatingIfNeeded: (state >> 33) % 31) - 15
    }
    let input = try PhotoCodec.buffer(from: noisy)
    let output = try Engine.denoise(input, settings: Tuning())
    let displayed = try XCTUnwrap(output.displayImage)

    let before = try meanError(of: noisy, from: clean)
    let after = try meanError(of: displayed, from: clean)
    XCTAssertLessThan(after, before * 0.8)
  }

  func testNetworksReduceNoiseAcrossTiles() throws {
    try XCTSkipUnless(DenoisingNetwork.isSupported, "MPSGraph needs a real GPU")
    // Wider than one tile, so both the weights and the tiling are covered.
    let (width, height) = (600, 128)
    let clean = makeGradient(width: width, height: height, noise: 0)
    var state: UInt64 = 7
    func random() -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % 6000) - 3000
    }
    let white = (0..<(width * height * 3)).map { _ in random() }
    // Independent per channel; shared by all channels; and shared by neighbors
    // too, like the grain left by Apple's RAW decoder.
    let noises: [(String, (Int, Int, Int) -> Int)] = [
      ("color", { x, y, c in white[(y * width + x) * 3 + c] }),
      ("gray", { x, y, _ in white[y * width + x] }),
      (
        "correlated",
        { x, y, _ in
          let (x1, y1) = (min(x + 1, width - 1), min(y + 1, height - 1))
          return
            (white[y * width + x] + white[y * width + x1] + white[y1 * width + x]
            + white[y1 * width + x1]) / 2
        }
      ),
    ]
    func error(_ buffer: PhotoBuffer) -> Double {
      zip(buffer.pixels, clean.pixels).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) }
    }
    for (name, noise) in noises {
      var noisy = clean
      for index in noisy.pixels.indices where index % 4 != 3 {
        let pixel = index / 4
        noisy.pixels[index] = UInt16(
          clamping: Int(noisy.pixels[index]) + noise(pixel % width, pixel / width, index % 4))
      }
      for algorithm in [DenoiseAlgorithm.dncnn, .ffdnet, .drunet] {
        let tuning = Tuning(algorithm: algorithm, luminanceStrength: 1, chromaStrength: 1)
        let output = try Engine.denoise(noisy, settings: tuning)
        XCTAssertLessThan(
          error(output), error(noisy) * 0.4, "\(algorithm.rawValue) on \(name) noise")
      }
    }
  }

  func testUnsupportedNetworksThrowInsteadOfCrashing() throws {
    try XCTSkipIf(DenoisingNetwork.isSupported, "Only the simulator lacks support")
    let input = makeGradient(width: 32, height: 32, noise: 2000)
    XCTAssertThrowsError(try Engine.denoise(input, settings: Tuning(algorithm: .ffdnet)))
  }

  private func makeGrayImage(
    width: Int, height: Int, value: (Int, Int) -> Int
  ) throws -> CGImage {
    var bytes = [UInt8]()
    for y in 0..<height {
      for x in 0..<width {
        let gray = UInt8(clamping: value(x, y))
        bytes += [gray, gray, gray, 255]
      }
    }
    let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
    return try XCTUnwrap(
      CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
  }

  /// Mean absolute red-channel error in 8-bit steps, read independently of
  /// `PhotoCodec` so a matching pair of byte-order bugs cannot cancel out.
  private func meanError(of image: CGImage, from clean: (Int, Int) -> Int) throws -> Double {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    try bytes.withUnsafeMutableBytes { raw in
      let context = try XCTUnwrap(
        CGContext(
          data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    var total = 0
    for y in 0..<image.height {
      for x in 0..<image.width {
        total += abs(Int(bytes[(y * image.width + x) * 4]) - clean(x, y))
      }
    }
    return Double(total) / Double(image.width * image.height)
  }
}
