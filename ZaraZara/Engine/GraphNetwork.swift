import Foundation
import Metal
import MetalPerformanceShadersGraph

/// Evaluates tiles for the Rust engine.
protocol TileNetwork {
  /// Denoises one interleaved tile in place.
  func denoise(_ values: UnsafeMutablePointer<Float>, sigma: Float) -> Bool
}

/// A compiled graph with its input buffers, evaluated on the GPU only.
///
/// `MPSGraph.run` compiles with optimization level 1, which may move layers to
/// the Neural Engine. On an iPhone, DnCNN and FFDNet then hang or iOS kills the
/// app at the first tiles of a photo. Level 0 stays on the GPU.
struct GPUExecutable {
  private let executable: MPSGraphExecutable
  private let queue: MTLCommandQueue
  private let inputs: [MPSGraphTensorData]

  init(
    graph: MPSGraph, queue: MTLCommandQueue, feeds: [MPSGraphTensor: MPSGraphTensorData],
    output: MPSGraphTensor
  ) throws {
    let descriptor = MPSGraphCompilationDescriptor()
    descriptor.optimizationLevel = .level0
    executable = graph.compile(
      with: MPSGraphDevice(mtlDevice: queue.device),
      feeds: feeds.mapValues { MPSGraphShapedType(shape: $0.shape, dataType: $0.dataType) },
      targetTensors: [output], targetOperations: nil, compilationDescriptor: descriptor)
    // The executable takes its inputs in an order of its own.
    inputs = (executable.feedTensors ?? []).compactMap { feeds[$0] }
    guard inputs.count == feeds.count else { throw DenoisingNetwork.gpuError }
    self.queue = queue
  }

  /// Evaluates the graph and copies its output to `values`.
  func run(into values: UnsafeMutablePointer<Float>) -> Bool {
    let results = executable.run(
      with: queue, inputs: inputs, results: nil, executionDescriptor: nil)
    guard let result = results.first else { return false }
    result.mpsndarray().readBytes(values, strideBytes: nil)
    return true
  }
}

/// A network with bundled half-precision weights, evaluated on the GPU. The
/// weight files are written by `tools/convert_kair_weights.py --half`.
///
/// An instance is confined to the thread running the engine call.
final class GraphNetwork: TileNetwork {
  /// What goes into a network besides its weights.
  struct Input {
    let side: Int
    let channels: Int
    /// Whether the network takes one noise level for the whole tile.
    let hasLevel: Bool
  }

  private let graph = MPSGraph()
  private let values: MTLBuffer
  private let level: MTLBuffer
  private let executable: GPUExecutable

  /// `body` adds the layers, given the tile and the noise level.
  init(
    file: String, input: Input, bundle: Bundle = .main,
    body: (inout NetworkBuilder, MPSGraphTensor, MPSGraphTensor) throws -> MPSGraphTensor
  ) throws {
    guard DenoisingNetwork.isSupported else { throw DenoisingNetwork.simulatorError }
    let count = input.side * input.side * input.channels
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let values = device.makeBuffer(length: count * 4, options: .storageModeShared),
      let level = device.makeBuffer(length: 4, options: .storageModeShared)
    else { throw DenoisingNetwork.gpuError }
    self.values = values
    self.level = level

    let shape = [1, input.side, input.side, input.channels] as [NSNumber]
    let tile = graph.placeholder(shape: shape, dataType: .float32, name: "tile")
    let sigma = graph.placeholder(shape: [1, 1, 1, 1], dataType: .float32, name: "sigma")
    var builder = NetworkBuilder(
      graph: graph, weights: try WeightReader(file: file, bundle: bundle))
    let result = try body(
      &builder, graph.cast(tile, to: .float16, name: nil),
      graph.cast(sigma, to: .float16, name: nil))
    guard builder.weights.isAtEnd else { throw WeightReader.invalid }
    let output = graph.cast(result, to: .float32, name: "output")
    var feeds = [tile: MPSGraphTensorData(values, shape: shape, dataType: .float32)]
    if input.hasLevel {
      feeds[sigma] = MPSGraphTensorData(level, shape: [1, 1, 1, 1], dataType: .float32)
    }
    executable = try GPUExecutable(graph: graph, queue: queue, feeds: feeds, output: output)
  }

  func denoise(_ tile: UnsafeMutablePointer<Float>, sigma: Float) -> Bool {
    autoreleasepool {
      values.contents().copyMemory(from: tile, byteCount: values.length)
      level.contents().storeBytes(of: sigma, as: Float.self)
      return executable.run(into: tile)
    }
  }
}

/// Adds layers in the order in which the file stores their weights.
struct NetworkBuilder {
  let graph: MPSGraph
  var weights: WeightReader

  struct Layer {
    let kernel: MPSGraphTensor
    let bias: MPSGraphTensor?
    let size: Int
    let groups: Int
  }

  mutating func constant(_ shape: [Int]) throws -> MPSGraphTensor {
    graph.constant(
      try weights.next(shape.reduce(1, *), size: 2), shape: shape as [NSNumber],
      dataType: .float16)
  }

  /// Reads the weights of a convolution, for files that store them in a
  /// different order than they are applied.
  mutating func layer(
    from inputs: Int, to outputs: Int, size: Int = 3, groups: Int = 1, hasBias: Bool = true
  ) throws -> Layer {
    let kernel = try constant([outputs, inputs / groups, size, size])
    let bias = hasBias ? try constant([1, 1, 1, outputs]) : nil
    return Layer(kernel: kernel, bias: bias, size: size, groups: groups)
  }

  func apply(
    _ layer: Layer, to input: MPSGraphTensor, stride: Int = 1
  ) throws -> MPSGraphTensor {
    // Layers of size 2 halve the resolution without any padding.
    let padding = layer.size == 2 ? 0 : layer.size / 2
    let tensor = graph.convolution2D(
      input, weights: layer.kernel,
      descriptor: try descriptor(stride: stride, padding: padding, groups: layer.groups),
      name: nil)
    return layer.bias.map { graph.addition(tensor, $0, name: nil) } ?? tensor
  }

  mutating func convolution(
    _ input: MPSGraphTensor, from inputs: Int, to outputs: Int, size: Int = 3, stride: Int = 1,
    hasBias: Bool = true
  ) throws -> MPSGraphTensor {
    try apply(
      layer(from: inputs, to: outputs, size: size, hasBias: hasBias), to: input, stride: stride)
  }

  /// Doubles the resolution to that of `skip`.
  mutating func upsampling(
    _ input: MPSGraphTensor, from inputs: Int, to outputs: Int, like skip: MPSGraphTensor,
    hasBias: Bool = true
  ) throws -> MPSGraphTensor {
    guard let shape = skip.shape else { throw WeightReader.invalid }
    let kernel = try constant([inputs, outputs, 2, 2])
    let bias = hasBias ? try constant([1, 1, 1, outputs]) : nil
    let tensor = graph.convolutionTranspose2D(
      input, weights: kernel, outputShape: shape,
      descriptor: try descriptor(stride: 2, padding: 0, groups: 1), name: nil)
    return bias.map { graph.addition(tensor, $0, name: nil) } ?? tensor
  }

  /// PyTorch pads both sides, unlike `TF_SAME` for a stride of 2.
  private func descriptor(
    stride: Int, padding: Int, groups: Int
  ) throws -> MPSGraphConvolution2DOpDescriptor {
    guard
      let descriptor = MPSGraphConvolution2DOpDescriptor(
        strideInX: stride, strideInY: stride, dilationRateInX: 1, dilationRateInY: 1,
        groups: groups, paddingLeft: padding, paddingRight: padding, paddingTop: padding,
        paddingBottom: padding, paddingStyle: .explicit, dataLayout: .NHWC, weightsLayout: .OIHW)
    else { throw WeightReader.invalid }
    return descriptor
  }
}
