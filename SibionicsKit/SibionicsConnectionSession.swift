import Foundation
import SibionicsCore

/// The connection half of the transport: a pure function of
/// `(event, clock) -> actions`.
///
/// The caller owns CoreBluetooth, scanning, connecting and any scheduling. This
/// type only decides what to do next and when a timeout has expired. It starts
/// no timers: every window is a `SibionicsSessionDeadline` the caller reads,
/// waits for on its own clock, and hands back through `tick()`.
///
/// It never decodes a glucose page. Notifications are classified only as far as
/// the handshake (`authRequired`, `handshake`, `echo`, `data`); decoded readings
/// are handed back by the caller through `handleReadings`.
///
/// Sequencing ported from `SibionicsBleManager.kt`: probe, authenticate,
/// activate, time sync, data request, stream, restart-driven history. The
/// Android GATT plumbing, notification dispatcher and UI signals are not.
public final class SibionicsConnectionSession {
    private enum ProtocolMode: Equatable {
        case unknown, chinese, v120
    }

    public let identity: SibionicsIdentity
    private let now: () -> Date

    /// Last published state. `.wrongVariant` and `.addressUnavailable` are
    /// terminal until `reset()`.
    public private(set) var status: SibionicsSessionStatus = .idle

    /// The next index to request from the sensor (the cursor after the last
    /// accepted reading).
    public private(set) var lastIndex: Int = 0

    /// The single window currently in flight, if any. At most one is armed: the
    /// protocol is sequential, so only the current step can time out.
    public private(set) var deadline: SibionicsSessionDeadline?

    /// Delay the caller should wait before the next connect attempt. Non-nil
    /// only after a disconnect, and nil for terminal states.
    public private(set) var reconnectDelay: TimeInterval?

    /// The address last reported by GATT, kept for the next packet and cleared
    /// when it is unusable.
    public private(set) var resolvedAddress: [UInt8]?

    public var nextDeadline: Date? { deadline?.date }

    private var terminal = false
    private var servicesReady = false
    private var protocolStarted = false
    private var confirmedMode: ProtocolMode = .unknown
    private var keyGroups: [SibionicsVariant]
    private var keyGroupIndex = 0
    private var backoff = SibionicsReconnectBackoff()
    private var sessionStart: Date?
    private var lastSeen: Date?
    private var restoringHistory = false

    public init(identity: SibionicsIdentity, now: @escaping () -> Date) {
        self.identity = identity
        self.now = now
        self.keyGroups = Self.keyGroups(for: identity.variant)
    }

    /// Re-seed the cursor after the caller restores persisted state.
    public func setLastIndex(_ index: Int) {
        lastIndex = max(index, 0)
    }

    /// Leave a terminal or failed state after the caller handled it. Keeps the
    /// cursor and session identity; clears per-connection and backoff state.
    public func reset() {
        terminal = false
        status = .idle
        deadline = nil
        reconnectDelay = nil
        servicesReady = false
        protocolStarted = false
        confirmedMode = .unknown
        keyGroupIndex = 0
        backoff.reset()
        resolvedAddress = nil
        restoringHistory = false
    }

    // MARK: - Events

    public func handle(_ event: SibionicsTransportEvent) -> [SibionicsSessionAction] {
        switch event {
        case let .centralStateChanged(on):
            return handleCentralState(on)
        case .connected:
            return handleConnected()
        case .disconnected:
            return handleDisconnected()
        case .servicesResolved:
            return handleServicesResolved()
        case let .addressResolved(bytes):
            return handleAddressResolved(bytes)
        case let .notification(tag, data):
            return handleNotification(tag: tag, data: data)
        case .writeCompleted:
            return []
        }
    }

    /// Feed decoded readings back. `live` marks the current reading, as opposed
    /// to a historical page. This is where restart detection and the cursor
    /// live; the session never calls the decoder itself.
    public func handleReadings(
        _ readings: [SibionicsReading],
        live: Bool
    ) -> [SibionicsSessionAction] {
        guard !terminal, !readings.isEmpty else { return [] }
        guard status == .syncing || status == .streaming || status == .restoringHistory else {
            return []
        }

        clearNoStreamDeadline()
        backoff.reset()

        let samples = readings.map {
            SibionicsSessionPolicy.Sample(
                index: $0.index,
                eventTime: $0.eventTime,
                live: live
            )
        }

        if let newStart = SibionicsSessionPolicy.restartedSessionStart(
            samples: samples,
            knownStart: sessionStart,
            lastSeen: lastSeen,
            previousNextIndex: lastIndex,
            isRehydrating: false,
            now: now()
        ) {
            sessionStart = newStart
            lastIndex = 0
            restoringHistory = true
            updateLastSeen(readings)
            var actions: [SibionicsSessionAction] = [.requestHistory(from: 0)]
            if let published = transition(.restoringHistory) {
                actions.append(published)
            }
            return actions
        }

        if sessionStart == nil, let first = readings.min(by: { $0.index < $1.index }) {
            sessionStart = SibionicsSessionPolicy.impliedStart(
                index: first.index,
                eventTime: first.eventTime
            )
        }
        updateLastSeen(readings)
        if let maximum = readings.map(\.index).max(), maximum >= 0 {
            lastIndex = max(lastIndex, maximum + 1)
        }

        if restoringHistory {
            guard live else { return [] }
            restoringHistory = false
            return transition(.streaming).map { [$0] } ?? []
        }
        return transition(.streaming).map { [$0] } ?? []
    }

    /// Evaluate the armed window against the injected clock. Call when
    /// `deadline.date` has passed (or periodically); returns no actions while a
    /// window is still in the future.
    public func tick() -> [SibionicsSessionAction] {
        guard let expired = deadline, now() >= expired.date else { return [] }
        deadline = nil

        switch expired.kind {
        case .setup:
            return failConnection("Connection setup timed out")
        case .chineseProbe:
            guard let address = resolvedAddress else { return addressUnavailable() }
            confirmedMode = .v120
            keyGroupIndex = 0
            return beginAuthentication(address: address)
        case .authentication:
            return rotateKeyGroup()
        case .noStream:
            return declareWrongVariant()
        case .dataRequest:
            return requestChinesePage()
        case .reconnect:
            return []
        }
    }

    // MARK: - Link lifecycle

    private func handleCentralState(_ on: Bool) -> [SibionicsSessionAction] {
        guard on else {
            deadline = nil
            reconnectDelay = nil
            guard !terminal else { return [] }
            return transition(.idle).map { [$0] } ?? []
        }
        guard !terminal, status == .idle else { return [] }
        return transition(.scanning).map { [$0] } ?? []
    }

    private func handleConnected() -> [SibionicsSessionAction] {
        guard !terminal else { return [] }
        deadline = nil
        reconnectDelay = nil
        servicesReady = false
        protocolStarted = false
        keyGroupIndex = 0
        status = .connecting
        return [.publishStatus(.connecting)]
    }

    private func handleServicesResolved() -> [SibionicsSessionAction] {
        guard !terminal, !servicesReady else { return [] }
        servicesReady = true

        var actions: [SibionicsSessionAction] = [
            .resolveAddress,
            .enableNotify(SibionicsTransportCharacteristic.notifyFF31),
        ]
        arm(.setup, after: SibionicsSessionTiming.gattSetupWindow)

        if let address = resolvedAddress {
            actions.append(contentsOf: startProtocol(address: address))
        }
        return actions
    }

    private func handleAddressResolved(_ bytes: [UInt8]) -> [SibionicsSessionAction] {
        guard !terminal else { return [] }
        guard isUsableAddress(bytes) else { return addressUnavailable() }
        resolvedAddress = bytes

        guard servicesReady, !protocolStarted else { return [] }
        return startProtocol(address: bytes)
    }

    private func handleDisconnected() -> [SibionicsSessionAction] {
        deadline = nil
        guard !terminal else {
            reconnectDelay = nil
            return []
        }

        servicesReady = false
        protocolStarted = false
        keyGroupIndex = 0
        restoringHistory = false

        // A failed link is not a success: the backoff only resets once data
        // arrives. Backlog transfers reconnect quickly by nature; the caller
        // may shorten this delay for its own transfer bookkeeping.
        let delay = backoff.nextDelay()
        reconnectDelay = delay
        deadline = SibionicsSessionDeadline(
            kind: .reconnect,
            date: now().addingTimeInterval(delay)
        )
        status = .connecting
        return [.publishStatus(.connecting)]
    }

    // MARK: - Protocol

    private func startProtocol(address: [UInt8]) -> [SibionicsSessionAction] {
        protocolStarted = true
        deadline = nil

        switch confirmedMode {
        case .chinese:
            var actions = publishRequestChinesePage(
                address: address,
                wait: SibionicsSessionTiming.chineseDataWindow
            )
            if let published = transition(.syncing) {
                actions.append(published)
            }
            return actions
        case .v120:
            keyGroupIndex = 0
            return beginAuthentication(address: address)
        case .unknown:
            guard identity.variant.prefersChineseProbe else {
                keyGroupIndex = 0
                return beginAuthentication(address: address)
            }
            var actions: [SibionicsSessionAction] = [
                .write(
                    SibionicsTransportCharacteristic.writeFF32,
                    Data(SibionicsHandshake.chineseDataRequest(lastIndex: lastIndex, address: address))
                ),
            ]
            if let published = transition(.syncing) {
                actions.append(published)
            }
            arm(.chineseProbe, after: SibionicsSessionTiming.chineseProbeWindow)
            return actions
        }
    }

    private func beginAuthentication(address: [UInt8]) -> [SibionicsSessionAction] {
        deadline = nil
        let variant = keyGroups[min(keyGroupIndex, keyGroups.count - 1)]
        let packet = SibionicsHandshake.auth(
            address: address,
            sessionKey: SibionicsKeys.key(for: variant)
        )

        var actions: [SibionicsSessionAction] = [
            .write(SibionicsTransportCharacteristic.writeFF32, Data(packet)),
        ]
        if let published = transition(.authenticating) {
            actions.append(published)
        }
        arm(.authentication, after: SibionicsSessionTiming.authenticationWindow)
        return actions
    }

    private func rotateKeyGroup() -> [SibionicsSessionAction] {
        keyGroupIndex += 1
        guard keyGroupIndex < keyGroups.count else {
            keyGroupIndex = 0
            return failConnection("Authentication failed")
        }
        guard let address = resolvedAddress else { return addressUnavailable() }
        return beginAuthentication(address: address)
    }

    private func handleNotification(tag: UInt8, data: Data) -> [SibionicsSessionAction] {
        guard !terminal, tag == SibionicsTransportCharacteristic.notifyFF31 else { return [] }

        switch SibionicsIncomingFrames.classify([UInt8](data)) {
        case .authRequired:
            guard status == .syncing || status == .authenticating else { return [] }
            guard let address = resolvedAddress else { return addressUnavailable() }
            confirmedMode = .v120
            keyGroupIndex = 0
            return beginAuthentication(address: address)

        case .echo:
            guard status == .syncing, confirmedMode == .unknown || confirmedMode == .chinese else {
                return []
            }
            confirmedMode = .chinese
            deadline = nil
            arm(.dataRequest, after: SibionicsSessionTiming.chineseDataWindow)
            return []

        case let .handshake(opcode):
            return handleHandshake(opcode)

        case .data:
            return handleDataFrame()

        case .unrecognized:
            return []
        }
    }

    private func handleHandshake(_ opcode: UInt8) -> [SibionicsSessionAction] {
        switch opcode {
        case 0x01:
            guard status == .authenticating else { return [] }
            confirmedMode = .v120
            deadline = nil
            arm(.noStream, after: SibionicsSessionTiming.noStreamWindow)

            let packet = SibionicsHandshake.activation(unixSeconds: unixSeconds())
            var actions: [SibionicsSessionAction] = [
                .write(SibionicsTransportCharacteristic.writeFF32, Data(packet)),
            ]
            if let published = transition(.syncing) {
                actions.append(published)
            }
            return actions

        case 0x07:
            guard status == .syncing else { return [] }
            let packet = SibionicsHandshake.timeSync(unixSeconds: unixSeconds())
            return [.write(SibionicsTransportCharacteristic.writeFF32, Data(packet))]

        case 0x03:
            guard status == .syncing || status == .authenticating else { return [] }
            let packet = SibionicsHandshake.dataRequest(lastIndex: lastIndex)
            return [.write(SibionicsTransportCharacteristic.writeFF32, Data(packet))]

        case 0x08:
            guard status == .syncing || status == .authenticating else { return [] }
            return transition(.streaming).map { [$0] } ?? []

        default:
            return []
        }
    }

    private func handleDataFrame() -> [SibionicsSessionAction] {
        guard status == .syncing || status == .authenticating
            || status == .streaming || status == .restoringHistory
        else { return [] }

        clearNoStreamDeadline()
        backoff.reset()

        if confirmedMode == .chinese {
            arm(.dataRequest, after: SibionicsSessionTiming.chinesePollInterval)
        }
        guard !restoringHistory else { return [] }
        return transition(.streaming).map { [$0] } ?? []
    }

    private func requestChinesePage() -> [SibionicsSessionAction] {
        guard let address = resolvedAddress, confirmedMode == .chinese else { return [] }
        let wait = status == .streaming
            ? SibionicsSessionTiming.chinesePollInterval
            : SibionicsSessionTiming.chineseDataWindow
        return publishRequestChinesePage(address: address, wait: wait)
    }

    private func publishRequestChinesePage(
        address: [UInt8],
        wait: TimeInterval
    ) -> [SibionicsSessionAction] {
        let packet = SibionicsHandshake.chineseDataRequest(lastIndex: lastIndex, address: address)
        arm(.dataRequest, after: wait)
        return [.write(SibionicsTransportCharacteristic.writeFF32, Data(packet))]
    }

    // MARK: - Terminal and failure states

    private func addressUnavailable() -> [SibionicsSessionAction] {
        deadline = nil
        reconnectDelay = nil
        terminal = true
        protocolStarted = false
        resolvedAddress = nil
        status = .addressUnavailable
        return [.publishStatus(.addressUnavailable), .disconnect]
    }

    private func declareWrongVariant() -> [SibionicsSessionAction] {
        deadline = nil
        reconnectDelay = nil
        terminal = true
        status = .wrongVariant
        return [.publishStatus(.wrongVariant), .disconnect]
    }

    private func failConnection(_ message: String) -> [SibionicsSessionAction] {
        let delay = backoff.nextDelay()
        reconnectDelay = delay
        deadline = SibionicsSessionDeadline(
            kind: .reconnect,
            date: now().addingTimeInterval(delay)
        )
        status = .failed(message)
        return [.publishStatus(.failed(message)), .disconnect]
    }

    // MARK: - Helpers

    private func isUsableAddress(_ bytes: [UInt8]) -> Bool {
        bytes.count == 6 && bytes.contains { $0 != 0 }
    }

    private func unixSeconds() -> UInt32 {
        UInt32(clamping: Int(now().timeIntervalSince1970))
    }

    private func arm(_ kind: SibionicsSessionDeadline.Kind, after interval: TimeInterval) {
        deadline = SibionicsSessionDeadline(
            kind: kind,
            date: now().addingTimeInterval(interval)
        )
    }

    private func clearNoStreamDeadline() {
        if deadline?.kind == .noStream {
            deadline = nil
        }
    }

    private func updateLastSeen(_ readings: [SibionicsReading]) {
        guard let latest = readings.map(\.eventTime).max() else { return }
        lastSeen = max(lastSeen ?? .distantPast, latest)
    }

    @discardableResult
    private func transition(
        _ newStatus: SibionicsSessionStatus
    ) -> SibionicsSessionAction? {
        guard status != newStatus else { return nil }
        status = newStatus
        return .publishStatus(newStatus)
    }

    /// The locked variant leads; the remaining groups are tried only when its
    /// auth gets no answer. The list is frozen for the life of the session so
    /// rotating indices stay valid.
    private static func keyGroups(for locked: SibionicsVariant) -> [SibionicsVariant] {
        var seen = Set<String>()
        return ([locked] + SibionicsVariantLock.defaultKeyOrder).filter { variant in
            let identity = variant.appID + "|" + variant.registrationKeyHex
            return seen.insert(identity).inserted
        }
    }
}
