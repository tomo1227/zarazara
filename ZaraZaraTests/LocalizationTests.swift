import XCTest

@testable import ZaraZara

final class LocalizationTests: XCTestCase {
  func testEnglishIsTheFallbackLanguage() {
    XCTAssertEqual(Bundle.main.developmentLocalization, "en")
  }

  func testJapaneseAndEnglishAreBundled() throws {
    XCTAssertEqual(try localized("Choose photo", in: "ja"), "写真を選択")
    XCTAssertEqual(try localized("Choose photo", in: "en"), "Choose photo")
  }

  func testManualIsBundledInBothLanguages() throws {
    for (language, title) in [("ja", "ZaraZara ユーザーマニュアル"), ("en", "ZaraZara Manual")] {
      let url = try XCTUnwrap(
        Bundle.main.url(
          forResource: "Manual", withExtension: "html", subdirectory: nil, localization: language))
      XCTAssertTrue(
        try String(contentsOf: url, encoding: .utf8).contains("<title>\(title)</title>"))
    }
  }

  private func localized(_ key: String, in language: String) throws -> String {
    let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
    let bundle = try XCTUnwrap(Bundle(path: path))
    return bundle.localizedString(forKey: key, value: "missing", table: nil)
  }
}
