import CryptoKit
import Foundation
import HealthKit
import LoopKit
import SibionicsCore

/// One status message the kit asks LoopKit to show.
public struct SibionicsStatusHighlight: DeviceStatusHighlight, Equatable {
    public let localizedMessage: String
    public let imageName: String
    public let state: DeviceStatusHighlightState

    public init(
        localizedMessage: String,
        imageName: String,
        state: DeviceStatusHighlightState
    ) {
        self.localizedMessage = localizedMessage
        self.imageName = imageName
        self.state = state
    }
}

/// The share of the sensor's official lifetime that has elapsed.
public struct SibionicsLifecycleProgress: DeviceLifecycleProgress, Equatable {
    public let percentComplete: Double
    public let progressState: DeviceLifecycleProgressState

    public init(
        percentComplete: Double,
        progressState: DeviceLifecycleProgressState
    ) {
        self.percentComplete = percentComplete
        self.progressState = progressState
    }
}

/// The kit's `CGMManager`.
///
/// It owns the persisted ``SibionicsState``, the stock pipeline snapshot, the
/// append-only sample journal and the pure ``SibionicsConnectionSession``. The
/// transport is the only CoreBluetooth-facing dependency and is injected so the
/// whole reading path can run against a fake in tests (R51).
///
/// Publication rules (R52/R53): a value reaches LoopKit only when the pipeline
/// produced a finite value inside 39...500 mg/dL, the sensor is past its
/// warm-up, and the session is not restoring history. No trend is invented;
/// `trend` and `trendRate` are always nil.
///
/// **Two start anchors.** Warm-up may use an approximate start — a persisted
/// unverified start, a reading-derived start, or the clock-filled start of a
/// confirmed restart whose page carries no event time — because suppressing a
/// warming sensor's values for an approximately correct window is safer than
/// publishing them. Lifetime progress and the 22-day reset may only use a start
/// that came from sensor samples.
///
/// Every state write goes through ``mutate(samples:_:)`` (R54), which persists
/// through LoopKit's `rawState` and appends the page's source samples to the
/// journal in the same call. The journal directory is created here; the file
/// name is the hashed identifier carried by the state (R48).
public final class SibionicsCGMManager: CGMManager {
    /// Kept identical to the previous manager so an existing Trio configuration
    /// resolves to this type after the upgrade (R55).
    public static let pluginIdentifier = "SiBionicsCGMManager"

    public static let localizedTitle = "SiBionics"

    /// The site warm-up the previous SiBionics driver suppressed readings for.
    /// Every variant shares it; it is only applied when the sensor's own start
    /// is verified, never to a pairing-time guess.
    public static let warmupDuration: TimeInterval = 120 * 60

    /// A glucose value older than this is not a current value: it may not move
    /// the reset comfort gate (Task 17 residual). Fifteen minutes is three
    /// reading intervals and two missed pages.
    public static let maximumReadingAge: TimeInterval = 15 * 60

    /// Values outside this range are dropped before they can reach Trio's loop.
    public static let minimumGlucoseMgdl: Float = 39
    public static let maximumGlucoseMgdl: Float = 500

    private let lock = NSRecursiveLock()
    private var state: SibionicsState
    private let pipeline: SibionicsStockPipeline
    private let journal: SibionicsSampleJournal
    let session: SibionicsConnectionSession
    private let transport: SibionicsTransporting
    private let now: () -> Date
    private let sampleIdentifierPrefix: String

    private let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()
    private final class StatusObserver {
        weak var observer: (any CGMManagerStatusObserver)?
        let queue: DispatchQueue

        init(observer: any CGMManagerStatusObserver, queue: DispatchQueue) {
            self.observer = observer
            self.queue = queue
        }
    }

    private var statusObservers: [StatusObserver] = []
    private var pendingSamples: [NewGlucoseSample] = []
    private var recentReadings: [(mgdl: Float, at: Date)] = []
    private var lastCommunicationDate: Date?
    private var deadlineWorkItem: DispatchWorkItem?

    // MARK: - Construction

    /// Build a manager from persisted state.
    ///
    /// - Parameters:
    ///   - state: the decoded state. Its pipeline snapshot is bound to the
    ///     identity serial and the state's sensitivity; a foreign or damaged
    ///     snapshot is dropped and the pipeline cold-starts.
    ///   - transport: the transport to drive. Nil builds the CoreBluetooth
    ///     transport from the identity; tests pass a fake.
    ///   - journalDirectory: the directory that holds the state's journal file.
    ///     Nil uses `Application Support/SibionicsKit`; tests pass a temporary
    ///     directory.
    ///   - now: the clock. Tests inject a mutable one.
    public init(
        state: SibionicsState,
        transport: SibionicsTransporting? = nil,
        journalDirectory: URL? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        var restoredState = state
        let pipeline = SibionicsStockPipeline(
            sensorID: state.identity.serial,
            variant: state.variant,
            sensitivity: state.sensitivity
        )
        if let snapshot = state.pipeline, !pipeline.restore(snapshot) {
            // The bytes belong to another sensor or sensitivity. Keep the
            // pipeline cold rather than reporting a value from foreign state.
            restoredState.pipeline = nil
            SibionicsLogger.warning(
                "pipeline snapshot rejected for \(SibionicsLogger.identifier(state.identity.serial)); cold start"
            )
        }

        let directory = Self.journalDirectory(journalDirectory)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            SibionicsLogger.error("journal directory could not be created")
        }

        let digest = SHA256.hash(data: Data(
            state.identity.serial
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
                .utf8
        ))
        self.state = restoredState
        self.pipeline = pipeline
        self.journal = SibionicsSampleJournal(
            url: directory.appendingPathComponent(restoredState.journalFile)
        )
        self.session = SibionicsConnectionSession(
            identity: restoredState.identity,
            protocolMode: restoredState.protocolMode,
            // An unverified start is a pairing-time guess. The session must
            // derive the start from the sensor's own first reading instead of
            // trusting it, or the warm-up gate silently disappears.
            sessionStart: restoredState.sessionStartVerified ? restoredState.sessionStart : nil,
            now: now
        )
        self.now = now
        self.sampleIdentifierPrefix = digest.prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()

        let transport = transport ?? SibionicsCentralTransport(
            restoreIdentifier: SibionicsCentralTransport.restoreIdentifier(
                forSensor: restoredState.identity.serial
            ),
            sensorName: restoredState.identity.serial
        )
        self.transport = transport

        session.setLastIndex(restoredState.lastIndex ?? 0)
        transport.onEvent = { [weak self] event in
            self?.receive(event)
        }

        SibionicsLogger.info(
            "manager started for \(SibionicsLogger.identifier(restoredState.identity.serial)), "
                + "variant \(restoredState.variant.rawValue)"
        )
        transport.connect(after: 0)
        lock.lock()
        scheduleDeadline()
        lock.unlock()
    }

    /// Restore a manager from LoopKit's `rawState`. A state that cannot be
    /// decoded, including the previous manager's legacy dictionary, returns nil
    /// only when it carries no usable sensor identity.
    public convenience init?(rawState: RawStateValue) {
        guard let state = SibionicsStateDecoder.decode(rawState) else { return nil }
        self.init(state: state)
    }

    /// Build a manager for a sensor selected during onboarding.
    public convenience init(
        identity: SibionicsIdentity,
        variant: SibionicsVariant? = nil,
        sensitivity: Float,
        transport: SibionicsTransporting? = nil,
        journalDirectory: URL? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.init(
            state: SibionicsState(
                identity: identity,
                variant: variant,
                sensitivity: sensitivity
            ),
            transport: transport,
            journalDirectory: journalDirectory,
            now: now
        )
    }

    deinit {
        deadlineWorkItem?.cancel()
        transport.stop()
    }

    // MARK: - CGMManager

    public var pluginIdentifier: String { Self.pluginIdentifier }

    public var localizedTitle: String { Self.localizedTitle }

    public weak var cgmManagerDelegate: CGMManagerDelegate? {
        get { delegate.delegate }
        set { delegate.delegate = newValue }
    }

    public var delegateQueue: DispatchQueue! {
        get { delegate.queue }
        set { delegate.queue = newValue }
    }

    public var appURL: URL? { nil }

    public var providesBLEHeartbeat: Bool { true }

    public var providesOwnGlucoseAlerts: Bool { false }

    public var managedDataInterval: TimeInterval? { nil }

    public static var healthKitStorageDelay: TimeInterval { 0 }

    /// Upload is not part of this kit.
    public var shouldSyncToRemoteService: Bool { false }

    /// The vendor pipeline supplies factory-calibrated values; there is no
    /// manual calibration surface (R53).
    public var supportsManualCalibration: Bool { false }

    /// One reading per minute, not LoopKit's five-minute default.
    public var expectedGlucoseSampleInterval: TimeInterval {
        SibionicsSessionPolicy.readingInterval
    }

    public var glucoseDisplay: GlucoseDisplayable? {
        // No trend is invented and the kit has no display-specific thresholds.
        nil
    }

    public var isOnboarded: Bool { true }

    public var inSignalLoss: Bool { false }

    public var isInoperable: Bool {
        withLock { Self.isTerminal(session.status) }
    }

    public var localizedInoperableDescription: String? {
        withLock {
            switch session.status {
            case .wrongVariant:
                return "The sensor is not answering with the configured model."
            case .addressUnavailable:
                return "The sensor's Bluetooth address could not be read."
            default:
                return nil
            }
        }
    }

    public var rawState: RawStateValue {
        withLock { state.rawState }
    }

    /// The decoded state, for settings and for the history-replay task.
    public var currentState: SibionicsState {
        withLock { state }
    }

    public var cgmManagerStatus: CGMManagerStatus {
        withLock {
            let terminal = Self.isTerminal(session.status)
            let warming = isWarmingUp(now: now())
            return CGMManagerStatus(
                hasValidSensorSession: !terminal && hasSensorLife(now: now()),
                inSensorWarmup: !terminal && warming,
                isInoperable: terminal,
                lastCommunicationDate: lastCommunicationDate,
                device: device
            )
        }
    }

    public var cgmStatusHighlight: DeviceStatusHighlight? {
        withLock {
            Self.statusHighlight(
                for: session.status,
                warmingUp: isWarmingUp(now: now())
            )
        }
    }

    public var cgmLifecycleProgress: DeviceLifecycleProgress? {
        withLock {
            guard let start = lifetimeAnchor() else { return nil }

            let lifetime = state.variant.officialLifetime
            guard lifetime > 0 else { return nil }
            let age = now().timeIntervalSince(start)
            guard age >= 0 else { return nil }

            let fraction = min(max(age / lifetime, 0), 1)
            let progressState: DeviceLifecycleProgressState
            if fraction >= 1 {
                progressState = .critical
            } else if fraction >= 0.8 {
                progressState = .warning
            } else {
                progressState = .normalCGM
            }
            return SibionicsLifecycleProgress(
                percentComplete: fraction,
                progressState: progressState
            )
        }
    }

    public var device: HKDevice? {
        withLock {
            HKDevice(
                name: Self.localizedTitle,
                manufacturer: "SiBionics",
                model: state.variant.displayName,
                hardwareVersion: nil,
                firmwareVersion: nil,
                softwareVersion: nil,
                localIdentifier: "sibionics-\(sampleIdentifierPrefix)",
                udiDeviceIdentifier: nil
            )
        }
    }

    /// Readings are buffered as they arrive and handed to LoopKit here, one
    /// minute apart. Data that predates the delegate's filter date is dropped.
    public func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        let threshold = cgmManagerDelegate?.startDateToFilterNewData(for: self)
        lock.lock()
        var samples = pendingSamples
        pendingSamples.removeAll()
        lock.unlock()

        if let threshold {
            samples = samples.filter { $0.date >= threshold }
        }
        completion(samples.isEmpty ? .noData : .newData(samples))
    }

    public func addStatusObserver(_ observer: CGMManagerStatusObserver, queue: DispatchQueue) {
        lock.lock()
        statusObservers.removeAll { $0.observer == nil || $0.observer === observer }
        statusObservers.append(StatusObserver(observer: observer, queue: queue))
        lock.unlock()
    }

    public func removeStatusObserver(_ observer: CGMManagerStatusObserver) {
        lock.lock()
        statusObservers.removeAll { $0.observer == nil || $0.observer === observer }
        lock.unlock()
    }

    public func delete() async {
        deadlineWorkItem?.cancel()
        deadlineWorkItem = nil
        transport.stop()
        await cgmManagerDelegate?.cgmManagerWantsDeletion(self)
    }

    // MARK: - Pluggable and alerts

    public func initializationComplete(for _: [Pluggable]) {}

    public func markAsDepedency(_: Bool) {}

    public func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier) async throws {}

    public func getSoundBaseURL() -> URL? { nil }

    public func getSounds() -> [Alert.Sound] { [] }

    public var debugDescription: String {
        withLock {
            """
            ## \(String(describing: type(of: self)))
            * sensor: \(SibionicsLogger.identifier(state.identity.serial))
            * variant: \(state.variant.rawValue)
            * protocol: \(state.protocolMode)
            * session: \(session.status)
            * lastIndex: \(state.lastIndex.map(String.init) ?? "unknown")
            * lastReading: \(state.lastReadingAt.map(String.init(describing:)) ?? "none")
            """
        }
    }

    // MARK: - Transport events and the session

    private func receive(_ event: SibionicsTransportEvent) {
        lock.lock()
        if Self.isCommunication(event) {
            lastCommunicationDate = now()
        }

        let wasRestoring = session.status == .restoringHistory
        let actions = session.handle(event)
        var statusChanged = apply(actions)

        if case let .notification(tag, data) = event,
           tag == SibionicsTransportCharacteristic.notifyFF31 {
            statusChanged = ingest(data, history: wasRestoring) || statusChanged
        }

        persistRuntimeState()
        maybeReconnect()
        scheduleDeadline()
        if statusChanged {
            SibionicsLogger.info("session \(session.status)")
        }
        lock.unlock()

        if statusChanged {
            notifyStatus()
        }
    }

    private func deadlineFired() {
        lock.lock()
        let statusChanged = apply(session.tick())
        persistRuntimeState()
        maybeReconnect()
        scheduleDeadline()
        lock.unlock()

        if statusChanged {
            notifyStatus()
        }
    }

    /// Evaluate the session's armed windows on the injected clock. Production
    /// reaches this through the scheduled deadline; tests call it directly.
    func tick() {
        deadlineFired()
    }

    /// Execute session actions and report whether the visible status changed.
    @discardableResult
    private func apply(_ actions: [SibionicsSessionAction]) -> Bool {
        var statusChanged = false
        for action in actions {
            switch action {
            case .publishStatus:
                statusChanged = true
            case let .requestHistory(from):
                requestHistory(from: from)
            case .write, .enableNotify, .resolveAddress, .disconnect:
                transport.send(action)
            }
        }
        return statusChanged
    }

    /// Ask the sensor for the page at `from`.
    ///
    /// The transport deliberately drops `.requestHistory`; the manager turns it
    /// into the protocol's own data request. Task 19 owns what to do with the
    /// replayed pages beyond processing and journalling them here.
    private func requestHistory(from index: Int) {
        let index = max(index, 0)
        session.setLastIndex(index)

        let packet: [UInt8]
        switch session.protocolMode {
        case .chinese:
            packet = SibionicsHandshake.chineseDataRequest(
                lastIndex: index,
                address: session.resolvedAddress
            )
        case .unknown, .v120:
            packet = SibionicsHandshake.dataRequest(lastIndex: index)
        }
        transport.send(.write(SibionicsTransportCharacteristic.writeFF32, Data(packet)))
        SibionicsLogger.info("history page requested at index \(index)")
    }

    // MARK: - Reading path

    /// Decode one notification and feed it to the session and pipeline.
    ///
    /// Returns true when a published reading changed the visible status.
    @discardableResult
    private func ingest(_ data: Data, history: Bool) -> Bool {
        guard let readings = SibionicsDecoder.readings(
            from: [UInt8](data),
            variant: state.variant,
            history: history
        ), !readings.isEmpty
        else { return false }

        // The pipeline requires ascending contiguous input; a page may arrive
        // in wire order or descending.
        let ordered = readings.sorted { $0.index < $1.index }
        let now = now()
        let pageIsLive = !history
            || ordered.contains { Self.isCurrent($0.eventTime, now: now) }
        var statusChanged = apply(session.handleReadings(ordered, live: pageIsLive))

        // A page that proved a session restart is set aside for the replay from
        // index 0; feeding it to the pipeline now would create a gap.
        guard session.status != .restoringHistory else { return statusChanged }

        statusChanged = process(ordered, now: now) || statusChanged
        return statusChanged
    }

    private func process(_ readings: [SibionicsReading], now: Date) -> Bool {
        let warmingUp = isWarmingUp(now: now)
        var sources: [SibionicsSourceSample] = []
        sources.reserveCapacity(readings.count)

        var published: [(index: Int, mgdl: Float, at: Date)] = []
        for reading in readings {
            if let value = pipeline.process(reading),
               !warmingUp,
               let mgdl = Self.publishableGlucose(value) {
                published.append((reading.index, mgdl, reading.eventTime))
            }
            sources.append(
                SibionicsSourceSample(
                    index: reading.index,
                    timestamp: reading.eventTime,
                    rawMmol: reading.rawMmol,
                    temperatureC: reading.temperatureC,
                    impedance: reading.impedance,
                    variant: state.variant
                )
            )
        }

        let snapshot = SibionicsPipelineSnapshot(
            sensitivity: state.sensitivity,
            data: pipeline.snapshot()
        )

        mutate(samples: sources) { state in
            for sample in published {
                state.lastGlucoseMgdl = sample.mgdl
                state.lastReadingAt = sample.at
            }
            state.pipeline = snapshot.data
        }

        for sample in published {
            recentReadings.append((sample.mgdl, sample.at))
        }
        if recentReadings.count > 2 {
            recentReadings.removeFirst(recentReadings.count - 2)
        }

        guard !published.isEmpty else { return false }
        SibionicsLogger.info("published \(published.count) reading(s)")

        let samples = published.map { sample in
            NewGlucoseSample(
                date: sample.at,
                quantity: LoopQuantity(
                    unit: .milligramsPerDeciliter,
                    doubleValue: Double(sample.mgdl)
                ),
                condition: nil,
                trend: nil,
                trendRate: nil,
                isDisplayOnly: false,
                wasUserEntered: false,
                syncIdentifier: syncIdentifierLocked(index: sample.index),
                syncVersion: 1,
                device: device,
                isBackfill: !Self.isCurrent(sample.at, now: now)
            )
        }

        lock.lock()
        pendingSamples.append(contentsOf: samples)
        lock.unlock()

        delegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.cgmManager(self, hasNew: .newData(samples))
        }
        return true
    }

    // MARK: - Persistence

    /// Bring the persisted fields the runtime learned back into the state.
    private func persistRuntimeState() {
        mutate { state in
            state.protocolMode = session.protocolMode
            if let address = session.resolvedAddress {
                state.address = address
            }
            if state.lastIndex != session.lastIndex {
                state.lastIndex = session.lastIndex
            }
            if let start = session.sessionStart {
                if start != state.sessionStart {
                    // A new tracked session (a restart, or the first reading of
                    // a fresh sensor) replaces the stored start. Its verified
                    // flag is the session's, so a clock-filled start stays
                    // unverified.
                    state.sessionStart = start
                    state.sessionStartVerified = session.sessionStartVerified
                } else if session.sessionStartVerified {
                    state.sessionStartVerified = true
                }
            }
        }
    }

    /// The single state write path (R54): one change, one raw-state
    /// notification, one journal append.
    private func mutate(samples: [SibionicsSourceSample] = [], _ change: (inout SibionicsState) -> Void) {
        lock.lock()
        let before = state
        change(&state)
        let changed = state != before
        if !samples.isEmpty {
            journal.append(contentsOf: samples)
        }
        lock.unlock()

        guard changed || !samples.isEmpty else { return }
        delegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.cgmManagerDidUpdateState(self)
        }
    }

    // MARK: - Status and timing

    private func maybeReconnect() {
        guard !Self.isTerminal(session.status), let delay = session.reconnectDelay else { return }
        transport.connect(after: delay)
    }

    private func scheduleDeadline() {
        deadlineWorkItem?.cancel()
        guard let next = session.nextDeadline else {
            deadlineWorkItem = nil
            return
        }
        let interval = max(next.timeIntervalSince(now()), 0.05)
        let work = DispatchWorkItem { [weak self] in
            self?.deadlineFired()
        }
        deadlineWorkItem = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func notifyStatus() {
        let status = cgmManagerStatus
        lock.lock()
        let observers = statusObservers
        lock.unlock()

        for entry in observers {
            guard let observer = entry.observer else { continue }
            entry.queue.async { [weak self] in
                guard let self else { return }
                observer.cgmManager(self, didUpdate: status)
            }
        }

        delegate.notify { [weak self] delegate in
            guard let self else { return }
            delegate?.cgmManager(self, didUpdate: status)
        }
    }

    private func isWarmingUp(now: Date) -> Bool {
        // Approximate is enough: never publish a warming sensor's values.
        guard let start = warmupAnchor() else { return false }
        let age = now.timeIntervalSince(start)
        return age >= 0 && age < Self.warmupDuration
    }

    private func hasSensorLife(now: Date) -> Bool {
        guard let start = lifetimeAnchor() else { return true }
        let age = now.timeIntervalSince(start)
        return age < state.variant.expectedLifetime
    }

    /// The approximate start warm-up may use: a verified start when there is
    /// one, otherwise the unverified start the session or state carries (for
    /// example, the clock-filled start of a restart whose page has no event
    /// time). Suppressing for an approximate window is safer than publishing.
    private func warmupAnchor() -> Date? {
        lifetimeAnchor() ?? session.sessionStart ?? state.sessionStart
    }

    /// The start lifetime progress and the reset may use: sensor-derived only.
    private func lifetimeAnchor() -> Date? {
        if state.sessionStartVerified, let start = state.sessionStart {
            return start
        }
        if session.sessionStartVerified, let start = session.sessionStart {
            return start
        }
        return nil
    }

    private static func isCommunication(_ event: SibionicsTransportEvent) -> Bool {
        switch event {
        case .connected, .disconnected, .notification, .writeCompleted:
            return true
        case .servicesResolved, .addressResolved, .centralStateChanged:
            return false
        }
    }

    /// Whether a sample belongs to the live frontier rather than a backlog page:
    /// 90 seconds behind the phone clock (one missed page plus slack) and up to
    /// ten minutes ahead (the sensor clock may lead).
    private static func isCurrent(_ date: Date, now: Date) -> Bool {
        let delta = date.timeIntervalSince(now)
        return delta >= -90 && delta <= 10 * 60
    }

    private static func isTerminal(_ status: SibionicsSessionStatus) -> Bool {
        switch status {
        case .wrongVariant, .addressUnavailable:
            return true
        default:
            return false
        }
    }

    private static func statusHighlight(
        for status: SibionicsSessionStatus,
        warmingUp: Bool
    ) -> DeviceStatusHighlight? {
        switch status {
        case .wrongVariant:
            return SibionicsStatusHighlight(
                localizedMessage: String(
                    localized: "Wrong sensor model",
                    comment: "CGM status: the configured sensor model did not answer"
                ),
                imageName: "exclamationmark.circle.fill",
                state: .critical
            )
        case .addressUnavailable:
            return SibionicsStatusHighlight(
                localizedMessage: String(
                    localized: "Sensor address unavailable",
                    comment: "CGM status: the BLE address could not be resolved"
                ),
                imageName: "exclamationmark.circle.fill",
                state: .critical
            )
        case let .failed(message):
            return SibionicsStatusHighlight(
                localizedMessage: message,
                imageName: "exclamationmark.circle.fill",
                state: .warning
            )
        case .restoringHistory:
            return SibionicsStatusHighlight(
                localizedMessage: String(
                    localized: "Restoring history",
                    comment: "CGM status: history replay is in progress"
                ),
                imageName: "arrow.clockwise",
                state: .normalCGM
            )
        case .streaming:
            return warmingUp ? warmupHighlight : nil
        case .scanning, .connecting, .authenticating, .syncing:
            return warmingUp
                ? warmupHighlight
                : SibionicsStatusHighlight(
                    localizedMessage: String(
                        localized: "Connecting",
                        comment: "CGM status: the sensor link is being established"
                    ),
                    imageName: "dot.radiowaves.left.and.right",
                    state: .normalCGM
                )
        case .idle:
            return nil
        }
    }

    private static var warmupHighlight: SibionicsStatusHighlight {
        SibionicsStatusHighlight(
            localizedMessage: String(
                localized: "Sensor warm-up",
                comment: "CGM status: the sensor is still warming up"
            ),
            imageName: "clock",
            state: .normalCGM
        )
    }

    // MARK: - Reset input

    /// The comfort-gate glucose, only while it is a current value.
    func freshGlucoseForReset(now: Date) -> Float? {
        withLock {
            guard let value = state.lastGlucoseMgdl, let at = state.lastReadingAt else {
                return nil
            }
            let age = now.timeIntervalSince(at)
            guard age >= 0, age <= Self.maximumReadingAge else { return nil }
            return Self.publishableGlucose(value)
        }
    }

    /// The reset decision for one moment. Task 19 performs the reset; this only
    /// feeds `SibionicsResetPolicy` values the manager can justify: an unverified
    /// start decides nothing, a stale reading is no value, and a rate that was
    /// not measured is no rate.
    func resetDecision(now: Date) -> SibionicsResetPolicy.Decision {
        withLock {
            guard state.variant == .sibionics2, let start = lifetimeAnchor() else {
                return SibionicsResetPolicy.Decision()
            }

            let glucose: Float = freshGlucoseForReset(now: now) ?? .nan
            let rate: Float = rateForReset(now: now) ?? .nan
            return SibionicsResetPolicy.evaluate(
                now: now,
                start: start,
                autoResetDays: state.autoResetDays,
                postponedUntil: state.postponedUntil,
                lastReminderAt: state.lastReminderAt,
                glucoseMgdl: glucose,
                rateMgdlPerMin: rate
            )
        }
    }

    private func rateForReset(now: Date) -> Float? {
        guard recentReadings.count >= 2 else { return nil }
        let last = recentReadings[recentReadings.count - 1]
        let previous = recentReadings[recentReadings.count - 2]
        let age = now.timeIntervalSince(last.at)
        guard age >= 0, age <= Self.maximumReadingAge else { return nil }
        let minutes = last.at.timeIntervalSince(previous.at) / 60
        guard minutes > 0, minutes <= 5 else { return nil }
        return (last.mgdl - previous.mgdl) / Float(minutes)
    }

    // MARK: - Helpers

    /// The publication gate (R53): non-finite and out-of-range values never
    /// leave the manager.
    static func publishableGlucose(_ value: Float?) -> Float? {
        guard let value,
              value.isFinite,
              value >= minimumGlucoseMgdl,
              value <= maximumGlucoseMgdl
        else { return nil }
        return value
    }

    /// The sample identity LoopKit and HealthKit de-duplicate on.
    ///
    /// A sensor restart resets its index to 1, so the index alone would make the
    /// new session collide with records the previous session already wrote. The
    /// epoch is the tracked session start's whole-second timestamp: it changes
    /// on every restart and is persisted with the session, so a relaunch of the
    /// same session keeps the same identifiers.
    func syncIdentifier(index: Int) -> String {
        withLock { syncIdentifierLocked(index: index) }
    }

    private func syncIdentifierLocked(index: Int) -> String {
        let start = session.sessionStart ?? state.sessionStart
        let epoch = start.map { String(Int($0.timeIntervalSince1970.rounded())) } ?? "unknown"
        return "sibionics-\(sampleIdentifierPrefix)-\(epoch)-\(index)"
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func journalDirectory(_ provided: URL?) -> URL {
        if let provided { return provided }
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SibionicsKit", isDirectory: true)
    }
}
