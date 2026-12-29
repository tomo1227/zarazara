#if os(macOS)
  import AppKit
  import XCTest

  @testable import ZaraZara

  final class OptionKeyTapTests: XCTestCase {
    func testOptionAloneIsATap() {
      var tap = OptionKeyTap()
      XCTAssertFalse(tap.modifiersChanged(to: .option))
      XCTAssertTrue(tap.modifiersChanged(to: []))
      XCTAssertFalse(tap.modifiersChanged(to: []))
    }

    func testCapsLockDoesNotPreventATap() {
      var tap = OptionKeyTap()
      XCTAssertFalse(tap.modifiersChanged(to: [.capsLock, .option]))
      XCTAssertTrue(tap.modifiersChanged(to: .capsLock))
    }

    func testOptionUsedWithAnotherKeyIsNotATap() {
      var tap = OptionKeyTap()
      XCTAssertFalse(tap.modifiersChanged(to: .option))
      tap.interrupt()
      XCTAssertFalse(tap.modifiersChanged(to: []))
    }

    func testOptionCombinedWithAnotherModifierIsNotATap() {
      var tap = OptionKeyTap()
      XCTAssertFalse(tap.modifiersChanged(to: .option))
      XCTAssertFalse(tap.modifiersChanged(to: [.option, .shift]))
      XCTAssertFalse(tap.modifiersChanged(to: .option))
      XCTAssertFalse(tap.modifiersChanged(to: []))
    }
  }
#endif
