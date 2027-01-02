import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Decodes photos into RGBA16 and encodes denoised buffers back out.
enum PhotoCodec {
  /// RGBA16 in host (little-endian) byte order. Core Graphics treats 16-bit samples as
  /// big-endian unless told otherwise, while the engine reads native `UInt16`.
  private static let bitmapInfo =
    CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
  private static let opaqueBitmapInfo =
    CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue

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

  static let psd = UTType("com.adobe.photoshop-image")!

  /// Encode back to PNG, TIFF or PSD (8 or 16-bit), HEIC (8 or 10-bit) or JPEG (8-bit). When
  /// `propertiesPlist` is given, the original photo's metadata is inherited
  /// with the orientation forced to upright (1).
  static func encodePNG(
    _ buffer: PhotoBuffer, bitDepth: Int = 16, propertiesPlist: Data? = nil
  ) throws -> Data {
    try encode(buffer, type: .png, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
  }

  static func encodeJPEG(_ buffer: PhotoBuffer, propertiesPlist: Data? = nil) throws -> Data {
    try encode(buffer, type: .jpeg, bitDepth: 16, propertiesPlist: propertiesPlist)
  }

  /// Not compressed: that saves 5% at best, and some apps cannot read it.
  static func encodeTIFF(
    _ buffer: PhotoBuffer, bitDepth: Int = 16, propertiesPlist: Data? = nil
  ) throws -> Data {
    try encode(buffer, type: .tiff, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
  }

  /// One flat image, without layers.
  static func encodePSD(
    _ buffer: PhotoBuffer, bitDepth: Int = 16, propertiesPlist: Data? = nil
  ) throws -> Data {
    try encode(buffer, type: psd, bitDepth: bitDepth, propertiesPlist: propertiesPlist)
  }

  static func encodeHEIC(
    _ buffer: PhotoBuffer, bitDepth: Int = 10, propertiesPlist: Data? = nil
  ) throws -> Data {
    let image = CIImage(cgImage: try exportImage(buffer, bitDepth: bitDepth))
      .settingProperties(exportProperties(from: propertiesPlist) ?? [:])
    let quality = CIImageRepresentationOption(
      rawValue: kCGImageDestinationLossyCompressionQuality as String)
    let context = CIContext(options: [.cacheIntermediates: false])
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    if bitDepth > 8 {
      return try context.heif10Representation(
        of: image, colorSpace: colorSpace, options: [quality: 0.9])
    }
    guard
      let data = context.heifRepresentation(
        of: image, format: .RGBA8, colorSpace: colorSpace, options: [quality: 0.9])
    else {
      throw EngineError.processing(String(localized: "The photo could not be written."))
    }
    return data
  }

  /// Without an alpha channel, which would make the files larger, unless the
  /// photo is transparent somewhere.
  private static func exportImage(_ buffer: PhotoBuffer, bitDepth: Int) throws -> CGImage {
    var pixels = buffer.pixels
    let isOpaque = pixels.withUnsafeBufferPointer { samples in
      stride(from: 3, to: samples.count, by: 4).allSatisfy { samples[$0] == .max }
    }
    let image = makeContext(
      width: buffer.width, height: buffer.height, pixels: &pixels, isOpaque: isOpaque)?
      .makeImage()
    guard let image = bitDepth > 8 ? image : image.flatMap(eightBit) else {
      throw EngineError.processing(
        String(localized: "The denoised photo could not be prepared for export."))
    }
    return image
  }

  private static func eightBit(_ image: CGImage) -> CGImage? {
    let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: image.alphaInfo.rawValue)
    context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context?.makeImage()
  }

  /// Encodes with all metadata of another file, which includes the XMP fields
  /// that properties leave out.
  static func encode(
    _ buffer: PhotoBuffer, type: UTType, bitDepth: Int, metadata: CGImageMetadata?
  ) throws -> Data {
    let image = try exportImage(buffer, bitDepth: bitDepth)
    let copy = metadata.flatMap(CGImageMetadataCreateMutableCopy)
    if let copy {
      CGImageMetadataSetValueWithPath(copy, nil, "tiff:Orientation" as CFString, "1" as CFString)
      // These describe the old pixels.
      for path in ["tiff:Compression", "exif:ColorSpace", "photoshop:ICCProfile"] {
        CGImageMetadataRemoveTagWithPath(copy, nil, path as CFString)
      }
    }
    return try write(type: type) { destination in
      let options =
        type == .tiff
        ? [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]] : [:]
      CGImageDestinationAddImageAndMetadata(destination, image, copy, options as CFDictionary)
    }
  }

  private static func encode(
    _ buffer: PhotoBuffer,
    type: UTType,
    bitDepth: Int,
    propertiesPlist: Data?
  ) throws -> Data {
    let image = try exportImage(buffer, bitDepth: bitDepth)
    var properties = exportProperties(from: propertiesPlist)
    if type == .tiff {
      // The original may name a compression that does not suit the pixels.
      var tiff = properties?[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
      tiff[kCGImagePropertyTIFFCompression as String] = 1
      properties = properties ?? [:]
      properties?[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    return try write(type: type) {
      CGImageDestinationAddImage($0, image, properties as CFDictionary?)
    }
  }

  private static func write(
    type: UTType, adding addImage: (CGImageDestination) -> Void
  ) throws -> Data {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
    else {
      throw EngineError.processing(
        String(localized: "The export destination could not be created."))
    }
    addImage(destination)
    guard CGImageDestinationFinalize(destination) else {
      throw EngineError.processing(String(localized: "The photo could not be written."))
    }
    return data as Data
  }

  /// Restores serialized photo metadata for export. Pixels are written
  /// upright, so the stored orientation is forced to 1.
  private static func exportProperties(from plist: Data?) -> [String: Any]? {
    guard let plist,
      var properties = try? PropertyListSerialization.propertyList(
        from: plist, options: [], format: nil) as? [String: Any]
    else { return nil }
    properties[kCGImagePropertyOrientation as String] = 1
    if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
      tiff[kCGImagePropertyTIFFOrientation as String] = 1
      properties[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    return properties
  }

  static func makeContext(
    width: Int,
    height: Int,
    pixels: inout [UInt16],
    isOpaque: Bool = false
  ) -> CGContext? {
    pixels.withUnsafeBytes { raw in
      CGContext(
        data: UnsafeMutableRawPointer(mutating: raw.baseAddress),
        width: width,
        height: height,
        bitsPerComponent: 16,
        bytesPerRow: width * 8,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: isOpaque ? opaqueBitmapInfo : bitmapInfo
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
