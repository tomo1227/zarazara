import CoreGraphics
import XCTest

@testable import ZaraZara

final class PhotoZoomTests: XCTestCase {
  private let size = CGSize(width: 400, height: 300)

  func testMagnifyingKeepsThePointUnderTheFingers() {
    let anchor = CGPoint(x: 300, y: 100)
    let first = PhotoZoom().magnified(by: 2, at: anchor, in: size)
    let second = first.magnified(by: 3, at: anchor, in: size)
    XCTAssertEqual(second.scale, 6)
    for zoom in [first, second] {
      // Where the photo point that started under the anchor is drawn now.
      let x = size.width / 2 + zoom.offset.width + zoom.scale * (anchor.x - size.width / 2)
      let y = size.height / 2 + zoom.offset.height + zoom.scale * (anchor.y - size.height / 2)
      XCTAssertEqual(x, anchor.x, accuracy: 0.001)
      XCTAssertEqual(y, anchor.y, accuracy: 0.001)
    }
  }

  func testScaleIsLimitedAndZoomingOutRestoresThePosition() {
    let zoomed = PhotoZoom().magnified(by: 1000, at: .zero, in: size)
    XCTAssertEqual(zoomed.scale, PhotoZoom.maximumScale)
    XCTAssertTrue(zoomed.isActive)
    let restored = zoomed.magnified(by: 0.0001, at: CGPoint(x: 10, y: 290), in: size)
    XCTAssertEqual(restored.scale, 1)
    XCTAssertEqual(restored.offset.width, 0, accuracy: 0.001)
    XCTAssertEqual(restored.offset.height, 0, accuracy: 0.001)
    XCTAssertFalse(restored.isActive)
  }

  func testPanningNeverUncoversTheBackground() {
    let zoom = PhotoZoom().magnified(by: 2, at: CGPoint(x: 200, y: 150), in: size)
      .panned(by: CGSize(width: 5000, height: -5000), in: size)
    XCTAssertEqual(zoom.offset, CGSize(width: 200, height: -150))
    XCTAssertEqual(
      PhotoZoom().panned(by: CGSize(width: 50, height: 50), in: size).offset, .zero)
  }

  func testOneFingerMovesTheDividerEvenWhenZoomed() {
    let start = PhotoZoom().magnified(by: 2, at: CGPoint(x: 200, y: 150), in: size)
    var (touches, split, zoom) = (CompareTouches(), 0.5, start)
    touches.update([CGPoint(x: 100, y: 50)], in: size, split: &split, zoom: &zoom)
    XCTAssertEqual(split, 0.25)
    touches.update([CGPoint(x: 900, y: 90)], in: size, split: &split, zoom: &zoom)
    XCTAssertEqual(split, 1)
    XCTAssertEqual(zoom, start)
  }

  func testTwoFingersMoveThePhotoAndLeaveTheDivider() {
    let start = PhotoZoom().magnified(by: 2, at: CGPoint(x: 200, y: 150), in: size)
    var (touches, split, zoom) = (CompareTouches(), 0.5, start)
    let steps: [[CGPoint]] = [
      [CGPoint(x: 100, y: 100)],
      [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100)],
      [CGPoint(x: 130, y: 80), CGPoint(x: 230, y: 80)],
      // Lifting one finger must not hand over to the divider.
      [CGPoint(x: 230, y: 80)],
      [CGPoint(x: 300, y: 80)],
    ]
    for points in steps {
      touches.update(points, in: size, split: &split, zoom: &zoom)
    }
    XCTAssertEqual(split, 0.5)
    XCTAssertEqual(zoom.scale, 2)
    XCTAssertEqual(zoom.offset, CGSize(width: 30, height: -20))
  }

  func testSpreadingTwoFingersScalesThePhoto() {
    var (touches, split, zoom) = (CompareTouches(), 0.5, PhotoZoom())
    let near = [CGPoint(x: 150, y: 150), CGPoint(x: 250, y: 150)]
    let far = [CGPoint(x: 50, y: 150), CGPoint(x: 350, y: 150)]
    touches.update(near, in: size, split: &split, zoom: &zoom)
    touches.update(far, in: size, split: &split, zoom: &zoom)
    XCTAssertEqual(zoom.scale, 3)
    XCTAssertEqual(split, 0.5)
  }
}
