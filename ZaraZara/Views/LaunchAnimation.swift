import SwiftUI

/// The app icon coming to rest: grain leaves the disc and falls into place as
/// the app's name, which then becomes the title of the first screen.
struct LaunchAnimation {

  // The drawing has its own time, which `time(afterSeconds:)` paces.

  /// The disc and the name are complete and still.
  static let restTime: TimeInterval = 0.82
  static let endTime: TimeInterval = 1.3

  /// Seconds before anything moves, while the system still opens the app.
  private static let wait: TimeInterval = 0.35
  private static let gathering: TimeInterval = 1.4
  /// Seconds to read the name.
  private static let rest: TimeInterval = 0.4
  private static let leaving: TimeInterval = 0.65
  static let duration = wait + gathering + rest + leaving

  static func time(afterSeconds seconds: TimeInterval) -> TimeInterval {
    let restStart = wait + gathering
    return restTime * progress(seconds, from: wait, to: restStart)
      + (endTime - restTime) * progress(seconds, from: restStart + rest, to: duration)
  }

  let size: CGSize
  let isDark: Bool
  /// Where the name ends up. Without it, the name fades out.
  let titleFrame: CGRect?

  /// The drawing is designed for a phone 393 points wide.
  private var unit: CGFloat { min(size.width / 393, size.height / 560, 1.4) }
  private var discCenter: CGPoint {
    CGPoint(x: size.width / 2, y: size.height / 2 - 81 * unit)
  }
  private var nameCenter: CGPoint {
    CGPoint(x: size.width / 2, y: size.height / 2 + 139 * unit)
  }

  /// Reaches the corner farthest from the disc at the end.
  func discRadius(at time: TimeInterval) -> CGFloat {
    let start = 108 * unit
    let progress = Self.progress(time, from: 0.84, to: 1.06)
    if isDark { return start * (1 - 0.06 * progress) }
    let farthest = hypot(size.width / 2, size.height - discCenter.y)
    return Self.mix(start, farthest + 1, progress * progress)
  }

  func draw(in context: inout GraphicsContext, at time: TimeInterval) {
    drawBackground(in: context, at: time)
    if time < Self.restTime {
      drawName(in: context, smoothUpTo: smoothEdge(at: time))
      drawGrains(in: context, at: time)
    } else {
      drawMovingName(in: context, at: time)
    }
  }

  // MARK: Disc

  private func drawBackground(in context: GraphicsContext, at time: TimeInterval) {
    var context = context
    // Uncovers the first screen. As one layer, so that the background does not
    // show through the disc.
    context.opacity = 1 - Self.easeOut(Self.progress(time, from: 1.05, to: Self.endTime))
    context.drawLayer { layer in
      let bounds = Path(CGRect(origin: .zero, size: size))
      layer.fill(bounds, with: .color(Color(.launchBackground)))
      if isDark {
        let leaving = Self.progress(time, from: 0.84, to: 1.06)
        layer.fill(bounds, with: .color(.black.opacity(leaving)))
        layer.opacity = 1 - Self.easeOut(leaving)
      }
      layer.fill(disc(at: time), with: discShading(at: time))
    }
  }

  private func disc(at time: TimeInterval) -> Path {
    let radius = discRadius(at: time)
    return Path(
      ellipseIn: CGRect(
        x: discCenter.x - radius, y: discCenter.y - radius, width: radius * 2, height: radius * 2))
  }

  /// Becomes solid from the top right, where the disc of the icon is smooth.
  private func discShading(at time: TimeInterval) -> GraphicsContext.Shading {
    let edge = Self.mix(0.05, 1, Self.easeInOut(Self.progress(time, from: 0.05, to: 0.55)))
    guard edge < 1 else { return .color(.white) }
    let reach = 108 * unit / 2.squareRoot()
    return .linearGradient(
      Gradient(stops: [
        .init(color: .white, location: edge), .init(color: .white.opacity(0), location: edge + 0.4),
      ]),
      startPoint: CGPoint(x: discCenter.x + reach, y: discCenter.y - reach),
      endPoint: CGPoint(x: discCenter.x - reach, y: discCenter.y + reach))
  }

  // MARK: Name

  /// The part of the name, from the left, that is smooth.
  private func smoothEdge(at time: TimeInterval) -> CGFloat {
    Self.mix(-0.15, 1.1, Self.easeInOut(Self.progress(time, from: 0.4, to: 0.8)))
  }

  /// The name is 290 points wide on the phone the drawing is designed for.
  private var nameScale: CGFloat { 290 / LaunchName.size.width * unit }

  /// Draws the name around the origin, without its grain.
  private func fillName(
    in context: GraphicsContext, with shading: GraphicsContext.Shading, bowlEdge: Double
  ) {
    context.fill(LaunchName.stems, with: shading)
    let clip = LaunchName.bowlClip(upTo: bowlEdge)
    for center in LaunchName.bowlCenters {
      var context = context
      context.translateBy(x: center.x, y: center.y)
      context.clip(to: clip)
      context.fill(LaunchName.bowl, with: shading)
    }
  }

  private func drawName(in context: GraphicsContext, smoothUpTo edge: CGFloat) {
    context.drawLayer { layer in
      layer.translateBy(x: nameCenter.x, y: nameCenter.y)
      layer.scaleBy(x: nameScale, y: nameScale)
      fillName(in: layer, with: .color(.white), bowlEdge: LaunchName.grainyBowlEdge)
      layer.blendMode = .destinationIn
      let width = LaunchName.size.width
      layer.fill(
        Path(CGRect(x: -width, y: -width, width: width * 2, height: width * 2)),
        with: .linearGradient(
          Gradient(stops: [
            .init(color: .white, location: 0), .init(color: .white.opacity(0), location: 1),
          ]),
          startPoint: CGPoint(x: width * (edge - 0.55), y: 0),
          endPoint: CGPoint(x: width * (edge - 0.41), y: 0)))
    }
  }

  private func drawMovingName(in context: GraphicsContext, at time: TimeInterval) {
    var context = context
    var center = nameCenter
    var scale = nameScale
    if let titleFrame {
      let progress = Self.easeInOut(Self.progress(time, from: 0.9, to: 1.16))
      center.x = Self.mix(center.x, titleFrame.midX, progress)
      center.y = Self.mix(center.y, titleFrame.midY, progress)
      scale = Self.mix(scale, titleFrame.width / LaunchName.size.width, progress)
    } else {
      context.opacity = 1 - Self.progress(time, from: 0.95, to: 1.15)
    }
    // The last grain goes before the name fades or shrinks, where it would look
    // like dirt.
    let bowlEdge = Self.mix(
      LaunchName.grainyBowlEdge, 1.15, Self.progress(time, from: Self.restTime, to: 0.95))
    func draw(isWhite: Bool, in context: GraphicsContext) {
      var context = context
      context.translateBy(x: center.x, y: center.y)
      context.scaleBy(x: scale, y: scale)
      fillName(in: context, with: .color(isWhite ? .white : .black), bowlEdge: bowlEdge)
      drawBowlGrains(in: context, isWhite: isWhite, bowlEdge: bowlEdge)
    }
    // As one layer: the parts of a letter overlap, which would show in a
    // fading name.
    context.drawLayer { layer in
      draw(isWhite: true, in: layer)
      // Dark where the disc is behind it.
      guard !isDark else { return }
      layer.clip(to: disc(at: time))
      draw(isWhite: false, in: layer)
    }
  }

  // MARK: Grain

  private func drawGrains(in context: GraphicsContext, at time: TimeInterval) {
    let edge = smoothEdge(at: time)
    var paths = Array(repeating: Path(), count: LaunchGrain.shades.count)
    for grain in LaunchGrain.all {
      // Shrinks when the smooth part of the name reaches it, unless it stays.
      let shrinking =
        grain.bowlDepth == nil ? Self.progress(grain.column - edge, from: -0.12, to: -0.02) : 1
      let size = grain.size * nameScale * shrinking
      guard size > 0 else { continue }
      let center = position(of: grain, at: time)
      paths[grain.shade].addRect(CGRect(x: center.x, y: center.y, width: size, height: size))
    }
    for (path, shade) in zip(paths, LaunchGrain.shades) {
      context.fill(path, with: .color(Color(white: shade)))
    }
  }

  /// The grain that stays in the name, in the coordinates of the name.
  private func drawBowlGrains(
    in context: GraphicsContext, isWhite: Bool, bowlEdge: Double
  ) {
    guard bowlEdge < 1.1 else { return }
    var paths = Array(repeating: Path(), count: LaunchGrain.shades.count)
    for grain in LaunchGrain.all {
      guard let depth = grain.bowlDepth else { continue }
      let size = grain.size * Self.progress(depth - bowlEdge, from: -0.2, to: -0.1)
      guard size > 0 else { continue }
      paths[grain.shade].addRect(
        CGRect(x: grain.end.x, y: grain.end.y, width: size, height: size))
    }
    for (path, shade) in zip(paths, LaunchGrain.shades) {
      context.fill(path, with: .color(Color(white: isWhite ? shade : 1 - shade)))
    }
  }

  private func position(of grain: LaunchGrain, at time: TimeInterval) -> CGPoint {
    let progress = Self.progress(time, from: grain.delay, to: grain.delay + 0.34)
    let fall =
      progress < 0.5 ? 2 * progress * progress : 1 - 2 * (1 - progress) * (1 - progress)
    return CGPoint(
      x: Self.mix(
        discCenter.x + grain.start.x * 108 * unit, nameCenter.x + grain.end.x * nameScale,
        Self.easeInOut(progress)),
      y: Self.mix(
        discCenter.y + grain.start.y * 108 * unit, nameCenter.y + grain.end.y * nameScale, fall))
  }

  // MARK: Timing

  static func progress(_ value: Double, from start: Double, to end: Double) -> Double {
    min(max((value - start) / (end - start), 0), 1)
  }

  private static func mix(_ start: CGFloat, _ end: CGFloat, _ progress: Double) -> CGFloat {
    start + (end - start) * progress
  }

  private static func easeOut(_ progress: Double) -> Double { 1 - pow(1 - progress, 3) }

  private static func easeInOut(_ progress: Double) -> Double {
    progress < 0.5 ? 4 * pow(progress, 3) : 1 - pow(2 - 2 * progress, 3) / 2
  }
}

/// A speck that leaves the disc and becomes part of the name.
struct LaunchGrain {
  static let shades = [0.7, 0.84, 1]
  static let all = make()

  /// Relative to the center of the disc, in radii.
  let start: CGPoint
  /// In the coordinates of the name.
  let end: CGPoint
  /// The horizontal place in the name, from 0 to 1.
  let column: Double
  let delay: TimeInterval
  /// In the coordinates of the name.
  let size: CGFloat
  let shade: Int
  /// Set for the grain that stays at the lower left of an "a".
  let bowlDepth: Double?

  private static func make() -> [LaunchGrain] {
    var random = SeededGenerator(state: 42)
    var grains = letterPoints().map { point in
      let angle = Double.random(in: 0..<2 * .pi, using: &random)
      let spread = pow(Double.random(in: 0..<1, using: &random), 2) * 14
      return LaunchGrain(
        end: CGPoint(x: point.x + cos(angle) * spread, y: point.y + sin(angle) * spread),
        size: .random(in: 2...4.8, using: &random),
        shade: .random(in: shades.indices, using: &random), using: &random)
    }
    // The same in every "a", so that they are one letter.
    let bowl = bowlGrains(using: &random)
    for center in LaunchName.bowlCenters {
      grains += bowl.map { grain in
        LaunchGrain(
          end: CGPoint(x: center.x + grain.point.x, y: center.y + grain.point.y),
          size: grain.size, shade: grain.shade, bowlDepth: grain.depth, using: &random)
      }
    }
    return grains
  }

  private init(
    end: CGPoint, size: CGFloat, shade: Int, bowlDepth: Double? = nil,
    using random: inout SeededGenerator
  ) {
    start = Self.discPoint(using: &random)
    self.end = end
    column = end.x / LaunchName.size.width + 0.5
    delay = 0.05 + column * 0.16 + .random(in: 0..<0.1, using: &random)
    self.size = size
    self.shade = shade
    self.bowlDepth = bowlDepth
  }

  /// Points that cover the part of the letters that becomes smooth.
  private static func letterPoints() -> [CGPoint] {
    let size = LaunchName.size
    var points: [CGPoint] = []
    for y in stride(from: -size.height / 2, to: size.height / 2, by: 4.6) {
      for x in stride(from: -size.width / 2, to: size.width / 2, by: 4.6) {
        let point = CGPoint(x: x, y: y)
        if LaunchName.stems.contains(point) || isInSmoothBowl(point) { points.append(point) }
      }
    }
    return points
  }

  private static func isInSmoothBowl(_ point: CGPoint) -> Bool {
    LaunchName.bowlCenters.contains { center in
      let inBowl = CGPoint(x: point.x - center.x, y: point.y - center.y)
      return LaunchName.bowl.contains(inBowl)
        && LaunchName.depth(ofBowlPoint: inBowl) < LaunchName.grainyBowlEdge
    }
  }

  private typealias BowlGrain = (point: CGPoint, depth: Double, size: CGFloat, shade: Int)

  /// Grain for the lower left of a bowl, denser and less scattered near the
  /// smooth part.
  private static func bowlGrains(using random: inout SeededGenerator) -> [BowlGrain] {
    var grains: [BowlGrain] = []
    let radius = LaunchName.bowlRadius
    for _ in 0..<4600 {
      let point = CGPoint(
        x: .random(in: -radius...radius, using: &random),
        y: .random(in: -radius...radius, using: &random))
      let depth = LaunchName.depth(ofBowlPoint: point)
      let beyond = depth - LaunchName.grainyBowlEdge
      guard LaunchName.bowl.contains(point), beyond > -0.08,
        .random(in: 0..<1, using: &random) > beyond * 0.9
      else { continue }
      let distance = pow(max(beyond, 0), 2) * 85 * .random(in: 0..<1, using: &random)
      let angle = 0.75 * .pi + .random(in: -0.75...0.75, using: &random)
      grains.append(
        (
          point: CGPoint(
            x: point.x + cos(angle) * distance, y: point.y + sin(angle) * distance),
          depth: depth, size: .random(in: 1.8...4, using: &random),
          // Mostly bright, or the letter looks broken off.
          shade: max(.random(in: shades.indices, using: &random), 1)
        ))
    }
    return grains
  }

  /// A point in the lower left of the disc, scattered like those of the icon.
  private static func discPoint(using random: inout SeededGenerator) -> CGPoint {
    while true {
      let x = Double.random(in: -1...1, using: &random)
      let y = Double.random(in: -1...1, using: &random)
      // 0 at the top right of the disc, 1 at the bottom left.
      let depth = ((y - x) / 2.squareRoot() + 1) / 2
      guard x * x + y * y <= 1, depth > 0.38 else { continue }
      let angle = 0.75 * .pi + .random(in: -0.75...0.75, using: &random)
      let distance = depth * depth * .random(in: 0.15...1, using: &random)
      return CGPoint(x: x + cos(angle) * distance, y: y + sin(angle) * distance)
    }
  }
}

/// SplitMix64, so that the grain looks the same every time.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
