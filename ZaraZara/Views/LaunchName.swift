import SwiftUI

/// The app's name as a logo. Each "a" is built on a circle like the disc of
/// the icon, and can have the same grain at its lower left.
struct LaunchName: Shape {
  /// The size the letters are drawn in, centered on the origin.
  static let size = CGSize(width: 813, height: 142)
  static let bowlRadius: CGFloat = 50
  /// How much of a bowl is smooth, from the top right, while it has grain.
  static let grainyBowlEdge = 0.5

  private static let stroke: CGFloat = 27
  private static let spacing: CGFloat = 11
  private static let widths = (z: 104.0, a: 100.0, r: 64.0)

  /// The left edges of the letters in "Zara", twice.
  private static let words: [(z: CGFloat, a: CGFloat, r: CGFloat, lastA: CGFloat)] = {
    let word = widths.z + widths.a * 2 + widths.r + spacing * 4
    return [0, word].map { start in
      let a = start + widths.z + spacing
      let r = a + widths.a + spacing
      return (z: start, a: a, r: r, lastA: r + widths.r + spacing)
    }
  }()

  static let bowlCenters = words.flatMap { [$0.a, $0.lastA] }.map {
    CGPoint(x: $0 + bowlRadius - size.width / 2, y: size.height / 2 - bowlRadius)
  }

  /// The ring of an "a", centered on the origin.
  static let bowl: Path = {
    func circle(_ radius: CGFloat) -> Path {
      Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
    }
    return circle(bowlRadius).subtracting(circle(bowlRadius - stroke))
  }()

  /// Everything but the bowls.
  static let stems: Path = {
    let path = CGMutablePath()
    for word in words {
      path.addPath(letterZ(at: word.z))
      path.addPath(letterR(at: word.r))
      for left in [word.a, word.lastA] {
        path.addRect(CGRect(x: left + widths.a - stroke, y: 0, width: stroke, height: 100))
      }
    }
    // The letters are drawn upwards from the baseline.
    return Path(path).applying(
      CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -size.width / 2, ty: size.height / 2))
  }()

  private static let whole = bowlCenters.reduce(stems) { path, center in
    path.union(bowl.applying(CGAffineTransform(translationX: center.x, y: center.y)))
  }

  func path(in rect: CGRect) -> Path {
    let scale = min(rect.width / Self.size.width, rect.height / Self.size.height)
    return Self.whole.applying(
      CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: scale, y: scale))
  }

  /// The place of a point in a bowl: 0 at the top right, 1 at the bottom left.
  static func depth(ofBowlPoint point: CGPoint) -> Double {
    ((point.y - point.x) / 2.squareRoot() / bowlRadius + 1) / 2
  }

  /// Covers the points of a bowl that are less deep than `edge`.
  static func bowlClip(upTo edge: Double) -> Path {
    let distance = (2 * edge - 1) * bowlRadius
    let side: CGFloat = 200
    return Path(CGRect(x: -side, y: -side, width: side * 2, height: side + distance))
      .applying(CGAffineTransform(rotationAngle: .pi / 4))
  }

  // MARK: Letters

  private static func letterZ(at left: CGFloat) -> CGPath {
    let (width, height) = (widths.z, size.height)
    let diagonal = stroke * 1.3
    let path = CGMutablePath()
    path.addLines(between: [
      CGPoint(x: left, y: height), CGPoint(x: left + width, y: height),
      CGPoint(x: left + width, y: height - stroke), CGPoint(x: left + diagonal, y: stroke),
      CGPoint(x: left + width, y: stroke), CGPoint(x: left + width, y: 0),
      CGPoint(x: left, y: 0), CGPoint(x: left, y: stroke),
      CGPoint(x: left + width - diagonal, y: height - stroke),
      CGPoint(x: left, y: height - stroke),
    ])
    path.closeSubpath()
    return path
  }

  private static func letterR(at left: CGFloat) -> CGPath {
    let arm = CGMutablePath()
    arm.addArc(
      center: CGPoint(x: left + 52, y: 48), radius: 52 - stroke / 2, startAngle: .pi,
      endAngle: .pi / 2, clockwise: true)
    arm.addLine(to: CGPoint(x: left + widths.r, y: 100 - stroke / 2))
    return arm.copy(strokingWithWidth: stroke, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
      .union(CGPath(rect: CGRect(x: left, y: 0, width: stroke, height: 100), transform: nil))
  }
}
