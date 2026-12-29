import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

#if canImport(UIKit)
  import UIKit
#endif

/// Selected EXIF values shown next to a loaded photo.
struct PhotoExif: Equatable, Sendable {
  var iso: Int?
  var exposureTime: Double?
  var fNumber: Double?
  var focalLength: Double?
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
}

/// Loads RAW and still-image photos with the same logic as Astrux.
///
/// RAW is detected via `UTType(filenameExtension:)?.conforms(to: .rawImage)`,
/// never by comparing extensions, so DNG (including ProRAW) counts as RAW.
/// RAW files are developed with default settings only: ImageIO with a type
/// hint on macOS, `CIRAWFilter` with untouched defaults on iOS. EXIF
/// orientation is applied exactly once, here, by
/// `CIImage.oriented(forExifOrientation:)`; exported pixels are upright and
/// written with `kCGImagePropertyOrientation = 1`.
enum PhotoLoader {
  private static let context = CIContext(options: [.cacheIntermediates: false])

  /// Decodes photo data into a ``PhotoSource``.
  ///
  /// - Parameters:
  ///   - data: Raw file contents.
  ///   - filename: Original filename including extension. The extension is
  ///     required for RAW detection and the ImageIO type hint.
  static func load(data: Data, filename: String? = nil) throws -> PhotoSource {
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

      let image: CGImage
      #if canImport(UIKit)
        if let type, isRAW {
          // CIRAWFilter output is already upright; keep it untouched.
          image = try decodeRaw(data: data, type: type)
        } else {
          guard let uiImage = UIImage(data: data), let unrotated = uiImage.cgImage else {
            throw decodeFailed
          }
          image = try oriented(unrotated, orientation: orientation)
        }
      #else
        // RAW and non-RAW take the same ImageIO path on macOS; the type hint
        // in `hintOptions` selects the RAW decoder with default settings.
        guard let unrotated = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
          throw decodeFailed
        }
        image = try oriented(unrotated, orientation: orientation)
      #endif

      let buffer = try PhotoCodec.buffer(from: image)
      return PhotoSource(
        buffer: buffer,
        exifOrientation: orientation,
        exif: exif,
        metadataPlist: metadataPlist,
        filename: filename,
        isRAW: isRAW
      )
    }
  }

  /// Loads from a file, reading large inputs with `Data.mappedIfSafe`.
  static func load(fileAt url: URL) throws -> PhotoSource {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    return try load(data: data, filename: url.lastPathComponent)
  }

  /// Whether files with this extension are treated as camera RAW.
  static func isRaw(filenameExtension: String) -> Bool {
    UTType(filenameExtension: filenameExtension)?.conforms(to: .rawImage) == true
  }

  #if canImport(UIKit)
    /// Decodes a RAW with `CIRAWFilter` at default settings; nothing is
    /// customized. The output is already upright, so EXIF orientation must
    /// not be applied a second time.
    private static func decodeRaw(data: Data, type: UTType) throws -> CGImage {
      guard
        let filter = CIRAWFilter(imageData: data, identifierHint: type.identifier),
        let image = filter.outputImage,
        !image.extent.isEmpty, !image.extent.isInfinite,
        let rendered = context.createCGImage(
          image, from: image.extent.integral, format: .RGBA16, colorSpace: image.colorSpace)
      else { throw decodeFailed }
      return rendered
    }
  #endif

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
  /// Extracts ISO, exposure time, F-number and focal length, matching Astrux.
  init?(properties: [String: Any]) {
    guard let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] else {
      return nil
    }
    self.init(
      iso: (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Any])?.compactMap {
        ($0 as? NSNumber)?.intValue
      }.first,
      exposureTime: exif[kCGImagePropertyExifExposureTime as String] as? Double,
      fNumber: exif[kCGImagePropertyExifFNumber as String] as? Double,
      focalLength: exif[kCGImagePropertyExifFocalLength as String] as? Double
    )
  }
}
