import MetalPerformanceShadersGraph

extension GraphNetwork {
  /// SNR-Net, the denoiser of YOND: a U-Net for RGGB cells in which the noise
  /// level scales and shifts the features of every block. Trained by the
  /// authors of YOND (MIT license, see `Models/YOND-LICENSE.txt`).
  static func snr(side: Int) throws -> GraphNetwork {
    try GraphNetwork(file: "yond", input: Input(side: side, channels: 4, hasLevel: true)) {
      builder, tile, level in
      try builder.snr(tile, level: level, features: 32, levels: 4)
    }
  }
}

extension NetworkBuilder {
  fileprivate mutating func snr(
    _ input: MPSGraphTensor, level: MPSGraphTensor, features: Int, levels: Int
  ) throws -> MPSGraphTensor {
    var tensor = graph.leakyReLU(
      with: try convolution(input, from: 4, to: features), alpha: 0.01, name: nil)
    var skipped = [MPSGraphTensor]()
    for depth in 0..<levels {
      let count = features << depth
      tensor = try guidedBlock(tensor, level: level, from: count, to: count)
      skipped.append(tensor)
      tensor = try convolution(tensor, from: count, to: count * 2, stride: 2)
    }
    tensor = try guidedBlock(tensor, level: level, from: features << levels, to: features << levels)
    for (depth, skip) in skipped.enumerated().reversed() {
      let count = features << depth
      let upsampled = try upsampling(tensor, from: count * 2, to: count, like: skip)
      tensor = try guidedBlock(
        graph.concatTensors([upsampled, skip], dimension: 3, name: nil), level: level,
        from: count * 2, to: count)
    }
    return graph.addition(
      try convolution(tensor, from: features, to: 4, size: 1), input, name: nil)
  }

  /// A residual block guided by the noise level.
  private mutating func guidedBlock(
    _ input: MPSGraphTensor, level: MPSGraphTensor, from inputs: Int, to outputs: Int
  ) throws -> MPSGraphTensor {
    // The file stores the shortcut last, although it is applied first.
    let first = try layer(from: outputs, to: outputs)
    let second = try layer(from: outputs, to: outputs)
    let hidden = try convolution(level, from: 1, to: outputs, size: 1)
    let scale = try convolution(silu(hidden), from: outputs, to: outputs, size: 1)
    let shift = try convolution(silu(scale), from: outputs, to: outputs, size: 1)
    let shortcut =
      inputs == outputs ? input : try convolution(input, from: inputs, to: outputs, size: 1)
    let filtered = graph.addition(
      graph.multiplication(try apply(first, to: silu(shortcut)), scale, name: nil), shift,
      name: nil)
    return graph.addition(try apply(second, to: silu(filtered)), shortcut, name: nil)
  }

  private func silu(_ tensor: MPSGraphTensor) -> MPSGraphTensor {
    graph.multiplication(tensor, graph.sigmoid(with: tensor, name: nil), name: nil)
  }
}
