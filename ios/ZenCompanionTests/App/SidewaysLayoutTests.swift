import XCTest

@testable import ZenCompanion

/// An iPhone held sideways: the tab overview's Essentials column on the
/// left, the buttons on the right, and the cards between them.
@MainActor
final class SidewaysLayoutTests: XCTestCase {
    private var wasPhone = false

    override func setUp() {
        super.setUp()
        wasPhone = PageGridGeometry.isPhone
        PageGridGeometry.isPhone = true
    }

    override func tearDown() {
        PageGridGeometry.isPhone = wasPhone
        super.tearDown()
    }

    func testOnlyAPhoneHeldSidewaysCounts() {
        XCTAssertTrue(SidewaysLayout.applies(to: CGSize(width: 734, height: 393)))
        XCTAssertFalse(SidewaysLayout.applies(to: CGSize(width: 393, height: 852)))
        // An open iPhone Duo is nearly square either way.
        XCTAssertFalse(SidewaysLayout.applies(to: CGSize(width: 900, height: 800)))
        PageGridGeometry.isPhone = false
        XCTAssertFalse(SidewaysLayout.applies(to: CGSize(width: 1194, height: 834)))
    }

    func testAColumnFitsFourTilesOnAnIPhoneAndFiveOnAProMax() {
        // The overview's height, less the column's top and bottom margins.
        XCTAssertEqual(EssentialsLayout.perColumn(height: 393 - 14 - 18 - 12), 4)
        XCTAssertEqual(EssentialsLayout.perColumn(height: 375 - 14 - 18 - 12), 4)
        XCTAssertEqual(EssentialsLayout.perColumn(height: 440 - 14 - 18 - 12), 5)
        XCTAssertEqual(EssentialsLayout.perColumn(height: 40), 1)
    }

    func testTheColumnFitsTheHeightItWasGiven() {
        for height in stride(from: CGFloat(120), through: 500, by: 7) {
            let perColumn = EssentialsLayout.perColumn(height: height)
            let column = EssentialsLayout.columnPageHeight(perColumn: perColumn)
                + EssentialsLayout.padding * 2 + EssentialsLayout.indicatorWidth + EssentialsLayout.gap
            XCTAssertLessThanOrEqual(column, height, "\(perColumn) tiles in \(height) points")
        }
    }

    func testTilesKeepTheirUprightWidthSideways() {
        let upright = EssentialsLayout.tileWidth(width: 393)
        XCTAssertEqual(
            SidewaysLayout.essentialsWidth(screen: CGSize(width: 734, height: 393)),
            upright + EssentialsLayout.padding * 2
        )
    }

    func testCardsStayBetweenTheTwoColumns() {
        let screen = CGSize(width: 734, height: 393)
        let grid = PageGridGeometry.overview(
            screen: screen, count: 7, topInset: 0, bottomClearance: 18,
            essentialsShown: true, fold: nil
        )
        XCTAssertEqual(grid.columns, SidewaysLayout.columns)
        XCTAssertEqual(grid.essentialsHeight, 0)
        let leftEdge = PageGridGeometry.sideInset + SidewaysLayout.essentialsWidth(screen: screen)
        let rightEdge = screen.width - PageGridGeometry.sideInset - SidewaysLayout.controlsWidth
        for index in 0..<7 {
            let card = grid.frame(index: index, scroll: 0)
            XCTAssertGreaterThan(card.minX, leftEdge)
            XCTAssertLessThan(card.maxX, rightEdge)
        }
    }

    func testUprightGridIsUnchanged() {
        let screen = CGSize(width: 393, height: 852)
        let built = PageGridGeometry.overview(
            screen: screen, count: 5, topInset: 59, bottomClearance: 150,
            essentialsShown: true, fold: nil
        )
        let plain = PageGridGeometry(
            screen: screen, count: 5, topInset: 59, bottomClearance: 150,
            essentialsHeight: EssentialsLayout.height(shown: true, topInset: 59)
        )
        XCTAssertEqual(built, plain)
    }
}
