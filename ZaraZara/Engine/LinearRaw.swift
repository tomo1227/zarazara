import Foundation

/// Locates the values in an uncompressed linear DNG file, which has all three
/// colors of the sensor in every pixel. X-Trans files and Apple ProRAW are
/// converted to such files for export.
struct LinearRaw {
  let width: Int
  let height: Int
  let black: SIMD3<Float>
  let white: SIMD3<Float>
  /// The values of a gray surface, relative to each other.
  private let neutral: SIMD3<Float>
  private let strips: SensorStrips

  init(data: Data) throws {
    let file = try TIFFFile(data: data)
    let neutral = file.directories.compactMap { Self.color($0[50728]) }.first
    let photos = file.directories.compactMap {
      try? LinearRaw(directory: $0, file: file, neutral: neutral ?? SIMD3(repeating: 1))
    }
    guard let largest = photos.max(by: { $0.width * $0.height < $1.width * $1.height }) else {
      throw RawMosaic.unsupported
    }
    self = largest
  }

  private init(
    directory: TIFFFile.Directory, file: TIFFFile, neutral: SIMD3<Float>
  ) throws {
    let isUncompressed =
      directory[262] == [34892] && directory[259] == [1] && directory[277] == [3]
      && directory[258] == [16, 16, 16] && (directory[284] ?? [1]) == [1]
      && (directory[339] ?? [1]).allSatisfy { $0 == 1 } && directory[50712] == nil
    guard isUncompressed, let width = directory[256]?.first, let height = directory[257]?.first,
      width > 0, height > 0, (directory[50713] ?? [1, 1]) == [1, 1],
      let black = Self.color(directory[50714] ?? [0]),
      let white = Self.color(directory[50717] ?? [65535]), all(black .< white),
      all(neutral .> 0)
    else { throw RawMosaic.unsupported }
    self.width = Int(width)
    self.height = Int(height)
    self.black = black
    self.white = white
    self.neutral = neutral
    strips = try SensorStrips(
      directory: directory, file: file, size: self.width * self.height * 6)
  }

  /// One value stands for all colors.
  private static func color(_ values: [Double]?) -> SIMD3<Float>? {
    guard let values, values.count == 1 || values.count == 3 else { return nil }
    return SIMD3(Float(values[0]), Float(values[values.count / 2]), Float(values[values.count - 1]))
  }

  func values(in data: Data) -> [UInt16] { strips.values(in: data) }

  func replace(_ values: [UInt16], in data: inout Data) { strips.replace(values, in: &data) }

  // MARK: - Denoising

  /// Changes the values with `denoise`, which gets them as a photo that the
  /// algorithms for developed photos work on.
  func denoise(_ values: inout [UInt16], with denoise: (PhotoBuffer) throws -> PhotoBuffer) throws {
    let encoding = Encoding(self, values: values)
    var photo = PhotoBuffer(
      width: width, height: height, pixels: [UInt16](repeating: .max, count: width * height * 4))
    let before = encoding.encode(values, into: &photo.pixels)
    // Large photos would need too much memory on an iPhone with both.
    values = []
    photo = try denoise(photo)
    let after = encoding.mean(of: photo.pixels)
    values = encoding.decode(photo.pixels, adding: before - after)
  }

  /// Balances the colors and takes the square root. That makes the noise,
  /// which grows with the brightness, about the same everywhere.
  private struct Encoding {
    let (width, height): (Int, Int)
    let black: SIMD3<Float>
    /// From the values to balanced ones up to 1.
    let scale: SIMD3<Float>
    /// Keeps noise below black, which would brighten dark areas if cut off.
    let offset: Float

    init(_ photo: LinearRaw, values: [UInt16]) {
      (width, height) = (photo.width, photo.height)
      black = photo.black
      scale = photo.neutral.min() / photo.neutral / (photo.white - photo.black)
      var samples: [Float] = []
      for pixel in stride(from: 0, to: width * height, by: max(width * height / 100_003, 1)) {
        let value = SIMD3(values[pixel * 3], values[pixel * 3 + 1], values[pixel * 3 + 2])
        samples.append(((SIMD3<Float>(value) - black) * scale).min())
      }
      samples.sort()
      offset = max(-samples[samples.count / 1000], 0.001)
    }

    /// Returns the mean of the balanced values.
    func encode(_ values: [UInt16], into pixels: inout [UInt16]) -> SIMD3<Double> {
      pixels.withUnsafeMutableBufferPointer { output in
        nonisolated(unsafe) let output = output
        return values.withUnsafeBufferPointer { input in
          nonisolated(unsafe) let input = input
          return meanOfRows { row in
            var sum = SIMD3<Float>.zero
            for index in row * width..<(row + 1) * width {
              let value = SIMD3(input[index * 3], input[index * 3 + 1], input[index * 3 + 2])
              let balanced = (SIMD3<Float>(value) - black) * scale
              sum += balanced
              let root = ((balanced + offset) / (1 + offset))
                .clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)).squareRoot()
              let encoded = (root * 65535).rounded(.toNearestOrEven)
              for channel in 0..<3 { output[index * 4 + channel] = UInt16(encoded[channel]) }
            }
            return sum
          }
        }
      }
    }

    func mean(of pixels: [UInt16]) -> SIMD3<Double> {
      pixels.withUnsafeBufferPointer { input in
        nonisolated(unsafe) let input = input
        return meanOfRows { row in
          (row * width..<(row + 1) * width).reduce(SIMD3<Float>.zero) { $0 + balanced(input, $1) }
        }
      }
    }

    /// The square of an average is less than the average of squares, so
    /// without adding the `difference` of the means, photos would get darker.
    func decode(_ pixels: [UInt16], adding difference: SIMD3<Double>) -> [UInt16] {
      var values = [UInt16](repeating: 0, count: width * height * 3)
      let difference = SIMD3<Float>(difference)
      values.withUnsafeMutableBufferPointer { output in
        nonisolated(unsafe) let output = output
        pixels.withUnsafeBufferPointer { input in
          nonisolated(unsafe) let input = input
          DispatchQueue.concurrentPerform(iterations: height) { row in
            for index in row * width..<(row + 1) * width {
              let value = ((balanced(input, index) + difference) / scale + black).rounded(
                .toNearestOrEven
              )
              .clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 65535))
              for channel in 0..<3 { output[index * 3 + channel] = UInt16(value[channel]) }
            }
          }
        }
      }
      return values
    }

    private func balanced(_ pixels: UnsafeBufferPointer<UInt16>, _ index: Int) -> SIMD3<Float> {
      let root =
        SIMD3<Float>(
          SIMD3(pixels[index * 4], pixels[index * 4 + 1], pixels[index * 4 + 2])) / 65535
      return root * root * (1 + offset) - offset
    }

    private func meanOfRows(_ sum: @Sendable (Int) -> SIMD3<Float>) -> SIMD3<Double> {
      var sums = [SIMD3<Float>](repeating: .zero, count: height)
      sums.withUnsafeMutableBufferPointer { sums in
        nonisolated(unsafe) let sums = sums
        DispatchQueue.concurrentPerform(iterations: height) { sums[$0] = sum($0) }
      }
      return sums.reduce(SIMD3<Double>.zero) { $0 + SIMD3<Double>($1) } / Double(width * height)
    }
  }
}
