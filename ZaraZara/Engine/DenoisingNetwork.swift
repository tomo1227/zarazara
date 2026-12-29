import Foundation
import Metal
import MetalPerformanceShadersGraph

/// A pretrained convolutional denoiser evaluated on the GPU.
///
/// Both networks come from KAIR (MIT license, see `Models/KAIR-LICENSE.txt`)
/// and are plain stacks of 3x3 convolutions and ReLUs. The weight files are
/// written by `tools/convert_kair_weights.py`.
///
/// An instance is confined to the thread running the engine call.
final class DenoisingNetwork: TileNetwork {
  enum Model: Sendable {
    /// Blind to the noise level; predicts the noise and subtracts it.
    case dncnn
    /// Works at half resolution and takes the noise level as an extra input.
    case ffdnet
  }

  /// Shape of one weight file.
  private struct Stack {
    let file: String
    let layers: Int
    let features: Int
    let inputs: Int
    let outputs: Int

    static let dncnnColor = Stack(
      file: "dncnn_color_blind", layers: 20, features: 64, inputs: 3, outputs: 3)
    static let dncnnGray = Stack(
      file: "dncnn_gray_blind", layers: 20, features: 64, inputs: 1, outputs: 1)
    static let ffdnetColor = Stack(
      file: "ffdnet_color", layers: 12, features: 96, inputs: 13, outputs: 12)
  }

  private let graph = MPSGraph()
  private let queue: MTLCommandQueue
  private let side: Int
  private let pixels: MTLBuffer
  private let sigma: MTLBuffer
  private let feeds: [MPSGraphTensor: MPSGraphTensorData]
  private let output: MPSGraphTensor

  /// `MPSGraph` raises an uncatchable exception on the simulator's GPU.
  static var isSupported: Bool {
    #if targetEnvironment(simulator)
      false
    #else
      true
    #endif
  }

  static var simulatorError: EngineError {
    .processing(
      String(localized: "Neural networks do not run in the simulator. Use a real device."))
  }

  static var gpuError: EngineError {
    .processing(String(localized: "This device has no usable GPU."))
  }

  /// Prepares `model` for square RGB tiles of `side` pixels.
  init(model: Model, side: Int, bundle: Bundle = .main) throws {
    guard Self.isSupported else { throw Self.simulatorError }
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let pixels = device.makeBuffer(length: side * side * 3 * 4, options: .storageModeShared),
      let sigma = device.makeBuffer(length: 4, options: .storageModeShared)
    else { throw Self.gpuError }
    self.queue = queue
    self.side = side
    self.pixels = pixels
    self.sigma = sigma

    let shape = [1, side, side, 3] as [NSNumber]
    let input = graph.placeholder(shape: shape, dataType: .float32, name: "rgb")
    let level = graph.placeholder(shape: [1, 1, 1, 1], dataType: .float32, name: "sigma")
    let image = graph.cast(input, to: .float16, name: "image")
    let result: MPSGraphTensor
    switch model {
    case .dncnn:
      let noise = try Self.convolutions(.dncnnColor, on: image, in: graph, bundle: bundle)
      let color = graph.subtraction(image, noise, name: nil)
      // The color network takes noise shared by all channels for texture, so
      // luma comes from the network trained on gray images.
      let grain = try Self.convolutions(
        .dncnnGray, on: Self.luma(of: image, in: graph), in: graph, bundle: bundle)
      let luma = graph.subtraction(Self.luma(of: image, in: graph), grain, name: nil)
      result = graph.addition(
        color, graph.subtraction(luma, Self.luma(of: color, in: graph), name: nil), name: nil)
    case .ffdnet:
      let blocks = graph.space(
        toDepth2DTensor: image, widthAxis: 2, heightAxis: 1, depthAxis: 3, blockSize: 2,
        usePixelShuffleOrder: true, name: nil)
      let map = graph.broadcast(
        graph.cast(level, to: .float16, name: "level"),
        shape: [1, side / 2, side / 2, 1] as [NSNumber], name: nil)
      let filtered = try Self.convolutions(
        .ffdnetColor, on: graph.concatTensors([blocks, map], dimension: 3, name: nil), in: graph,
        bundle: bundle)
      result = graph.depth(
        toSpace2DTensor: filtered, widthAxis: 2, heightAxis: 1, depthAxis: 3, blockSize: 2,
        usePixelShuffleOrder: true, name: nil)
    }
    output = graph.cast(result, to: .float32, name: "output")
    var feeds = [input: MPSGraphTensorData(pixels, shape: shape, dataType: .float32)]
    if model == .ffdnet {
      feeds[level] = MPSGraphTensorData(sigma, shape: [1, 1, 1, 1], dataType: .float32)
    }
    self.feeds = feeds
  }

  /// Denoises interleaved RGB values in place.
  func denoise(_ rgb: UnsafeMutablePointer<Float>, sigma level: Float) -> Bool {
    autoreleasepool {
      pixels.contents().copyMemory(from: rgb, byteCount: pixels.length)
      sigma.contents().storeBytes(of: level, as: Float.self)
      let results = graph.run(
        with: queue, feeds: feeds, targetTensors: [output], targetOperations: nil)
      guard let result = results[output] else { return false }
      result.mpsndarray().readBytes(rgb, strideBytes: nil)
      return true
    }
  }

  private static func luma(of rgb: MPSGraphTensor, in graph: MPSGraph) -> MPSGraphTensor {
    let weights = [Float](arrayLiteral: 0.299, 0.587, 0.114)
    let constant = graph.constant(
      weights.withUnsafeBytes { Data($0) }, shape: [1, 1, 1, 3], dataType: .float32)
    return graph.reductionSum(
      with: graph.multiplication(rgb, graph.cast(constant, to: .float16, name: "luma"), name: nil),
      axis: 3, name: nil)
  }

  private static func convolutions(
    _ stack: Stack, on input: MPSGraphTensor, in graph: MPSGraph, bundle: Bundle
  ) throws -> MPSGraphTensor {
    var reader = try WeightReader(file: stack.file, bundle: bundle)
    guard
      let descriptor = MPSGraphConvolution2DOpDescriptor(
        strideInX: 1, strideInY: 1, dilationRateInX: 1, dilationRateInY: 1, groups: 1,
        paddingStyle: .TF_SAME, dataLayout: .NHWC, weightsLayout: .OIHW)
    else { throw WeightReader.invalid }
    var tensor = input
    for layer in 0..<stack.layers {
      let isLast = layer == stack.layers - 1
      let inputs = layer == 0 ? stack.inputs : stack.features
      let outputs = isLast ? stack.outputs : stack.features
      let kernel = graph.constant(
        try reader.next(outputs * inputs * 9), shape: [outputs, inputs, 3, 3] as [NSNumber],
        dataType: .float32)
      let bias = graph.constant(
        try reader.next(outputs), shape: [1, 1, 1, outputs] as [NSNumber], dataType: .float32)
      tensor = graph.convolution2D(
        tensor, weights: graph.cast(kernel, to: .float16, name: "kernel"), descriptor: descriptor,
        name: nil)
      tensor = graph.addition(tensor, graph.cast(bias, to: .float16, name: "bias"), name: nil)
      if !isLast { tensor = graph.reLU(with: tensor, name: nil) }
    }
    guard reader.isAtEnd else { throw WeightReader.invalid }
    return tensor
  }
}

/// Reads consecutive little-endian arrays of numbers from a bundled file.
struct WeightReader {
  private let data: Data
  private var offset = 0

  init(file: String, bundle: Bundle) throws {
    guard let url = bundle.url(forResource: file, withExtension: "weights"),
      let data = try? Data(contentsOf: url)
    else {
      throw EngineError.processing(String(localized: "The model file is missing."))
    }
    self.data = data
  }

  static var invalid: EngineError {
    .processing(String(localized: "The model file is damaged."))
  }

  var isAtEnd: Bool { offset == data.count }

  /// `size` is the number of bytes per value: 4 for float32, 2 for float16.
  mutating func next(_ count: Int, size: Int = 4) throws -> Data {
    let end = offset + count * size
    guard end <= data.count else { throw Self.invalid }
    defer { offset = end }
    return data.subdata(in: offset..<end)
  }
}
