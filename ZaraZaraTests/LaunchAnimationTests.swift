import SwiftUI
import Testing

@testable import ZaraZara

struct LaunchAnimationTests {
  @Test func grainCoversTheWholeName() {
    let grains = LaunchGrain.all
    #expect(grains.count > 1000)
    for letter in 0..<8 {
      let columns = Double(letter) / 8..<Double(letter + 1) / 8
      #expect(grains.contains { columns.contains($0.column) })
    }
  }

  @Test func everyAHasTheSameGrain() {
    let grains = LaunchGrain.all.filter { $0.bowlDepth != nil }
    let count = grains.count / LaunchName.bowlCenters.count
    #expect(count > 100)
    for (index, center) in LaunchName.bowlCenters.enumerated() {
      for (grain, first) in zip(grains[(index * count)...].prefix(count), grains) {
        #expect(
          abs(grain.end.x - center.x - first.end.x + LaunchName.bowlCenters[0].x) < 0.001)
        #expect(grain.end.y == first.end.y)
        #expect(grain.size == first.size)
      }
    }
  }

  @Test func nameFillsItsFrame() {
    let frame = CGRect(x: 10, y: 20, width: LaunchName.size.width, height: LaunchName.size.height)
    let bounds = LaunchName().path(in: frame).boundingRect
    #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame))
    #expect(frame.insetBy(dx: -0.5, dy: -0.5).contains(bounds))
  }

  @Test func grainLandsBeforeTheNameIsAtRest() {
    #expect(LaunchGrain.all.allSatisfy { $0.delay + 0.34 < LaunchAnimation.restTime })
  }

  @Test func timeRestsOnTheNameAndReachesTheEnd() {
    #expect(LaunchAnimation.time(afterSeconds: -1) == 0)
    #expect(LaunchAnimation.time(afterSeconds: 0.3) == 0)
    #expect(LaunchAnimation.time(afterSeconds: 1.8) == LaunchAnimation.restTime)
    #expect(LaunchAnimation.time(afterSeconds: 2.1) == LaunchAnimation.restTime)
    #expect(
      abs(LaunchAnimation.time(afterSeconds: LaunchAnimation.duration) - LaunchAnimation.endTime)
        < 0.001)
  }

  @Test(arguments: [
    CGSize(width: 402, height: 874), CGSize(width: 874, height: 402),
    CGSize(width: 1032, height: 1376), CGSize(width: 1200, height: 800),
  ])
  func lightDiscFillsTheScreen(size: CGSize) {
    let animation = LaunchAnimation(size: size, isDark: false, titleFrame: nil)
    let rest = animation.discRadius(at: LaunchAnimation.restTime)
    #expect(rest * 2 < min(size.width, size.height))
    #expect(
      animation.discRadius(at: LaunchAnimation.endTime) > hypot(size.width, size.height) / 2)
  }
}
