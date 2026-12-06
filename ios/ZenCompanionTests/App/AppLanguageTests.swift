import XCTest

@testable import ZenCompanion

final class AppLanguageTests: XCTestCase {
    func testSupportedMapsRegionalCodes() {
        XCTAssertEqual(AppLanguage.supported("it-IT"), "it")
        XCTAssertEqual(AppLanguage.supported("de"), "de")
        XCTAssertEqual(AppLanguage.supported("pt-PT"), "pt-BR")
        XCTAssertEqual(AppLanguage.supported("pt-BR"), "pt-BR")
        XCTAssertEqual(AppLanguage.supported("zh-Hans-CN"), "zh-Hans")
        XCTAssertEqual(AppLanguage.supported("zh-Hant-TW"), "zh-Hans")
        XCTAssertNil(AppLanguage.supported("ja-JP"))
    }

    func testUpcomingIsTheChoice() {
        XCTAssertEqual(AppLanguage.upcoming(chosen: "de", iPhone: ["it-IT"]), "de")
    }

    /// Back to "Same as iPhone": the next launch follows the iPhone's own
    /// list, not the language the app opened with.
    func testUpcomingFollowsTheIPhoneWithoutAChoice() {
        XCTAssertEqual(AppLanguage.upcoming(chosen: nil, iPhone: ["it-IT", "en-US"]), "it")
        XCTAssertEqual(AppLanguage.upcoming(chosen: nil, iPhone: ["fr-CA"]), "fr")
    }

    func testChooseSetsAndClearsTheChoice() {
        let before = AppLanguage.chosen
        defer { AppLanguage.choose(before) }
        AppLanguage.choose("fr")
        XCTAssertEqual(AppLanguage.chosen, "fr")
        AppLanguage.choose(nil)
        XCTAssertNil(AppLanguage.chosen)
    }
}
