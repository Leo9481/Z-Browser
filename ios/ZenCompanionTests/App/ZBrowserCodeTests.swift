import XCTest

@testable import ZenCompanion

final class ZBrowserCodeTests: XCTestCase {
    private func hex(_ data: Data?) -> String? {
        data?.map { String(format: "%02x", $0) }.joined()
    }

    /// PBKDF2-HMAC-SHA256's published test vector.
    func testDeriveMatchesTheStandard() {
        let hash = ZBrowserCode.derive("password", salt: Data("salt".utf8), rounds: 1)
        XCTAssertEqual(hex(hash), "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
    }

    func testDeriveUsesTheSaltAndRounds() {
        let salt = Data("0123456789abcdef".utf8)
        XCTAssertEqual(
            hex(ZBrowserCode.derive("123456", salt: salt, rounds: 1000)),
            "8a68d007111e13d5806b51f02a2d542fa2e19edf549f42624a9d30674e79260a"
        )
        XCTAssertNotEqual(
            ZBrowserCode.derive("123456", salt: salt, rounds: 1000),
            ZBrowserCode.derive("123457", salt: salt, rounds: 1000)
        )
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(ZBrowserCode.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(ZBrowserCode.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(ZBrowserCode.constantTimeEqual(Data([1, 2, 3]), Data([1, 2])))
    }

    /// Five free tries, then 1, 5, 15 and 60 minutes, staying at 60.
    func testWaitsGrowAfterFiveWrongCodes() {
        for failures in 0..<5 {
            XCTAssertNil(ZBrowserCode.wait(afterFailures: failures))
        }
        XCTAssertEqual(ZBrowserCode.wait(afterFailures: 5), 60)
        XCTAssertEqual(ZBrowserCode.wait(afterFailures: 6), 300)
        XCTAssertEqual(ZBrowserCode.wait(afterFailures: 7), 900)
        XCTAssertEqual(ZBrowserCode.wait(afterFailures: 8), 3600)
        XCTAssertEqual(ZBrowserCode.wait(afterFailures: 20), 3600)
    }

    func testOnlySixDigitsAreACode() {
        XCTAssertTrue(ZBrowserCode.isValid("012345"))
        XCTAssertFalse(ZBrowserCode.isValid("12345"))
        XCTAssertFalse(ZBrowserCode.isValid("1234567"))
        XCTAssertFalse(ZBrowserCode.isValid("12a456"))
        XCTAssertFalse(ZBrowserCode.isValid("١٢٣٤٥٦"))
    }
}
