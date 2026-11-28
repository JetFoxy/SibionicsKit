import Foundation
import LoopKit
import SibionicsCore
import XCTest
@testable import SibionicsKit
@testable import SibionicsKitUI

/// The onboarding half of the shared settings view model: variant choice, QR
/// intake, identity review, pairing, warm-up/restore activity and the one-time
/// upgrade notice.
///
/// The view model drives the real manager: every test builds a
/// `SibionicsCGMManager` over a fake transport, so no CoreBluetooth and no
/// wall-clock waits are involved. Every serial and code below is synthetic.
@MainActor
final class SibionicsOnboardingViewModelTests: XCTestCase {
    private let validQR = "\u{1D}0106972831641476112601011727010110LT4TEST0001\u{1D}21P1234567890ABCD1"
    private let foreignGS1QR = "\u{1D}0100012345600012\u{1D}10ABC1234\u{1D}21SERIAL123456"

    private final class MemoryStore: SibionicsOnboardingStore {
        var selectedVariant: SibionicsVariant?
        var upgradeNoticeShown = false
    }

    private final class FakeTransport: SibionicsTransporting {
        var onEvent: (SibionicsTransportEvent) -> Void = { _ in }
        private(set) var connectDelays: [TimeInterval] = []

        func send(_: SibionicsSessionAction) {}
        func connect(after delay: TimeInterval) { connectDelays.append(delay) }
        func stop() {}
    }

    private var journalDirectories: [URL] = []

    override func tearDown() {
        for directory in journalDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        journalDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Fixtures

    private func identity(variant: SibionicsVariant = .eu) -> SibionicsIdentity {
        SibionicsIdentity(
            serial: "SN000000000020",
            batch: "B020",
            shortCode: "ABCD9020",
            probeCode: nil,
            variant: variant
        )
    }

    private func makeManager(lastIndex: Int? = nil, variant: SibionicsVariant = .eu) -> SibionicsCGMManager {
        let state = SibionicsState(
            identity: identity(variant: variant),
            protocolMode: .unknown,
            sensitivity: 1.27,
            lastIndex: lastIndex
        )
        return makeManager(state: state)
    }

    private func makeManager(state: SibionicsState) -> SibionicsCGMManager {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sibionics-onboarding-\(UUID().uuidString)", isDirectory: true)
        journalDirectories.append(directory)
        return SibionicsCGMManager(
            state: state,
            transport: FakeTransport(),
            journalDirectory: directory
        )
    }

    private func makeViewModel(store: SibionicsOnboardingStore) -> SibionicsSettingsViewModel {
        SibionicsSettingsViewModel(
            store: store,
            makeManager: { [self] identity, sensitivity in
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sibionics-onboarding-\(UUID().uuidString)", isDirectory: true)
                journalDirectories.append(directory)
                return SibionicsCGMManager(
                    identity: identity,
                    sensitivity: sensitivity,
                    transport: FakeTransport(),
                    journalDirectory: directory
                )
            }
        )
    }

    // MARK: - Variant choice

    func testVariantSelectionPersistsBeforePairing() {
        let store = MemoryStore()
        let viewModel = makeViewModel(store: store)

        viewModel.selectVariant(.gs3)

        // The choice is written before any sensor identity exists, so leaving
        // and re-entering setup does not forget it.
        XCTAssertEqual(store.selectedVariant, .gs3)
        XCTAssertEqual(viewModel.selectedVariant, .gs3)

        let reopened = makeViewModel(store: store)
        XCTAssertEqual(reopened.selectedVariant, .gs3)

        reopened.beginScanning()
        XCTAssertTrue(reopened.submitQR(validQR))
        guard case let .review(identity) = reopened.step else {
            return XCTFail("a valid QR must advance to identity review")
        }
        XCTAssertEqual(identity.variant, .gs3)

        reopened.confirmExperimentalVariant()
        XCTAssertTrue(reopened.pair())
        XCTAssertEqual(reopened.manager?.currentState.variant, .gs3)
        XCTAssertEqual(reopened.manager?.currentState.identity, identity)
    }

    // MARK: - QR intake

    func testInvalidQRShowsErrorAndStaysOnScanner() {
        let viewModel = makeViewModel(store: MemoryStore())
        viewModel.selectVariant(.eu)
        viewModel.beginScanning()
        XCTAssertEqual(viewModel.step, .scanQR)

        XCTAssertFalse(viewModel.submitQR("not a sensor code"))
        XCTAssertEqual(viewModel.step, .scanQR)
        XCTAssertNil(viewModel.identity)
        XCTAssertNil(viewModel.manager)
        XCTAssertEqual(
            viewModel.errorMessage,
            String(
                localized: "That code is not a SiBionics sensor code. Scan the data-matrix label on the sensor package.",
                comment: "Onboarding error: the scanned text is not a sensor code at all"
            )
        )

        // A well-formed GS1 label for a different product never advances with a
        // partial identity either, and says why.
        XCTAssertFalse(viewModel.submitQR(foreignGS1QR))
        XCTAssertEqual(viewModel.step, .scanQR)
        XCTAssertNil(viewModel.identity)
        XCTAssertEqual(
            viewModel.errorMessage,
            String(
                localized: "This is a GS1 label, but not a SiBionics sensor code. Check that you scanned the sensor's own label.",
                comment: "Onboarding error: a GS1 label from another product"
            )
        )

        // The scanner works on a fresh code after a rejected one.
        XCTAssertTrue(viewModel.submitQR(validQR))
        guard case .review = viewModel.step else {
            return XCTFail("a valid QR must advance to identity review")
        }
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNotNil(viewModel.identity)
    }

    // MARK: - Post-pair activity

    func testRestoringStateShowsProgressNotReading() {
        let manager = makeManager(lastIndex: 120)
        manager.startUpgradeReplay()
        XCTAssertTrue(manager.isReplayingHistory)

        let viewModel = SibionicsSettingsViewModel(manager: manager, store: MemoryStore())

        XCTAssertEqual(viewModel.step, .progress)
        XCTAssertEqual(viewModel.activity, .restoringHistory(progress: 0))
        // The activity surface has no glucose value at all: while the replay
        // runs the screen shows transfer progress, not a reading.
        XCTAssertNotEqual(viewModel.activity, .ready)
        XCTAssertNil(viewModel.errorMessage)
    }

    // MARK: - Upgrade notice

    func testUpgradeNoticeIsShownOnce() {
        let store = MemoryStore()
        let manager = makeManager(lastIndex: 120)
        XCTAssertTrue(manager.needsUpgradeReplay)
        XCTAssertFalse(manager.isReplayingHistory)

        let viewModel = SibionicsSettingsViewModel(manager: manager, store: store)
        XCTAssertTrue(viewModel.needsUpgradeNotice)

        viewModel.acknowledgeUpgradeNotice()

        XCTAssertFalse(viewModel.needsUpgradeNotice)
        XCTAssertTrue(store.upgradeNoticeShown)
        // Acknowledging the notice is what starts the replay, before any live
        // reading can be published.
        XCTAssertTrue(manager.isReplayingHistory)

        // The same upgrade seen again in a fresh manager does not repeat the
        // notice.
        let anotherManager = makeManager(lastIndex: 120)
        XCTAssertTrue(anotherManager.needsUpgradeReplay)
        let reopened = SibionicsSettingsViewModel(manager: anotherManager, store: store)
        XCTAssertFalse(reopened.needsUpgradeNotice)

        // A migrated manager may have started rebuilding its journal before the
        // user opens the screen. The persisted migration flag keeps the notice
        // available exactly once.
        let replayed = makeManager(state: SibionicsState(
            identity: identity(),
            sensitivity: 1.27,
            lastIndex: 120,
            migratedFromLegacy: true
        ))
        replayed.startUpgradeReplay()
        XCTAssertFalse(replayed.needsUpgradeReplay)
        let afterReplay = SibionicsSettingsViewModel(manager: replayed, store: MemoryStore())
        XCTAssertTrue(afterReplay.needsUpgradeNotice)

        // A fresh pairing is not an upgrade and never shows it.
        let fresh = makeViewModel(store: MemoryStore())
        XCTAssertFalse(fresh.needsUpgradeNotice)
        fresh.selectVariant(.eu)
        fresh.beginScanning()
        XCTAssertTrue(fresh.submitQR(validQR))
        fresh.confirmExperimentalVariant()
        XCTAssertTrue(fresh.pair())
        XCTAssertFalse(fresh.needsUpgradeNotice)
    }

    // MARK: - Experimental variants

    func testExperimentalVariantRequiresExplicitConfirmation() throws {
        let variant = try XCTUnwrap(
            SibionicsVariant.allCases.first { !$0.isHardwareVerified },
            "no unverified variant left; the experimental-confirmation branch is unreachable"
        )

        let viewModel = makeViewModel(store: MemoryStore())
        viewModel.selectVariant(variant)
        XCTAssertTrue(viewModel.isExperimental)

        viewModel.beginScanning()
        XCTAssertTrue(viewModel.submitQR(validQR))

        XCTAssertFalse(viewModel.pair())
        XCTAssertNil(viewModel.manager)
        XCTAssertTrue(viewModel.showsExperimentalConfirmation)
        XCTAssertNotNil(viewModel.errorMessage)

        viewModel.confirmExperimentalVariant()
        XCTAssertTrue(viewModel.pair())
        XCTAssertNotNil(viewModel.manager)
        XCTAssertEqual(viewModel.manager?.currentState.variant, variant)
        XCTAssertFalse(viewModel.showsExperimentalConfirmation)
    }
}
