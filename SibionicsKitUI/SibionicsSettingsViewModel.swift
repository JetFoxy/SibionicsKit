import Combine
import Foundation
import LoopKit
import SibionicsCore
import SibionicsKit

/// Persisted onboarding choices: the sensor model the user picked.
///
/// It deliberately stores no sensor identity: the serial hashed into the
/// journal file and the manager's `rawState` is the only place a sensor is
/// remembered. The upgrade notice acknowledgement lives in the manager state,
/// scoped to the sensor and its session epoch, so one install cannot suppress
/// another sensor's notice.
public protocol SibionicsOnboardingStore: AnyObject {
    var selectedVariant: SibionicsVariant? { get set }
}

/// The production store. A private suite is used instead of `UserDefaults.standard`
/// so the kit never shares a domain with the host app.
public final class SibionicsOnboardingDefaultsStore: SibionicsOnboardingStore {
    private enum Key {
        static let variant = "SibionicsOnboardingVariant"
    }

    private let defaults: UserDefaults?
    private var variantCache: SibionicsVariant?

    public init(suiteName: String = "org.loopkit.SibionicsKitUI") {
        defaults = UserDefaults(suiteName: suiteName)
    }

    public var selectedVariant: SibionicsVariant? {
        get {
            defaults?.string(forKey: Key.variant)
                .flatMap(SibionicsVariant.init(rawValue:))
                ?? variantCache
        }
        set {
            variantCache = newValue
            defaults?.set(newValue?.rawValue, forKey: Key.variant)
        }
    }
}

/// Drives the pairing wizard and, after Task 21, the settings screen for one
/// sensor.
///
/// The wizard is a small explicit state machine (R62): choose a model, scan the
/// GS1 QR, review the identity, pair, then show warm-up or restore progress.
/// A rejected code never leaves ``step`` as ``Step/scanQR`` and never produces
/// an identity (R62). An unverified model needs an explicit confirmation before
/// ``pair()`` (R63). A migrated state with a cursor but no journal shows the
/// calibration-drop notice once and starts the history replay from there (R64).
@MainActor
public final class SibionicsSettingsViewModel: ObservableObject {
    public typealias ManagerFactory = (SibionicsIdentity, Float) -> SibionicsCGMManager

    /// Where the wizard is. ``Step/progress`` is also the screen settings uses:
    /// the sensor exists and only its activity is worth showing.
    public enum Step: Equatable {
        case chooseVariant
        case scanQR
        case review(SibionicsIdentity)
        case progress
    }

    /// What the paired manager is doing. There is intentionally no glucose
    /// value here: during a restore the screen shows transfer progress, not a
    /// reading (R58).
    public enum Activity: Equatable {
        case connecting
        case warmUp(endsAt: Date?)
        case restoringHistory(progress: Double?)
        case ready
        case failed(Failure)
    }

    /// A typed failure with user-facing, localized copy. The manager reports a
    /// stable ``SibionicsFailure`` kind; its English diagnostic stays in the
    /// logger and is never primary UI text.
    public enum Failure: Equatable {
        case wrongVariant
        case addressUnavailable
        case historyRestoreTimedOut
        case setupTimedOut
        case authenticationFailed
        case linkLost

        public var message: String {
            switch self {
            case .wrongVariant:
                return String(
                    localized: "The sensor is not answering as the selected model. Re-run setup with the model printed on the package.",
                    comment: "Post-pair failure: the sensor answered with another model's protocol"
                )
            case .addressUnavailable:
                return String(
                    localized: "The sensor's Bluetooth address could not be read. Keep the sensor nearby and try again.",
                    comment: "Post-pair failure: the sensor's BLE address could not be resolved"
                )
            case .historyRestoreTimedOut:
                return String(
                    localized: "History restore timed out. Readings resume when the sensor's stored data is available.",
                    comment: "Post-pair failure: the history transfer exceeded its window"
                )
            case .setupTimedOut:
                return String(
                    localized: "Connection setup timed out. Move closer to the sensor and try again.",
                    comment: "Post-pair failure: the setup window expired before the sensor answered"
                )
            case .authenticationFailed:
                return String(
                    localized: "The sensor rejected the connection. Check the sensor model and try again.",
                    comment: "Post-pair failure: the sensor rejected authentication"
                )
            case .linkLost:
                return String(
                    localized: "The sensor link was lost. The app will keep trying.",
                    comment: "Post-pair failure: a sensor link dropped"
                )
            }
        }

        /// Map the manager's stable kind. No message text is compared, so a
        /// wording change cannot reclassify a failure.
        public init(_ failure: SibionicsFailure) {
            switch failure {
            case .historyTimeout: self = .historyRestoreTimedOut
            case .setupTimeout: self = .setupTimedOut
            case .authenticationFailed: self = .authenticationFailed
            case .linkLost, .unknown: self = .linkLost
            }
        }
    }

    @Published public private(set) var step: Step
    @Published public private(set) var selectedVariant: SibionicsVariant
    @Published public private(set) var identity: SibionicsIdentity?
    @Published public private(set) var activity: Activity?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var isExperimentalConfirmed: Bool
    /// Set when pairing was blocked pending the experimental confirmation. The
    /// view presents a confirmation dialog from this flag.
    @Published public var showsExperimentalConfirmation = false
    @Published public private(set) var needsUpgradeNotice = false
    @Published public private(set) var manager: SibionicsCGMManager?

    public let store: SibionicsOnboardingStore
    private let now: () -> Date
    private let makeManager: ManagerFactory
    private var statusObserver: StatusObserver?

    /// - Parameters:
    ///   - manager: an existing manager for the settings screen or a migrated
    ///     setup. Nil starts a fresh pairing.
    ///   - store: persisted choices, injectable for tests.
    ///   - now: the clock the warm-up countdown uses.
    ///   - makeManager: builds the manager at pairing. Tests inject a fake
    ///     transport; production uses the CoreBluetooth transport.
    public init(
        manager: SibionicsCGMManager? = nil,
        store: SibionicsOnboardingStore = SibionicsOnboardingDefaultsStore(),
        now: @escaping () -> Date = Date.init,
        makeManager: ManagerFactory? = nil
    ) {
        self.store = store
        self.now = now
        self.makeManager = makeManager ?? { identity, sensitivity in
            SibionicsCGMManager(identity: identity, sensitivity: sensitivity)
        }

        let variant = manager?.currentState.variant ?? store.selectedVariant ?? .eu
        self.selectedVariant = variant
        self.isExperimentalConfirmed = variant.isHardwareVerified
        self.step = manager == nil ? .chooseVariant : .progress
        self.manager = manager

        if manager != nil {
            observeManager()
            refresh()
        }
    }

    // MARK: - Variant choice

    /// Whether the chosen model still lacks hardware validation (R63).
    public var isExperimental: Bool {
        !selectedVariant.isHardwareVerified
    }

    /// Persist the choice immediately, before an identity exists, so leaving and
    /// re-entering setup keeps it. A changed model revokes an earlier
    /// confirmation: the confirmation is about one model, not about pairing.
    public func selectVariant(_ variant: SibionicsVariant) {
        selectedVariant = variant
        isExperimentalConfirmed = variant.isHardwareVerified
        showsExperimentalConfirmation = false
        errorMessage = nil
        store.selectedVariant = variant
    }

    public func beginScanning() {
        errorMessage = nil
        step = .scanQR
    }

    public func returnToVariantSelection() {
        errorMessage = nil
        identity = nil
        step = .chooseVariant
    }

    /// Report a camera problem on the scanner screen. It uses the same field as
    /// a rejected code so the user sees one explanation at a time.
    public func reportScannerFailure(_ message: String) {
        guard step == .scanQR else { return }
        errorMessage = message
    }

    // MARK: - QR intake

    /// Accept a scanned or pasted GS1 payload.
    ///
    /// Only a complete SiBionics GS1 code advances the wizard: the strict parse
    /// must yield a GTIN and the identity derivation must succeed. A rejected
    /// code leaves the user on the scanner with a reason and no partial
    /// identity (R62).
    @discardableResult
    public func submitQR(_ raw: String) -> Bool {
        guard step == .scanQR else { return false }

        guard let parsed = SibionicsQR.parse(raw),
              !parsed.gtin.isEmpty,
              let identity = SibionicsQR.identity(
                  raw: raw,
                  variant: selectedVariant,
                  bleName: ""
              )
        else {
            errorMessage = Self.rejectedQRMessage(for: raw)
            return false
        }

        self.identity = identity
        errorMessage = nil
        step = .review(identity)
        return true
    }

    private static func rejectedQRMessage(for raw: String) -> String {
        let cleaned = raw.uppercased()
            .replacingOccurrences(of: "]D2", with: "")
            .filter { $0.isLetter || $0.isNumber || $0 == "\u{1D}" }

        if cleaned.contains("0697283164") {
            return String(
                localized: "This SiBionics sensor code is incomplete or damaged. Scan the label again.",
                comment: "Onboarding error: a SiBionics QR payload that did not fully parse"
            )
        }
        if hasGS1Header(cleaned) {
            return String(
                localized: "This is a GS1 label, but not a SiBionics sensor code. Check that you scanned the sensor's own label.",
                comment: "Onboarding error: a GS1 label from another product"
            )
        }
        return String(
            localized: "That code is not a SiBionics sensor code. Scan the data-matrix label on the sensor package.",
            comment: "Onboarding error: the scanned text is not a sensor code at all"
        )
    }

    private static func hasGS1Header(_ cleaned: String) -> Bool {
        var characters = Array(cleaned)
        if characters.first == "\u{1D}" {
            characters.removeFirst()
        }
        guard characters.count >= 16, characters[0] == "0", characters[1] == "1" else {
            return false
        }
        return characters[2..<16].allSatisfy { ("0"..."9").contains($0) }
    }

    // MARK: - Confirmation and pairing

    /// Accept the experimental-model warning. The caller pairs afterwards.
    public func confirmExperimentalVariant() {
        isExperimentalConfirmed = true
        showsExperimentalConfirmation = false
    }

    /// Create the manager for the reviewed identity.
    ///
    /// Returns false without a manager when the model is experimental and the
    /// user has not confirmed, or when there is no reviewed identity.
    @discardableResult
    public func pair() -> Bool {
        guard case let .review(identity) = step else { return false }

        guard identity.variant.isHardwareVerified || isExperimentalConfirmed else {
            showsExperimentalConfirmation = true
            errorMessage = String(
                localized: "This sensor model is experimental. Confirm that you understand the risk before pairing.",
                comment: "Onboarding error: pairing an unverified sensor model without confirmation"
            )
            return false
        }

        let sensitivity = SibionicsSensitivity.sensitivityFor(
            shortCode: identity.shortCode,
            variant: identity.variant,
            probeCode: identity.probeCode
        )
        let manager = makeManager(identity, sensitivity)
        self.manager = manager
        self.identity = identity
        step = .progress
        activity = .connecting
        errorMessage = nil
        showsExperimentalConfirmation = false
        observeManager()
        refresh()
        return true
    }

    // MARK: - Manager activity

    /// Re-read the manager's state. The status observer calls this on every
    /// manager update; the view model also calls it when the screen appears.
    public func refresh() {
        guard let manager else {
            activity = nil
            return
        }
        refreshUpgradeNotice()

        if manager.isReplayingHistory {
            activity = .restoringHistory(progress: manager.historyReplayProgress)
            return
        }

        switch manager.connectionStatus {
        case .restoringHistory:
            activity = .restoringHistory(progress: manager.historyReplayProgress)
        case let .failed(failure):
            activity = .failed(Failure(failure))
        case .wrongVariant:
            activity = .failed(.wrongVariant)
        case .addressUnavailable:
            activity = .failed(.addressUnavailable)
        case .streaming:
            if manager.cgmManagerStatus.inSensorWarmup {
                activity = .warmUp(endsAt: warmupEnd(for: manager))
            } else {
                activity = .ready
            }
        case .idle, .scanning, .connecting, .authenticating, .syncing:
            activity = .connecting
        }

        if case .restoringHistory = activity, manager.lastReplayError != nil {
            activity = .failed(.historyRestoreTimedOut)
        }
    }

    private func warmupEnd(for manager: SibionicsCGMManager) -> Date? {
        guard let start = manager.currentState.sessionStart else { return nil }
        let end = start.addingTimeInterval(SibionicsCGMManager.warmupDuration)
        return end > now() ? end : nil
    }

    private func observeManager() {
        guard let manager, statusObserver == nil else { return }
        let observer = StatusObserver { [weak self] in
            self?.refresh()
        }
        manager.addStatusObserver(observer, queue: .main)
        statusObserver = observer
    }

    // MARK: - Upgrade notice

    /// Show the manager's calibration-drop notice. The manager persists the
    /// notice and its acknowledgement, independently of the wizard's own view
    /// model, so Home shows the highlight even if settings is never opened.
    private func refreshUpgradeNotice() {
        needsUpgradeNotice = manager?.needsUpgradeNotice ?? false
    }

    /// Acknowledge the notice and start the replay only when one is still
    /// needed. If the manager's own replay already completed, this must not
    /// clear and download the same journal again (R64).
    public func acknowledgeUpgradeNotice() {
        guard let manager else { return }
        manager.acknowledgeUpgradeNotice()
        if manager.needsUpgradeReplay {
            manager.startUpgradeReplay()
        }
        needsUpgradeNotice = manager.needsUpgradeNotice
        refresh()
    }

    private final class StatusObserver: CGMManagerStatusObserver {
        private let onChange: @MainActor () -> Void

        init(onChange: @escaping @MainActor () -> Void) {
            self.onChange = onChange
        }

        nonisolated func cgmManager(_: CGMManager, didUpdate _: CGMManagerStatus) {
            Task { @MainActor [onChange] in
                onChange()
            }
        }
    }
}
