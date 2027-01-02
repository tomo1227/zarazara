import CoreImage
import Foundation
import UniformTypeIdentifiers
import ZarazaraRust

/// A RAW file in a form that ``RawMosaic`` reads, and the photo developed from
/// it. Apple develops it a little differently from the camera's own file, so
/// a result is only comparable with this photo.
struct ConvertedRAW: Sendable {
  let url: URL
  let source: PhotoSource
}

/// Converts RAW files to uncompressed DNG files: those with compressed sensor
/// values for denoising, such as CR3 and compressed ARW, and all kinds for
/// export. Those without a Bayer pattern become linear DNG files. On iOS the
/// engine has no LibRaw and only converts linear DNG files.
enum RawConverter {
  /// Reads the file, as cameras use the same extension for both kinds.
  static func isNeeded(for url: URL, algorithm: DenoiseAlgorithm) -> Bool {
    #if os(macOS)
      guard algorithm.needsRAW,
        let data = try? Data(contentsOf: url, options: .mappedIfSafe)
      else { return false }
      // Linear files have no mosaic even after the conversion.
      return (try? RawMosaic(data: data)) == nil && !becomesLinear(data)
    #else
      false
    #endif
  }

  static func isDNG(_ url: URL) -> Bool {
    UTType(filenameExtension: url.pathExtension) == .dng
  }

  /// Whether a result of `algorithm` can be exported as a DNG file. The
  /// algorithms for developed photos can only filter linear files, as they need
  /// all colors in every pixel.
  static func canExport(_ url: URL, isLinear: Bool, algorithm: DenoiseAlgorithm) -> Bool {
    guard algorithm.needsRAW else { return isLinear }
    #if os(macOS)
      return true
    #else
      return isDNG(url)
    #endif
  }

  /// Whether the file is exported as a linear DNG file: X-Trans files and
  /// those that are linear already, such as Apple ProRAW. Reads only the
  /// metadata.
  static func becomesLinear(_ raw: Data) -> Bool {
    raw.withUnsafeBytes {
      zarazara_becomes_linear_dng($0.bindMemory(to: UInt8.self).baseAddress, $0.count)
    }
  }

  /// Calls `body` with the converted file, which is deleted afterwards.
  /// `decoder` is the version that developed the original. Its variant for DNG
  /// files, which Core Image prefers, gives clearly different colors.
  static func withConverted<Result>(
    fileAt url: URL, decoder: CIRAWDecoderVersion?, _ body: (ConvertedRAW) throws -> Result
  ) throws -> Result {
    let converted = URL.temporaryDirectory
      .appending(component: "ZaraZara-\(UUID().uuidString).dng")
    defer { try? FileManager.default.removeItem(at: converted) }
    try dng(from: Data(contentsOf: url, options: .mappedIfSafe)).write(to: converted)
    return try body(
      ConvertedRAW(
        url: converted, source: PhotoLoader.load(fileAt: converted, rawDecoder: decoder)))
  }

  static func dng(from raw: Data) throws -> Data {
    var bytes: UnsafeMutablePointer<UInt8>?
    var count = 0
    let status = raw.withUnsafeBytes {
      zarazara_convert_to_dng(
        $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &bytes, &count)
    }
    guard Int(status) == ZARAZARA_OK, let bytes else { throw RawMosaic.unsupported }
    let size = count
    return Data(
      bytesNoCopy: bytes, count: size,
      deallocator: .custom { _, _ in zarazara_free_dng(bytes, size) })
  }
}
