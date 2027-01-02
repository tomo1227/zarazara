import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes a result back to the file that another app, such as Lightroom,
/// handed over for editing. That app then picks up the changed file.
enum PhotoOverwriter {
  /// Only formats that such apps hand over and that can be written.
  static func canOverwrite(_ url: URL) -> Bool { format(of: url) != nil }

  /// Keeps the format, the bit depth and the metadata of the file. Throws
  /// without changing the file if it is gone or has layers.
  @concurrent
  static func overwrite(_ url: URL, with buffer: PhotoBuffer) async throws {
    let old = try Data(contentsOf: url, options: .mappedIfSafe)
    guard let format = format(of: url),
      let source = CGImageSourceCreateWithData(old as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    else { throw CocoaError(.fileReadCorruptFile) }
    guard !hasLayers(old) else {
      throw EngineError.processing(
        String(localized: "The file has layers that would be lost. Save to a new file instead."))
    }
    let depth = (properties[kCGImagePropertyDepth as String] as? NSNumber)?.intValue ?? 8
    let new = try PhotoCodec.encode(
      buffer, type: format.type, bitDepth: format.resolvedBitDepth(depth),
      metadata: CGImageSourceCopyMetadataAtIndex(source, 0, nil))
    try new.write(to: url, options: .atomic)
  }

  private static func format(of url: URL) -> ExportFormat? {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
    return [ExportFormat.tiff, .psd, .jpeg, .png].first { $0.type == type }
  }

  // MARK: Layers

  /// Whether a PSD or TIFF file has Photoshop layers. ImageIO only reads the
  /// flat image and does not tell.
  static func hasLayers(_ data: Data) -> Bool {
    data.starts(with: Data("8BPS".utf8)) ? hasPSDLayers(data) : hasTIFFLayers(data)
  }

  private static func hasPSDLayers(_ data: Data) -> Bool {
    let isLarge = integer(in: data, at: 4, bytes: 2, isLittleEndian: false) == 2
    // The header is followed by the color mode data and the image resources.
    var position = 26
    for _ in 0..<2 {
      guard let length = integer(in: data, at: position, bytes: 4, isLittleEndian: false)
      else { return false }
      position += 4 + length
    }
    // The section with the layers and, inside it, the layers.
    let size = isLarge ? 8 : 4
    guard
      let section = integer(in: data, at: position, bytes: size, isLittleEndian: false),
      section > 0,
      let layers = integer(in: data, at: position + size, bytes: size, isLittleEndian: false)
    else { return false }
    // With 16 bits, the layers are in a block after two empty lengths.
    return layers > 0
      || data.range(
        of: Data("Lr16".utf8), in: range(from: position, count: section, in: data)) != nil
  }

  private static func hasTIFFLayers(_ data: Data) -> Bool {
    let isLittleEndian = data.starts(with: Data("II".utf8))
    guard isLittleEndian || data.starts(with: Data("MM".utf8)),
      integer(in: data, at: 2, bytes: 2, isLittleEndian: isLittleEndian) == 42,
      let directory = integer(in: data, at: 4, bytes: 4, isLittleEndian: isLittleEndian),
      let count = integer(in: data, at: directory, bytes: 2, isLittleEndian: isLittleEndian)
    else { return false }
    return (0..<count).contains {
      integer(in: data, at: directory + 2 + $0 * 12, bytes: 2, isLittleEndian: isLittleEndian)
        == photoshopLayersTag
    }
  }

  private static let photoshopLayersTag = 37724

  private static func range(from position: Int, count: Int, in data: Data) -> Range<Data.Index> {
    let start = data.startIndex + position
    return start..<start + min(count, data.count - position)
  }

  private static func integer(
    in data: Data, at position: Int, bytes: Int, isLittleEndian: Bool
  ) -> Int? {
    guard position >= 0, position <= data.count - bytes else { return nil }
    let values = data[range(from: position, count: bytes, in: data)]
    let ordered = isLittleEndian ? Array(values.reversed()) : Array(values)
    return Int(exactly: ordered.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
  }
}
