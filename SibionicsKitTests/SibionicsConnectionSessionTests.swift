import XCTest
import SibionicsCore
@testable import SibionicsKit

/// Recorded event scripts for the transport state machine. Every script advances
/// an injected clock by hand, so no test waits on wall time.
final class SibionicsConnectionSessionTests: XCTestCase {
    private let notifyTag = SibionicsTransportCharacteristic.notifyFF31
    private let writeTag = SibionicsTransportCharacteristic.writeFF32
    private let address: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_700_000_000)
    }

    private func makeSession(
        variant: SibionicsVariant = .eu,
        clock: Clock
    ) -> SibionicsConnectionSession {
        SibionicsConnectionSession(
            identity: SibionicsIdentity(
                serial: "SN000000000000",
                batch: "B000",
                shortCode: "ABCD1234",
                probeCode: nil,
                variant: variant
            ),
            now: { clock.date }
        )
    }

    private func v120Handshake(_ opcode: UInt8) -> Data {
        var plaintext: [UInt8] = [0x04, opcode, 0x00, 0x00, 0x00]
        plaintext[4] = SibionicsKeys.checksum(Array(plaintext[0 ..< 4]))
        return Data(SibionicsKeys.encrypt(plaintext))
    }

    private let v120AuthMarker = Data([0x23, 0xF7, 0x6F, 0xD9, 0xF4])

    private func chineseEcho() -> Data {
        Data(SibionicsFraming.aa55(command: 0x07, payload: []))
    }

    private func reading(index: Int, at date: Date) -> SibionicsReading {
        SibionicsReading(
            index: index,
            rawMmol: 5.5,
            temperatureC: 34.0,
            impedance: 1200,
            eventTime: date,
            isCadence: false
        )
    }

    @discardableResult
    private func openLink(
        _ session: SibionicsConnectionSession,
        address: [UInt8],
        variant: SibionicsVariant = .eu
    ) -> [SibionicsSessionAction] {
        var actions = session.handle(.connected)
        actions += session.handle(.servicesResolved)
        actions += session.handle(.addressResolved(address))
        return actions
    }

    // MARK: - Acceptance

    func testAuthAcceptedLeadsToTimeSyncThenDataRequest() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)

        XCTAssertEqual(session.handle(.connected), [.publishStatus(.connecting)])
        XCTAssertEqual(
            session.handle(.servicesResolved),
            [.resolveAddress, .enableNotify(notifyTag)]
        )

        let auth = SibionicsHandshake.auth(
            address: address,
            sessionKey: SibionicsKeys.key(for: .eu)
        )
        XCTAssertEqual(
            session.handle(.addressResolved(address)),
            [.write(writeTag, Data(auth)), .publishStatus(.authenticating)]
        )

        let unixSeconds = UInt32(clock.date.timeIntervalSince1970)
        let activation = SibionicsHandshake.activation(unixSeconds: unixSeconds)
        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120Handshake(0x01))),
            [.write(writeTag, Data(activation)), .publishStatus(.syncing)]
        )

        let timeSync = SibionicsHandshake.timeSync(unixSeconds: unixSeconds)
        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120Handshake(0x07))),
            [.write(writeTag, Data(timeSync))]
        )

        let dataRequest = SibionicsHandshake.dataRequest(lastIndex: 0)
        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120Handshake(0x03))),
            [.write(writeTag, Data(dataRequest))]
        )

        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120Handshake(0x08))),
            [.publishStatus(.streaming)]
        )
        XCTAssertEqual(session.status, .streaming)
    }

    // MARK: - Wrong variant

    func testAckWithoutDataIsReportedAsWrongVariant() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        openLink(session, address: address)

        _ = session.handle(.notification(notifyTag, v120Handshake(0x01)))
        let acceptedAt = try XCTUnwrap(session.deadline)
        XCTAssertEqual(acceptedAt.kind, .noStream)
        XCTAssertEqual(acceptedAt.date, clock.date.addingTimeInterval(30))

        _ = session.handle(.notification(notifyTag, v120Handshake(0x08)))
        XCTAssertEqual(session.status, .streaming)

        clock.date = clock.date.addingTimeInterval(29)
        XCTAssertEqual(session.tick(), [])
        XCTAssertEqual(session.status, .streaming)

        clock.date = clock.date.addingTimeInterval(1)
        XCTAssertEqual(
            session.tick(),
            [.publishStatus(.wrongVariant), .disconnect]
        )
        XCTAssertEqual(session.status, .wrongVariant)
        XCTAssertNil(session.deadline)
        XCTAssertNil(session.reconnectDelay)

        XCTAssertEqual(session.handle(.disconnected(nil)), [])
        XCTAssertNil(session.reconnectDelay)
        XCTAssertEqual(session.status, .wrongVariant)
    }

    func testSlowConnectionIsNotAWrongVariant() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        _ = session.handle(.connected)
        _ = session.handle(.servicesResolved)

        clock.date = clock.date.addingTimeInterval(14)
        XCTAssertEqual(session.tick(), [])
        XCTAssertEqual(session.status, .connecting)

        clock.date = clock.date.addingTimeInterval(1)
        XCTAssertEqual(
            session.tick(),
            [.publishStatus(.failed("Connection setup timed out")), .disconnect]
        )
        XCTAssertNotEqual(session.status, .wrongVariant)

        let retry = makeSession(clock: clock)
        openLink(retry, address: address)
        XCTAssertEqual(retry.status, .authenticating)
        clock.date = clock.date.addingTimeInterval(4)
        XCTAssertEqual(retry.tick(), [])
        XCTAssertEqual(retry.status, .authenticating)

        clock.date = clock.date.addingTimeInterval(1)
        let actions = retry.tick()
        XCTAssertEqual(actions.count, 1)
        guard case .write = actions[0] else {
            return XCTFail("expected the next key group's auth, got \(actions)")
        }
        XCTAssertEqual(retry.status, .authenticating)
        XCTAssertNotEqual(retry.status, .wrongVariant)
    }

    // MARK: - Address

    func testZeroAddressStopsReconnectAndSurfacesError() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        _ = session.handle(.connected)
        _ = session.handle(.servicesResolved)

        XCTAssertEqual(
            session.handle(.addressResolved([0, 0, 0, 0, 0, 0])),
            [.publishStatus(.addressUnavailable), .disconnect]
        )
        XCTAssertEqual(session.status, .addressUnavailable)
        XCTAssertNil(session.reconnectDelay)
        XCTAssertNil(session.deadline)

        clock.date = clock.date.addingTimeInterval(3_600)
        XCTAssertEqual(session.tick(), [])
        XCTAssertEqual(session.handle(.disconnected(nil)), [])
        XCTAssertNil(session.reconnectDelay)
        XCTAssertEqual(session.status, .addressUnavailable)

        session.reset()
        XCTAssertEqual(session.status, .idle)
        XCTAssertEqual(session.handle(.centralStateChanged(true)), [.publishStatus(.scanning)])
    }

    func testShortAddressIsAlsoTerminal() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        _ = session.handle(.connected)
        _ = session.handle(.servicesResolved)

        XCTAssertEqual(
            session.handle(.addressResolved([0x02, 0x11])),
            [.publishStatus(.addressUnavailable), .disconnect]
        )
        XCTAssertNil(session.reconnectDelay)
    }

    // MARK: - Reconnect backoff

    func testReconnectBackoffGrowsToCap() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)

        var delays: [TimeInterval] = []
        for _ in 0 ..< 7 {
            XCTAssertEqual(session.handle(.disconnected(nil)), [.publishStatus(.connecting)])
            delays.append(try XCTUnwrap(session.reconnectDelay))
        }
        XCTAssertEqual(delays, [2, 4, 8, 16, 32, 60, 60])

        let deadline = try XCTUnwrap(session.deadline)
        XCTAssertEqual(deadline.kind, .reconnect)
        XCTAssertEqual(deadline.date, clock.date.addingTimeInterval(60))

        openLink(session, address: address)
        _ = session.handle(.notification(notifyTag, v120Handshake(0x01)))
        XCTAssertEqual(
            session.handleReadings([reading(index: 50, at: clock.date)], live: true),
            [.publishStatus(.streaming)]
        )

        XCTAssertEqual(session.handle(.disconnected(nil)), [.publishStatus(.connecting)])
        XCTAssertEqual(session.reconnectDelay, 2)
    }

    // MARK: - Reconnect after streaming

    func testDisconnectDuringStreamingReturnsToReconnect() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        openLink(session, address: address)
        _ = session.handle(.notification(notifyTag, v120Handshake(0x01)))
        _ = session.handle(.notification(notifyTag, v120Handshake(0x08)))
        XCTAssertEqual(
            session.handleReadings([reading(index: 100, at: clock.date)], live: true),
            []
        )
        XCTAssertEqual(session.status, .streaming)
        XCTAssertEqual(session.lastIndex, 101)

        XCTAssertEqual(
            session.handle(.disconnected(URLError(.networkConnectionLost))),
            [.publishStatus(.connecting)]
        )
        XCTAssertEqual(session.reconnectDelay, 2)

        clock.date = clock.date.addingTimeInterval(2)
        XCTAssertEqual(session.tick(), [])
        XCTAssertEqual(session.status, .connecting)

        _ = session.handle(.connected)
        _ = session.handle(.servicesResolved)
        _ = session.handle(.addressResolved(address))
        _ = session.handle(.notification(notifyTag, v120Handshake(0x01)))
        _ = session.handle(.notification(notifyTag, v120Handshake(0x07)))

        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120Handshake(0x03))),
            [.write(writeTag, Data(SibionicsHandshake.dataRequest(lastIndex: 101)))]
        )
    }

    // MARK: - Chinese probe

    func testChineseProbeFallsBackToV120() throws {
        let clock = Clock()
        let session = makeSession(variant: .chinese, clock: clock)

        XCTAssertEqual(session.handle(.connected), [.publishStatus(.connecting)])
        XCTAssertEqual(
            session.handle(.servicesResolved),
            [.resolveAddress, .enableNotify(notifyTag)]
        )

        let probe = SibionicsHandshake.chineseDataRequest(lastIndex: 0, address: address)
        XCTAssertEqual(
            session.handle(.addressResolved(address)),
            [.write(writeTag, Data(probe)), .publishStatus(.syncing)]
        )
        XCTAssertEqual(session.deadline?.kind, .chineseProbe)
        XCTAssertEqual(session.deadline?.date, clock.date.addingTimeInterval(5))

        clock.date = clock.date.addingTimeInterval(5)
        let auth = SibionicsHandshake.auth(
            address: address,
            sessionKey: SibionicsKeys.key(for: .chinese)
        )
        XCTAssertEqual(
            session.tick(),
            [.write(writeTag, Data(auth)), .publishStatus(.authenticating)]
        )
        XCTAssertEqual(session.status, .authenticating)
        XCTAssertNotEqual(session.deadline?.kind, .chineseProbe)
    }

    func testChineseProbeAnsweredByEchoWaitsForData() throws {
        let clock = Clock()
        let session = makeSession(variant: .chinese, clock: clock)
        openLink(session, address: address)

        XCTAssertEqual(
            session.handle(.notification(notifyTag, chineseEcho())),
            []
        )
        XCTAssertEqual(session.status, .syncing)
        XCTAssertEqual(session.deadline?.kind, .dataRequest)
        XCTAssertEqual(session.deadline?.date, clock.date.addingTimeInterval(30))
    }

    func testAuthMarkerFallsBackToV120Immediately() throws {
        let clock = Clock()
        let session = makeSession(variant: .chinese, clock: clock)
        openLink(session, address: address)

        let auth = SibionicsHandshake.auth(
            address: address,
            sessionKey: SibionicsKeys.key(for: .chinese)
        )
        XCTAssertEqual(
            session.handle(.notification(notifyTag, v120AuthMarker)),
            [.write(writeTag, Data(auth)), .publishStatus(.authenticating)]
        )
        XCTAssertEqual(session.status, .authenticating)
    }

    // MARK: - Restart

    func testSessionRestartRequestsHistoryFromStart() throws {
        let clock = Clock()
        let session = makeSession(clock: clock)
        openLink(session, address: address)
        _ = session.handle(.notification(notifyTag, v120Handshake(0x01)))
        _ = session.handle(.notification(notifyTag, v120Handshake(0x08)))

        XCTAssertEqual(
            session.handleReadings(
                [reading(index: 100, at: clock.date), reading(index: 101, at: clock.date)],
                live: true
            ),
            []
        )
        XCTAssertEqual(session.lastIndex, 102)

        clock.date = clock.date.addingTimeInterval(600)
        XCTAssertEqual(
            session.handleReadings([reading(index: 1, at: clock.date)], live: true),
            [.requestHistory(from: 0), .publishStatus(.restoringHistory)]
        )
        XCTAssertEqual(session.status, .restoringHistory)
        XCTAssertEqual(session.lastIndex, 0)

        XCTAssertEqual(
            session.handleReadings(
                [reading(index: 0, at: clock.date), reading(index: 1, at: clock.date)],
                live: false
            ),
            []
        )
        XCTAssertEqual(session.status, .restoringHistory)
        XCTAssertEqual(session.lastIndex, 2)

        XCTAssertEqual(
            session.handleReadings([reading(index: 2, at: clock.date)], live: true),
            [.publishStatus(.streaming)]
        )
        XCTAssertEqual(session.status, .streaming)
    }
}
