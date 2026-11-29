import UIKit
import XCTest

@testable import ZenCompanion

@MainActor
final class WhatsNewTests: XCTestCase {
    private func makeStore(
        _ preferences: FakePreferences = FakePreferences(),
        version: String = "2.0",
        release: WhatsNewRelease = .latest
    ) -> WhatsNewStore {
        WhatsNewStore(preferences: preferences, currentVersion: version, release: release)
    }

    // MARK: - Once per release

    func testReleaseTargetsVersion20() {
        XCTAssertEqual(WhatsNewRelease.latest.version, "2.0")
    }

    func testPresentsOnceForTheReleaseVersion() {
        let preferences = FakePreferences()
        let store = makeStore(preferences)

        XCTAssertTrue(store.shouldPresent)

        store.markPresented()

        XCTAssertFalse(store.shouldPresent)
        XCTAssertFalse(makeStore(preferences).shouldPresent)
    }

    // MARK: - Only for readers who used an earlier version

    func testFreshInstallOfTheReleaseSkipsTheNotes() {
        let preferences = FakePreferences()
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })

        XCTAssertEqual(preferences.string(PreferenceKeys.firstLaunchVersion, scope: .standard), "2.0")
        XCTAssertFalse(makeStore(preferences).shouldPresent)
    }

    func testUpdateFromAnEarlierVersionShowsTheNotes() {
        let preferences = FakePreferences()
        preferences.setString("1.5", PreferenceKeys.whatsNewShownVersion, scope: .standard)
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })

        XCTAssertEqual(
            preferences.string(PreferenceKeys.firstLaunchVersion, scope: .standard),
            PreferenceKeys.updatedFromEarlierVersion
        )
        XCTAssertTrue(makeStore(preferences).shouldPresent)
    }

    func testAppGroupFootprintOrStoredAccountCountsAsEarlierUse() {
        let fromCache = FakePreferences()
        fromCache.setString("space-1", PreferenceKeys.lastSpaceId, scope: .appGroup)
        WhatsNewStore.recordFirstLaunch(preferences: fromCache, currentVersion: "2.0", hasAccount: { false })
        XCTAssertTrue(makeStore(fromCache).shouldPresent)

        let fromAccount = FakePreferences()
        WhatsNewStore.recordFirstLaunch(preferences: fromAccount, currentVersion: "2.0", hasAccount: { true })
        XCTAssertTrue(makeStore(fromAccount).shouldPresent)
    }

    func testFirstLaunchIsRecordedOnlyOnce() {
        let preferences = FakePreferences()
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })
        // Later launches write preferences of their own; that is not an update.
        preferences.setBool(true, PreferenceKeys.didShowShareExtensionTip, scope: .standard)
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { true })

        XCTAssertEqual(preferences.string(PreferenceKeys.firstLaunchVersion, scope: .standard), "2.0")
        XCTAssertFalse(makeStore(preferences).shouldPresent)
    }

    func testReaderWhoStartedOnTheReleaseGetsTheNextOne() {
        let preferences = FakePreferences()
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })
        let nextRelease = WhatsNewRelease(
            version: "2.1",
            title: WhatsNewRelease.latest.title,
            subtitle: WhatsNewRelease.latest.subtitle,
            heroImage: WhatsNewRelease.latest.heroImage,
            heroAccessibilityLabel: WhatsNewRelease.latest.heroAccessibilityLabel,
            featuresHeading: WhatsNewRelease.latest.featuresHeading,
            items: WhatsNewRelease.latest.items
        )
        XCTAssertTrue(makeStore(preferences, version: "2.1", release: nextRelease).shouldPresent)
    }

    func testDoesNotPresentBeforeTheReleaseVersion() {
        XCTAssertFalse(makeStore(FakePreferences(), version: "1.5").shouldPresent)
        XCTAssertFalse(makeStore(FakePreferences(), version: "2.0.1").shouldPresent)
        XCTAssertTrue(makeStore(FakePreferences(), version: "2.0").shouldPresent)
    }

    func testPresentsAgainForANewerRelease() {
        let preferences = FakePreferences()
        makeStore(preferences, version: "2.0").markPresented()

        XCTAssertFalse(makeStore(preferences, version: "2.0").shouldPresent)
        XCTAssertFalse(makeStore(preferences, version: "2.1").shouldPresent)

        let nextRelease = WhatsNewRelease(
            version: "2.1",
            title: WhatsNewRelease.latest.title,
            subtitle: WhatsNewRelease.latest.subtitle,
            heroImage: WhatsNewRelease.latest.heroImage,
            heroAccessibilityLabel: WhatsNewRelease.latest.heroAccessibilityLabel,
            featuresHeading: WhatsNewRelease.latest.featuresHeading,
            items: WhatsNewRelease.latest.items
        )
        XCTAssertTrue(makeStore(preferences, version: "2.1", release: nextRelease).shouldPresent)
    }

    func testMarkingTwiceKeepsTheSameVersion() {
        let preferences = FakePreferences()
        let store = makeStore(preferences)

        store.markPresented()
        store.markPresented()

        XCTAssertEqual(
            preferences.string(PreferenceKeys.whatsNewShownVersion, scope: .standard),
            "2.0"
        )
    }

    // MARK: - Release notes model

    func testReleaseHasCompleteHeaderContent() {
        let release = WhatsNewRelease.latest

        XCTAssertEqual(release.title, "Meet Z-Browser")
        XCTAssertEqual(
            release.subtitle,
            "A private, ad-free browser that stays in sync with Zen."
        )
        XCTAssertEqual(release.featuresHeading, "NEW IN THIS VERSION")
        XCTAssertFalse(release.heroAccessibilityLabel.isEmpty)
    }

    func testHeroImageShipsWithTheApp() {
        let name = WhatsNewRelease.latest.heroImage
        XCTAssertEqual(name, "WhatsNewHero")
        // A missing asset renders as nothing, so check it is bundled.
        XCTAssertNotNil(UIImage(named: name), "missing hero asset \(name)")
    }

    func testItemsHaveUniqueIdsAndCompleteCopy() {
        let items = WhatsNewRelease.latest.items

        XCTAssertFalse(items.isEmpty)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "item ids must be unique")
        for item in items {
            XCTAssertFalse(item.id.isEmpty)
            XCTAssertFalse(item.title.isEmpty, "\(item.id) needs a title")
        }
    }

    func testPillsCoverZBrowsersFeaturesInOrder() {
        XCTAssertEqual(
            WhatsNewRelease.latest.items.map(\.title),
            [
                "Essentials", "Browser VPN", "Stronger ad blocking", "Downloads panel", "Backup",
                "Send to device", "Add to Home Screen", "Fullscreen", "iPad", "and more",
            ]
        )
    }

    func testPillCopyStaysShort() {
        // Pills are one short phrase each; anything longer belongs in a
        // sentence, not a pill.
        for item in WhatsNewRelease.latest.items {
            XCTAssertLessThanOrEqual(item.title.count, 24, "\(item.id) is too long for a pill")
        }
    }
}

@MainActor
final class OnboardingStoreTests: XCTestCase {
    func testFreshInstallShowsTheOnboardingUntilCompleted() {
        let preferences = FakePreferences()
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })
        let store = OnboardingStore(preferences: preferences)

        XCTAssertTrue(store.shouldPresent)
        store.markCompleted()
        XCTAssertFalse(store.shouldPresent)
        XCTAssertFalse(OnboardingStore(preferences: preferences).shouldPresent)
    }

    func testUpdateFromAnEarlierVersionSkipsTheOnboarding() {
        let preferences = FakePreferences()
        preferences.setString("1.5", PreferenceKeys.whatsNewShownVersion, scope: .standard)
        WhatsNewStore.recordFirstLaunch(preferences: preferences, currentVersion: "2.0", hasAccount: { false })

        XCTAssertFalse(OnboardingStore(preferences: preferences).shouldPresent)
    }

    func testUnrecordedFirstLaunchStaysQuiet() {
        XCTAssertFalse(OnboardingStore(preferences: FakePreferences()).shouldPresent)
    }
}
