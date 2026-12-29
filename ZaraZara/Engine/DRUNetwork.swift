import MetalPerformanceShadersGraph

extension GraphNetwork {
  /// DRUNet, a U-Net of residual blocks for RGB photos that takes the noise
  /// level as a fourth channel. Comes from KAIR (MIT license, see
  /// `Models/KAIR-LICENSE.txt`).
  static func drunet(side: Int) throws -> GraphNetwork {
    try GraphNetwork(file: "drunet_color", input: Input(side: side, channels: 3, hasLevel: true)) {
      builder, tile, level in
      let map = builder.graph.broadcast(
        level, shape: [1, side, side, 1] as [NSNumber], name: nil)
      return try builder.drunet(
        builder.graph.concatTensors([tile, map], dimension: 3, name: nil), features: 64, levels: 3)
    }
  }
}

extension NetworkBuilder {
  private static let blocksPerLevel = 4

  fileprivate mutating func drunet(
    _ input: MPSGraphTensor, features: Int, levels: Int
  ) throws -> MPSGraphTensor {
    var tensor = try convolution(input, from: 4, to: features, hasBias: false)
    var skipped = [MPSGraphTensor]()
    for depth in 0..<levels {
      let count = features << depth
      skipped.append(tensor)
      tensor = try convolution(
        residualBlocks(tensor, features: count), from: count, to: count * 2, size: 2, stride: 2,
        hasBias: false)
    }
    let deepest = tensor
    tensor = graph.addition(
      try residualBlocks(tensor, features: features << levels), deepest, name: nil)
    for (depth, skip) in skipped.enumerated().reversed() {
      let count = features << depth
      let upsampled = try upsampling(tensor, from: count * 2, to: count, like: skip, hasBias: false)
      tensor = graph.addition(try residualBlocks(upsampled, features: count), skip, name: nil)
    }
    return try convolution(tensor, from: features, to: 3, hasBias: false)
  }

  private mutating func residualBlocks(
    _ input: MPSGraphTensor, features: Int
  ) throws -> MPSGraphTensor {
    var tensor = input
    for _ in 0..<Self.blocksPerLevel {
      let hidden = graph.reLU(
        with: try convolution(tensor, from: features, to: features, hasBias: false), name: nil)
      tensor = graph.addition(
        tensor, try convolution(hidden, from: features, to: features, hasBias: false), name: nil)
    }
    return tensor
  }
}
