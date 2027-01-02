import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Selected EXIF values shown next to a loaded photo.
struct PhotoExif: Equatable, Sendable {
  var iso: Int?
  var exposureTime: Double?
  var fNumber: Double?
  var focalLength: Double?
  /// The camera model.
  var camera: String?
}

/// A photo loaded by ``PhotoLoader``: the working raster plus the metadata
/// needed to display and export it.
struct PhotoSource: Sendable {
  /// Working raster in straight-alpha RGBA16 sRGB, the engine's format.
  /// Pixels are upright and normalized to a (0, 0) origin.
  let buffer: PhotoBuffer
  /// EXIF orientation (1-8) as stored in the file. The raster is already
  /// rotated, so this is informational only.
  let exifOrientation: Int
  /// Selected EXIF values for display.
  let exif: PhotoExif?
  /// Serialized image properties, restored on export so the original EXIF is
  /// inherited (with the orientation forced to upright).
  let metadataPlist: Data?
  /// Original filename including extension, when known.
  let filename: String?
  /// Whether the input was decoded as camera RAW.
  let isRAW: Bool
  /// The version that developed the RAW file. Develop it again with the same
  /// one to compare or mix the two.
  let rawDecoder: CIRAWDecoderVersion?
}

/// Loads RAW and still-image photos with the same logic as Astrux.
///
/// RAW is detected via `UTType(filenameExtension:)?.conforms(to: .rawImage)`,
/// never by comparing extensions, so DNG (including ProRAW) counts as RAW.
/// RAW files are developed by `CIRAWFilter` with version 9 of Apple's decoder
/// where it is available, and default settings otherwise; the filter also
/// applies EXIF orientation. For other photos it is applied exactly once,
/// here, by `CIImage.oriented(forExifOrientation:)`; exported pixels are
/// upright and written with `kCGImagePropertyOrientation = 1`.
enum PhotoLoader {
  private static let context = CIContext(options: [.cacheIntermediates: false])

  /// Decodes photo data into a ``PhotoSource``.
  ///
  /// - Parameters:
  ///   - data: Raw file contents.
  ///   - filename: Original filename including extension. The extension is
  ///     required for RAW detection and the ImageIO type hint.
  ///   - rawDecoder: The version from ``rawDecoder(forFileAt:)``, which also
  ///     makes sure that its resources are there.
  static func load(
    data: Data, filename: String? = nil, rawDecoder: CIRAWDecoderVersion? = nil
  ) throws -> PhotoSource {
    try autoreleasepool {
      let fileExtension = (filename as NSString?)?.pathExtension
      let type = fileExtension.flatMap { UTType(filenameExtension: $0) }
      let isRAW = type?.conforms(to: .rawImage) == true
      let hintOptions: CFDictionary?
      if let type, isRAW {
        hintOptions = [kCGImageSourceTypeIdentifierHint: type.identifier] as CFDictionary
      } else {
        hintOptions = nil
      }

      guard let source = CGImageSourceCreateWithData(data as CFData, hintOptions) else {
        throw decodeFailed
      }
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
      let orientation =
        (properties?[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
      let exif = properties.flatMap(PhotoExif.init(properties:))
      let metadataPlist = properties.flatMap {
        try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
      }

      let buffer: PhotoBuffer
      var usedDecoder: CIRAWDecoderVersion?
      if let type, isRAW {
        (buffer, usedDecoder) = try decodeRaw(data: data, type: type, decoder: rawDecoder)
      } else {
        guard let unrotated = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
          throw decodeFailed
        }
        buffer = try PhotoCodec.buffer(from: oriented(unrotated, orientation: orientation))
      }

      return PhotoSource(
        buffer: buffer,
        exifOrientation: orientation,
        exif: exif,
        metadataPlist: metadataPlist,
        filename: filename,
        isRAW: isRAW,
        rawDecoder: usedDecoder
      )
    }
  }

  /// Loads from a file, reading large inputs with `Data.mappedIfSafe`.
  static func load(
    fileAt url: URL, rawDecoder: CIRAWDecoderVersion? = nil
  ) throws -> PhotoSource {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    return try load(data: data, filename: url.lastPathComponent, rawDecoder: rawDecoder)
  }

  /// Whether files with this extension are treated as camera RAW.
  static func isRaw(filenameExtension: String) -> Bool {
    UTType(filenameExtension: filenameExtension)?.conforms(to: .rawImage) == true
  }

  /// The filename a photo should be stored under, for RAW detection.
  ///
  /// The iOS photo picker hands over the untouched RAW file but names it
  /// `.jpeg`, so the contents decide when the extension is not a RAW one.
  static func storageName(forFileAt url: URL) -> String {
    let name = url.lastPathComponent
    guard !isRaw(filenameExtension: url.pathExtension),
      let rawExtension = rawExtension(fromContentsOf: url)
    else { return name }
    return url.deletingPathExtension().lastPathComponent + "." + rawExtension
  }

  /// Most RAW formats look like plain TIFF to ImageIO. It only finds an image
  /// in them when the type hint names the right format.
  private static func rawExtension(fromContentsOf url: URL) -> String? {
    let identifiers = CGImageSourceCopyTypeIdentifiers() as? [String] ?? []
    for identifier in identifiers {
      guard let type = UTType(identifier), type.conforms(to: .rawImage),
        let filenameExtension = type.preferredFilenameExtension,
        isRaw(filenameExtension: filenameExtension),
        let source = CGImageSourceCreateWithURL(
          url as CFURL, [kCGImageSourceTypeIdentifierHint: identifier] as CFDictionary),
        // The hint is ignored for files that are clearly something else.
        CGImageSourceGetType(source) as String? == identifier,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
        properties[kCGImagePropertyPixelWidth as String] != nil
      else { continue }
      return filenameExtension
    }
    return nil
  }

  /// The upright preview that the camera stored in a RAW file, to show while
  /// the file is developed. `nil` for other files and for tiny previews.
  @concurrent
  static func embeddedPreview(ofFileAt url: URL) async -> CGImage? {
    guard isRaw(filenameExtension: url.pathExtension),
      let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let preview = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          // Making one would develop the file.
          kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: 2048,
        ] as CFDictionary),
      max(preview.width, preview.height) >= 1000
    else { return nil }
    return preview
  }

  /// The decoder version to develop a RAW file with, or `nil` for other files.
  ///
  /// Version 9 keeps dark areas of high-ISO photos neutral, where version 8
  /// turns them magenta. Core Image does not select it by default, and it may
  /// have to download resources first. Without them the version before it is used.
  static func rawDecoder(forFileAt url: URL) async throws -> CIRAWDecoderVersion? {
    guard isRaw(filenameExtension: url.pathExtension),
      let type = UTType(filenameExtension: url.pathExtension),
      let filter = CIRAWFilter(
        imageData: try Data(contentsOf: url, options: .mappedIfSafe),
        identifierHint: type.identifier)
    else { return nil }
    let preferred = preferredDecoder(of: filter)
    guard version9.contains(preferred) else { return preferred }
    filter.decoderVersion = preferred
    // The simulator lists version 9 for Apple ProRAW but gets no image from it.
    if await downloadResources(for: filter), filter.outputImage != nil { return preferred }
    try Task.checkCancellation()
    return filter.supportedDecoderVersions.last { !version9.contains($0) } ?? preferred
  }

  private static let version9: [CIRAWDecoderVersion] = [.version9, .version9DNG]

  private static func preferredDecoder(of filter: CIRAWFilter) -> CIRAWDecoderVersion {
    filter.supportedDecoderVersions.last { version9.contains($0) } ?? filter.decoderVersion
  }

  /// Returns at once when the resources are already there.
  private static func downloadResources(for filter: CIRAWFilter) async -> Bool {
    await withCheckedContinuation { continuation in
      _ = filter.downloadResources(timeout: 60) { error in
        continuation.resume(returning: error == nil)
      }
    }
  }

  /// Decodes a RAW with `CIRAWFilter`; only the decoder version is chosen. The
  /// output is already upright, so EXIF orientation must not be applied a
  /// second time. Rendering straight into the buffer saves a copy of the photo.
  private static func decodeRaw(
    data: Data, type: UTType, decoder: CIRAWDecoderVersion?
  ) throws -> (buffer: PhotoBuffer, decoder: CIRAWDecoderVersion) {
    guard let filter = CIRAWFilter(imageData: data, identifierHint: type.identifier) else {
      throw decodeFailed
    }
    let decoder = decoder ?? preferredDecoder(of: filter)
    filter.decoderVersion = decoder
    guard let image = filter.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else {
      throw decodeFailed
    }
    let bounds = image.extent.integral
    let (width, height) = (Int(bounds.width), Int(bounds.height))
    var pixels = [UInt16](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes { bytes in
      guard let base = bytes.baseAddress else { return }
      context.render(
        image, toBitmap: base, rowBytes: width * 8, bounds: bounds, format: .RGBA16,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
    // Failing to render only leaves the pixels as they were, without opacity.
    guard pixels.last == .max else { throw decodeFailed }
    return (PhotoBuffer(width: width, height: height, pixels: pixels), decoder)
  }

  /// Applies EXIF orientation exactly once and normalizes the extent origin
  /// to (0, 0).
  private static func oriented(_ image: CGImage, orientation: Int) throws -> CGImage {
    guard (2...8).contains(orientation) else { return image }
    let rotated = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
    let extent = rotated.extent.integral
    let normalized = rotated.transformed(
      by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    guard
      let rendered = context.createCGImage(
        normalized, from: normalized.extent, format: .RGBA16, colorSpace: normalized.colorSpace)
    else { throw decodeFailed }
    return rendered
  }

  private static var decodeFailed: EngineError {
    EngineError.processing(String(localized: "The photo could not be decoded."))
  }
}

extension PhotoExif {
  /// Short exposures as the fraction cameras show, such as 1/250.
  var shutterSpeedText: String? {
    guard let exposureTime, exposureTime > 0 else { return nil }
    return exposureTime < 0.3
      ? "1/\(Int((1 / exposureTime).rounded()))" : Self.short(exposureTime)
  }

  var apertureText: String? { fNumber.map { "f/\(Self.short($0))" } }

  var focalLengthText: String? { focalLength.map { "\(Self.short($0)) mm" } }

  /// The known values as short texts.
  var texts: [String] {
    [
      iso.map { "ISO \($0)" }, shutterSpeedText.map { "\($0) s" }, apertureText, focalLengthText,
    ].compactMap(\.self)
  }

  private static func short(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...1)))
  }

  /// Reads the values without decoding the photo.
  init?(fileAt url: URL) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    else { return nil }
    self.init(properties: properties)
  }

  /// Extracts ISO, exposure time, F-number and focal length, matching Astrux,
  /// and the camera model.
  init?(properties: [String: Any]) {
    guard let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] else {
      return nil
    }
    let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    let camera = (tiff?[kCGImagePropertyTIFFModel as String] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.init(
      iso: (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Any])?.compactMap {
        ($0 as? NSNumber)?.intValue
      }.first,
      exposureTime: exif[kCGImagePropertyExifExposureTime as String] as? Double,
      fNumber: exif[kCGImagePropertyExifFNumber as String] as? Double,
      focalLength: exif[kCGImagePropertyExifFocalLength as String] as? Double,
      camera: camera?.isEmpty == false ? camera : nil
    )
  }
}
