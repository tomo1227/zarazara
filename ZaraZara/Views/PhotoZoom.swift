import CoreGraphics

/// Magnification and translation of a photo inside its view.
struct PhotoZoom: Equatable {
  static let maximumScale: CGFloat = 20

  private(set) var scale: CGFloat = 1
  /// Displacement of the photo's center, in points.
  private(set) var offset: CGSize = .zero

  var isActive: Bool { scale > 1 }

  /// Scales by `factor` while the photo point under `anchor` stays put.
  func magnified(by factor: CGFloat, at anchor: CGPoint, in size: CGSize) -> PhotoZoom {
    let target = min(max(scale * factor, 1), Self.maximumScale)
    let ratio = target / scale
    let x = anchor.x - size.width / 2
    let y = anchor.y - size.height / 2
    return PhotoZoom(
      scale: target,
      offset: CGSize(
        width: x - (x - offset.width) * ratio,
        height: y - (y - offset.height) * ratio)
    ).clamped(in: size)
  }

  func panned(by translation: CGSize, in size: CGSize) -> PhotoZoom {
    PhotoZoom(
      scale: scale,
      offset: CGSize(
        width: offset.width + translation.width, height: offset.height + translation.height)
    ).clamped(in: size)
  }

  /// Keeps the photo under two fingers that moved from `old` to `new`.
  func following(
    from old: (CGPoint, CGPoint), to new: (CGPoint, CGPoint), in size: CGSize
  ) -> PhotoZoom {
    let oldDistance = hypot(old.0.x - old.1.x, old.0.y - old.1.y)
    let newDistance = hypot(new.0.x - new.1.x, new.0.y - new.1.y)
    let oldCenter = CGPoint(x: (old.0.x + old.1.x) / 2, y: (old.0.y + old.1.y) / 2)
    let newCenter = CGPoint(x: (new.0.x + new.1.x) / 2, y: (new.0.y + new.1.y) / 2)
    return magnified(
      by: oldDistance > 0 ? newDistance / oldDistance : 1, at: oldCenter, in: size
    ).panned(
      by: CGSize(width: newCenter.x - oldCenter.x, height: newCenter.y - oldCenter.y), in: size)
  }

  /// Keeps the photo covering the view.
  private func clamped(in size: CGSize) -> PhotoZoom {
    let x = size.width * (scale - 1) / 2
    let y = size.height * (scale - 1) / 2
    return PhotoZoom(
      scale: scale,
      offset: CGSize(
        width: min(max(offset.width, -x), x), height: min(max(offset.height, -y), y)))
  }
}
