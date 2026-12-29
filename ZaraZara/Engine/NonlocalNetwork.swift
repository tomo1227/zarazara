import Foundation
import MetalPerformanceShadersGraph

extension GraphNetwork {
  /// "Learned Nonlocal Feature Matching and Filtering for RAW Image Denoising"
  /// (Sánchez-Beeckman and Buades, 2026): finds similar places around every
  /// cell and filters them together, at three scales. Trained by the authors
  /// (MIT license, see `Models/NONLOCAL-LICENSE.txt`).
  ///
  /// Takes four colors and the noise sigma of each; returns four colors.
  static func nonlocal(side: Int) throws -> GraphNetwork {
    try GraphNetwork(
      file: "nonlocal_raw", input: Input(side: side, channels: 8, hasLevel: false)
    ) { builder, tile, _ in
      try builder.nonlocal(tile, side: side)
    }
  }
}

/// Size of the feature maps of one scale and of the neighborhood it starts
/// its search from.
private struct Scale {
  let side: Int
  let features: Int
  let rows: Int
  let columns: Int

  var neighbors: Int { rows * columns }
}

extension NetworkBuilder {
  /// Farthest that a neighbor may move from its place in the neighborhood.
  private static let searchDistance = 9.0

  fileprivate mutating func nonlocal(
    _ input: MPSGraphTensor, side: Int
  ) throws -> MPSGraphTensor {
    let fine = Scale(side: side, features: 32, rows: 5, columns: 5)
    let middle = Scale(side: side / 2, features: 64, rows: 3, columns: 5)
    let coarse = Scale(side: side / 4, features: 128, rows: 3, columns: 3)
    let first = try convolution(input, from: 8, to: 32, hasBias: false)
    let second = try convolution(
      block(first, fine), from: 32, to: 64, size: 2, stride: 2, hasBias: false)
    let third = try convolution(
      block(second, middle), from: 64, to: 128, size: 2, stride: 2, hasBias: false)
    let deepest = graph.addition(try block(third, coarse), third, name: nil)
    let deeper = graph.addition(
      try block(
        upsampling(deepest, from: 128, to: 64, like: second, hasBias: false), middle),
      second, name: nil)
    let result = graph.addition(
      try block(upsampling(deeper, from: 64, to: 32, like: first, hasBias: false), fine),
      first, name: nil)
    return try convolution(result, from: 32, to: 4, hasBias: false)
  }

  /// Matches, filters and merges neighbors, like BM3D with learned steps.
  private mutating func block(
    _ input: MPSGraphTensor, _ scale: Scale
  ) throws -> MPSGraphTensor {
    let features = scale.features
    let stacked = features * scale.neighbors
    let encoder = try mixer(features)
    let decoder = try mixer(features)
    let encoded = try apply(encoder, to: input)
    let neighbors = gather(encoded, at: try offsets(encoded, scale), scale)

    let transformed = try apply(
      layer(from: stacked, to: stacked, size: 1, groups: features, hasBias: false), to: neighbors)
    var weight = neighbors
    for step in 0..<3 {
      weight = try convolution(weight, from: stacked, to: stacked, size: 1, hasBias: false)
      weight = try apply(
        layer(from: stacked, to: stacked, groups: stacked, hasBias: false), to: weight)
      weight =
        step < 2 ? graph.reLU(with: weight, name: nil) : graph.sigmoid(with: weight, name: nil)
    }
    let restored = try apply(
      layer(from: stacked, to: stacked, size: 1, groups: features, hasBias: false),
      to: graph.multiplication(weight, transformed, name: nil))
    return try apply(
      decoder, to: convolution(restored, from: stacked, to: features, size: 1, hasBias: false))
  }

  /// A residual block that mixes places first and features second.
  private struct Mixer {
    let places: Layer
    let expansion: Layer
    let reduction: Layer
  }

  private mutating func mixer(_ features: Int) throws -> Mixer {
    Mixer(
      places: try layer(from: features, to: features, size: 7, groups: features, hasBias: false),
      expansion: try layer(from: features, to: features * 2, size: 1, hasBias: false),
      reduction: try layer(from: features * 2, to: features, size: 1, hasBias: false))
  }

  private func apply(_ mixer: Mixer, to input: MPSGraphTensor) throws -> MPSGraphTensor {
    let expanded = try apply(mixer.expansion, to: apply(mixer.places, to: input))
    return graph.addition(
      input, try apply(mixer.reduction, to: graph.reLU(with: expanded, name: nil)), name: nil)
  }

  /// How far each neighbor moves: a row and a column for each.
  private mutating func offsets(
    _ input: MPSGraphTensor, _ scale: Scale
  ) throws -> MPSGraphTensor {
    let features = scale.features
    var tensor = try convolution(input, from: features, to: features, size: 1)
    for _ in 0..<4 {
      tensor = try convolution(
        graph.leakyReLU(with: tensor, alpha: 0.1, name: nil), from: features, to: features)
    }
    tensor = try convolution(
      graph.leakyReLU(with: tensor, alpha: 0.1, name: nil), from: features,
      to: scale.neighbors * 2, size: 1)
    // Half precision is too coarse for positions in a tile.
    return graph.multiplication(
      graph.cast(graph.tanh(with: tensor, name: nil), to: .float32, name: nil),
      graph.constant(Self.searchDistance, dataType: .float32), name: nil)
  }

  /// Stacks the features of all neighbors of a cell, grouped by feature.
  private func gather(
    _ input: MPSGraphTensor, at offsets: MPSGraphTensor, _ scale: Scale
  ) -> MPSGraphTensor {
    let (side, count) = (scale.side, scale.neighbors)
    var places = [Float]()
    places.reserveCapacity(count * side * side * 2)
    for neighbor in 0..<count {
      let row = neighbor / scale.columns - scale.rows / 2
      let column = neighbor % scale.columns - scale.columns / 2
      for y in 0..<side {
        for x in 0..<side { places += [Float(x + column), Float(y + row)] }
      }
    }
    // The neighbors are sampled as one tall image.
    let base = graph.constant(
      places.withUnsafeBytes { Data($0) }, shape: [1, count * side, side, 2] as [NSNumber],
      dataType: .float32)
    // The network gives rows first, but sampling takes columns first.
    let moves = graph.reverse(
      graph.transpose(
        graph.reshape(offsets, shape: [side, side, count, 2] as [NSNumber], name: nil),
        permutation: [2, 0, 1, 3], name: nil),
      axes: [3], name: nil)
    let coordinates = graph.addition(
      base, graph.reshape(moves, shape: [1, count * side, side, 2] as [NSNumber], name: nil),
      name: nil)
    let sampled = graph.sampleGrid(
      withSourceTensor: input, coordinateTensor: coordinates, layout: .NHWC,
      normalizeCoordinates: false, relativeCoordinates: false, alignCorners: true,
      paddingMode: .zero, samplingMode: .bilinear, constantValue: 0, name: nil)
    let grouped = graph.transpose(
      graph.reshape(
        sampled, shape: [count, side, side, scale.features] as [NSNumber], name: nil),
      permutation: [1, 2, 3, 0], name: nil)
    return graph.reshape(
      grouped, shape: [1, side, side, scale.features * count] as [NSNumber], name: nil)
  }
}
