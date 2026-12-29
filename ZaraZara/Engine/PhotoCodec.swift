import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Decodes photos into RGBA16 and encodes denoised buffers back out.
enum PhotoCodec {
  /// RGBA16 in host (little-endian) byte order. Core Graphics treats 16-bit samples as
  /// big-endian unless told otherwise, while the engine reads native `UInt16`.
  private static let bitmapInfo =
    CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue

  /// Decode an image as 16-bpc straight-alpha sRGB RGBA, the engine's format.
  static func decode(data: Data) throws -> PhotoBuffer {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(
        source, 0,
        [
          kCGImageSourceShouldCache: false
        ] as CFDictionary)
    else {
      throw EngineError.processing(String(localized: "The photo could not be decoded."))
    }
    return try buffer(from: image)
  }

  /// Rasterizes a decoded image into the engine's RGBA16 format.
  static func buffer(from image: CGImage) throws -> PhotoBuffer {
    let width = image.width
    let height = image.height
    var pixels = [UInt16](repeating: 0, count: width * height * 4)
    let success = pixels.withUnsafeMutableBytes { buffer in
      guard
        let context = CGContext(
          data: buffer.baseAddress,
          width: width,
          height: height,
          bitsPerComponent: 16,
          bytesPerRow: width * 8,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: bitmapInfo
        )
      else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard success else {
      throw EngineError.processing(String(localized: "The photo could not be decoded."))
    }
    return PhotoBuffer(width: width, height: height, pixels: pixels)
  }

  /// Encode back to PNG (16-bit capable) or JPEG (8-bit). When
  /// `propertiesPlist` is given, the original photo's metadata is inherited
  /// with the orientation forced to upright (1).
  static func encodePNG(_ buffer: PhotoBuffer, propertiesPlist: Data? = nil) throws -> Data {
    try encode(buffer, type: .png, propertiesPlist: propertiesPlist)
  }

  static func encodeJPEG(_ buffer: PhotoBuffer, propertiesPlist: Data? = nil) throws -> Data {
    try encode(buffer, type: .jpeg, propertiesPlist: propertiesPlist)
  }

  private static func encode(
    _ buffer: PhotoBuffer,
    type: UTType,
    propertiesPlist: Data?
  ) throws -> Data {
    var pixels = buffer.pixels
    let image = makeContext(width: buffer.width, height: buffer.height, pixels: &pixels)?
      .makeImage()
    guard let image else {
      throw EngineError.processing(
        String(localized: "The denoised photo could not be prepared for export."))
    }
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
    else {
      throw EngineError.processing(
        String(localized: "The export destination could not be created."))
    }
    CGImageDestinationAddImage(destination, image, exportProperties(from: propertiesPlist))
    guard CGImageDestinationFinalize(destination) else {
      throw EngineError.processing(String(localized: "The photo could not be written."))
    }
    return data as Data
  }

  /// Restores serialized photo metadata for export. Pixels are written
  /// upright, so the stored orientation is forced to 1.
  private static func exportProperties(from plist: Data?) -> CFDictionary? {
    guard let plist,
      var properties = try? PropertyListSerialization.propertyList(
        from: plist, options: [], format: nil) as? [String: Any]
    else { return nil }
    properties[kCGImagePropertyOrientation as String] = 1
    if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
      tiff[kCGImagePropertyTIFFOrientation as String] = 1
      properties[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    return properties as CFDictionary
  }

  static func makeContext(
    width: Int,
    height: Int,
    pixels: inout [UInt16]
  ) -> CGContext? {
    pixels.withUnsafeBytes { raw in
      CGContext(
        data: UnsafeMutableRawPointer(mutating: raw.baseAddress),
        width: width,
        height: height,
        bitsPerComponent: 16,
        bytesPerRow: width * 8,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: bitmapInfo
      )
    }
  }
}

extension PhotoBuffer {
  /// Render the buffer for on-screen display.
  var displayImage: CGImage? {
    var pixels = pixels
    return PhotoCodec.makeContext(width: width, height: height, pixels: &pixels)?.makeImage()
  }
}
