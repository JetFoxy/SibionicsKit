import Foundation
import LoopKit
import SibionicsCore
import XCTest
@testable import SibionicsKit

/// History backfill, replay, the upgrade path and reset execution.
///
/// Every serial, address and code in this file is a placeholder. The fake
/// transport is the Task 18 shape: it records session actions and never touches
/// CoreBluetooth.
final class SibionicsHistoryReplayTests: XCTestCase {
    private let notifyTag = SibionicsTransportCharacteristic.notifyFF31
    private let writeTag = SibionicsTransportCharacteristic.writeFF32
    private let address: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_700_000_000)
    }

    private final class FakeTransport: SibionicsTransporting {
        var onEvent: (SibionicsTransportEvent) -> Void = { _ in }
        private(set) var sent: [SibionicsSessionAction] = []
        private(set) var connectDelays: [TimeInterval] = []
        private(set) var stopCount = 0

        func send(_ action: SibionicsSessionAction) {
            sent.append(action)
        }

        func connect(after delay: TimeInterval) {
            connectDelays.append(delay)
        }

        func stop() {
            stopCount += 1
        }

        func emit(_ event: SibionicsTransportEvent) {
            onEvent(event)
        }

        var resetWrites: [Data] {
            sent.compactMap { action in
                guard case let .write(tag, data) = action, tag == 0x32 else { return nil }
                return data == Data(SibionicsHandshake.reset()) ? data : nil
            }
        }

        var historyRequests: [Data] {
            sent.compactMap { action in
                guard case let .write(tag, data) = action, tag == 0x32 else { return nil }
                return data
            }
        }
    }

    private final class StatusObserver: CGMManagerStatusObserver {
        let expectation: XCTestExpectation?
        init(expectation: XCTestExpectation? = nil) {
            self.expectation = expectation
        }

        func cgmManager(_: CGMManager, didUpdate _: CGMManagerStatus) {
            expectation?.fulfill()
        }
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
            serial: "SN000000000019",
            batch: "B019",
            shortCode: "ABCD5678",
            probeCode: nil,
            variant: variant
        )
    }

    private func makeManager(
        clock: Clock,
        variant: SibionicsVariant = .eu,
        start: Date? = nil,
        startVerified: Bool = false,
        lastIndex: Int? = nil,
        lastGlucose: Float? = nil,
        lastReadingAt: Date? = nil
    ) -> (SibionicsCGMManager, FakeTransport) {
        let state = SibionicsState(
            identity: identity(variant: variant),
            protocolMode: .v120,
            sensitivity: 1.44,
            sessionStart: start,
            sessionStartVerified: startVerified,
            lastIndex: lastIndex,
            lastGlucoseMgdl: lastGlucose,
            lastReadingAt: lastReadingAt
        )
        return makeManager(state: state, clock: clock)
    }

    private func makeManager(
        state: SibionicsState,
        clock: Clock
    ) -> (SibionicsCGMManager, FakeTransport) {
        let transport = FakeTransport()
        let directory = newJournalDirectory()
        let manager = SibionicsCGMManager(
            state: state,
            transport: transport,
            journalDirectory: directory,
            now: { clock.date }
        )
        return (manager, transport)
    }

    private func newJournalDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sibionics-replay-\(UUID().uuidString)", isDirectory: true)
        journalDirectories.append(directory)
        return directory
    }

    private func v120Handshake(_ opcode: UInt8) -> Data {
        var plaintext: [UInt8] = [0x04, opcode, 0x00, 0x00, 0x00]
        plaintext[4] = SibionicsKeys.checksum(Array(plaintext[0 ..< 4]))
        return Data(SibionicsKeys.encrypt(plaintext))
    }

    private func v120DataFrame(
        baseIndex: UInt16,
        baseEventTime: UInt32,
        entries: [(temp: UInt16, impedance: UInt16, glucose: UInt16, flags: UInt8)]
    ) -> Data {
        let count = entries.count
        var plaintext = [UInt8](repeating: 0, count: 9 + count * 8 + 1)
        let checksumIndex = plaintext.count - 1
        plaintext[0] = UInt8(checksumIndex)
        plaintext[1] = 0x08
        plaintext[2] = UInt8(count)
        plaintext[3] = UInt8(baseIndex & 0xFF)
        plaintext[4] = UInt8((baseIndex >> 8) & 0xFF)
        plaintext[5] = UInt8(baseEventTime & 0xFF)
        plaintext[6] = UInt8((baseEventTime >> 8) & 0xFF)
        plaintext[7] = UInt8((baseEventTime >> 16) & 0xFF)
        plaintext[8] = UInt8((baseEventTime >> 24) & 0xFF)

        for (i, entry) in entries.enumerated() {
            let offset = 9 + i * 8
            plaintext[offset] = UInt8(entry.temp & 0xFF)
            plaintext[offset + 1] = UInt8((entry.temp >> 8) & 0xFF)
            plaintext[offset + 2] = UInt8(entry.impedance & 0xFF)
            plaintext[offset + 3] = UInt8((entry.impedance >> 8) & 0xFF)
            plaintext[offset + 4] = UInt8(entry.glucose & 0xFF)
            plaintext[offset + 5] = UInt8((entry.glucose >> 8) & 0xFF)
            plaintext[offset + 6] = entry.flags
            plaintext[offset + 7] = 0x00
        }

        plaintext[checksumIndex] = SibionicsKeys.checksum(Array(plaintext[0 ..< checksumIndex]))
        return Data(SibionicsKeys.encrypt(plaintext))
    }

    private func entries(
        count: Int,
        rawTenths: UInt16 = 56,
        temperatureTenths: UInt16 = 248
    ) -> [(temp: UInt16, impedance: UInt16, glucose: UInt16, flags: UInt8)] {
        Array(
            repeating: (temp: temperatureTenths, impedance: 1200, glucose: rawTenths, flags: 0x01),
            count: count
        )
    }

    private func driveToStreaming(_ transport: FakeTransport) {
        transport.emit(.connected)
        transport.emit(.servicesResolved)
        transport.emit(.addressResolved(address))
        transport.emit(.notification(notifyTag, v120Handshake(0x01)))
        transport.emit(.notification(notifyTag, v120Handshake(0x08)))
    }

    private func emitPage(
        _ transport: FakeTransport,
        baseIndex: Int,
        count: Int,
        sessionStart: Date,
        rawTenths: UInt16 = 56
    ) {
        let baseTime = UInt32(sessionStart.timeIntervalSince1970)
            + UInt32((baseIndex - 1) * 60)
        transport.emit(.notification(
            notifyTag,
            v120DataFrame(
                baseIndex: UInt16(baseIndex),
                baseEventTime: baseTime,
                entries: entries(count: count, rawTenths: rawTenths)
            )
        ))
    }

    private func emitRawPage(
        _ transport: FakeTransport,
        baseIndex: Int,
        count: Int,
        baseEventTime: UInt32,
        rawTenths: UInt16 = 56
    ) {
        transport.emit(.notification(
            notifyTag,
            v120DataFrame(
                baseIndex: UInt16(baseIndex),
                baseEventTime: baseEventTime,
                entries: entries(count: count, rawTenths: rawTenths)
            )
        ))
    }

    private func emitPages(
        _ transport: FakeTransport,
        from: Int,
        through: Int,
        pageSize: Int = 5,
        sessionStart: Date,
        rawTenths: UInt16 = 56
    ) {
        var index = from
        while index <= through {
            let count = min(pageSize, through - index + 1)
            emitPage(
                transport,
                baseIndex: index,
                count: count,
                sessionStart: sessionStart,
                rawTenths: rawTenths
            )
            index += count
        }
    }

    private func fetch(_ manager: SibionicsCGMManager, file: StaticString = #filePath, line: UInt = #line) -> [NewGlucoseSample] {
        var result: CGMReadingResult?
        manager.fetchNewDataIfNeeded { result = $0 }
        guard let result else {
            XCTFail("fetchNewDataIfNeeded did not call its completion", file: file, line: line)
            return []
        }
        switch result {
        case let .newData(samples):
            return samples
        case .noData:
            return []
        case .unreliableData:
            XCTFail("unexpected unreliableData result", file: file, line: line)
            return []
        case let .error(error):
            XCTFail("unexpected error result: \(error)", file: file, line: line)
            return []
        }
    }

    private func values(_ samples: [NewGlucoseSample]) -> [Double] {
        samples.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }
    }

    // MARK: - Replay determinism

    func testReplayIsDeterministic() {
        let base = Date(timeIntervalSince1970: 1_700_100_000)
        let pages = (0 ..< 6).map { page -> [SibionicsReading] in
            (0 ..< 5).map { offset in
                let index = page * 5 + offset + 1
                return SibionicsReading(
                    index: index,
                    rawMmol: 5.0 + Float(index % 7) * 0.1,
                    temperatureC: 24.8,
                    impedance: 1200,
                    eventTime: base.addingTimeInterval(TimeInterval(index - 1) * 60),
                    isCadence: index % 5 == 0
                )
            }
        }

        func run(_ directory: URL) -> (readings: [SibionicsReading], snapshot: Data, journalCount: Int, contiguous: Bool) {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let journal = SibionicsSampleJournal(
                url: directory.appendingPathComponent("journal.bin")
            )
            let pipeline = SibionicsStockPipeline(
                sensorID: "SN000000000019",
                variant: .eu,
                sensitivity: 1.44
            )
            var replay = SibionicsHistoryReplay(journal: journal, pipeline: pipeline)
            var produced: [SibionicsReading] = []
            for page in pages {
                produced.append(contentsOf: replay.ingest(page))
            }
            return (produced, pipeline.snapshot(), journal.samples.count, replay.isContiguous)
        }

        let first = run(newJournalDirectory())
        let second = run(newJournalDirectory())

        XCTAssertEqual(first.readings, second.readings)
        XCTAssertEqual(first.snapshot, second.snapshot)
        XCTAssertEqual(first.journalCount, 30)
        XCTAssertEqual(second.journalCount, 30)
        XCTAssertTrue(first.contiguous)
        XCTAssertTrue(second.contiguous)

        // Replaying the same journal again must not duplicate records and must
        // produce the same readings from a fresh pipeline.
        let directory = newJournalDirectory()
        let firstOnDisk = run(directory)
        XCTAssertEqual(firstOnDisk.readings, first.readings)

        let journal = SibionicsSampleJournal(url: directory.appendingPathComponent("journal.bin"))
        let pipeline = SibionicsStockPipeline(
            sensorID: "SN000000000019",
            variant: .eu,
            sensitivity: 1.44
        )
        var replayedAgain = SibionicsHistoryReplay(journal: journal, pipeline: pipeline)
        var producedAgain: [SibionicsReading] = []
        for page in pages {
            producedAgain.append(contentsOf: replayedAgain.ingest(page))
        }
        XCTAssertEqual(journal.samples.count, 30)
        XCTAssertEqual(producedAgain, first.readings)
        XCTAssertTrue(replayedAgain.isContiguous)
    }

    // MARK: - Restart, replay and publication

    func testReplayFromIndexOneWarmsPipelineBeforePublishing() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true,
            lastIndex: 500
        )
        driveToStreaming(transport)

        // A live index below the cursor is a restart. The restart page is the
        // first page of the replay; its event time is the tracked start, so the
        // session start stays 3 h old and the warm-up is over.
        emitPage(transport, baseIndex: 1, count: 1, sessionStart: start)
        XCTAssertEqual(manager.session.status, .restoringHistory)
        XCTAssertTrue(manager.isReplayingHistory)
        XCTAssertEqual(fetch(manager).count, 0)

        // A full history from index 1 warms the new pipeline but publishes
        // nothing while the replay is in flight.
        emitPages(transport, from: 1, through: 175, sessionStart: start)
        XCTAssertTrue(manager.isReplayingHistory)
        XCTAssertEqual(fetch(manager).count, 0)

        // The page that reaches the live frontier is a contiguous continuation:
        // the replay ends and its fresh readings are published.
        emitPages(transport, from: 176, through: 180, sessionStart: start)
        XCTAssertFalse(manager.isReplayingHistory)
        XCTAssertEqual(manager.session.status, .streaming)
        XCTAssertEqual(fetch(manager).count, 5)
    }

    func testRestartRecreatesPipelineAndDoesNotPublishUntilContiguous() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true
        )
        driveToStreaming(transport)

        // Feed the old session with a rising raw value so the vendor core
        // carries a non-zero correction into any reused pipeline.
        emitPages(
            transport,
            from: 1,
            through: 10,
            pageSize: 5,
            sessionStart: start,
            rawTenths: 100
        )
        _ = fetch(manager)

        emitPage(transport, baseIndex: 1, count: 1, sessionStart: start)
        XCTAssertEqual(manager.session.status, .restoringHistory)
        XCTAssertTrue(manager.isReplayingHistory)
        XCTAssertEqual(fetch(manager).count, 0)

        emitPages(transport, from: 1, through: 175, sessionStart: start)
        XCTAssertEqual(fetch(manager).count, 0)

        emitPages(transport, from: 176, through: 180, sessionStart: start)
        let published = values(fetch(manager))

        // A pipeline that had re-used the old session's delta/core state would
        // not match one fed only the new session's samples from minute one.
        XCTAssertEqual(published.count, 5)
        XCTAssertEqual(published, referenceValues(clock: clock, sessionStart: start))
        XCTAssertFalse(manager.isReplayingHistory)
    }

    /// The values a cold pipeline fed the same session from index 1 publishes
    /// for the final page. Comparing against it proves the restart rebuilt the
    /// pipeline instead of continuing the previous session's state.
    private func referenceValues(clock: Clock, sessionStart: Date) -> [Double] {
        let (reference, transport) = makeManager(
            clock: clock,
            start: sessionStart,
            startVerified: true
        )
        driveToStreaming(transport)
        emitPages(transport, from: 1, through: 175, sessionStart: sessionStart)
        _ = fetch(reference)
        emitPages(transport, from: 176, through: 180, sessionStart: sessionStart)
        return values(fetch(reference))
    }

    func testPartialJournalBlocksLiveValuesUntilContiguous() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true,
            lastIndex: 500
        )
        driveToStreaming(transport)

        emitPage(transport, baseIndex: 1, count: 1, sessionStart: start)
        XCTAssertTrue(manager.isReplayingHistory)

        // Pages 4 and 5 never arrive: the journal keeps a hole.
        emitPages(transport, from: 1, through: 3, sessionStart: start)
        emitPages(transport, from: 6, through: 180, sessionStart: start)

        // A live page does not open the gate while the hole remains.
        emitPages(transport, from: 181, through: 182, sessionStart: start)
        XCTAssertFalse(manager.isHistoryReplayContiguous)
        XCTAssertTrue(manager.isReplayingHistory)
        XCTAssertEqual(fetch(manager).count, 0)

        // Filling the hole makes the series contiguous, still without
        // publishing anything from the replay itself.
        emitPages(transport, from: 4, through: 5, sessionStart: start)
        XCTAssertTrue(manager.isHistoryReplayContiguous)
        XCTAssertEqual(fetch(manager).count, 0)

        // The next contiguous live page ends the replay and publishes.
        emitPages(transport, from: 183, through: 187, sessionStart: start)
        XCTAssertFalse(manager.isReplayingHistory)
        XCTAssertGreaterThan(fetch(manager).count, 0)
    }

    func testForeignResetDoesNotCorruptPipeline() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true
        )
        driveToStreaming(transport)

        emitPages(
            transport,
            from: 1,
            through: 10,
            sessionStart: start,
            rawTenths: 100
        )
        _ = fetch(manager)
        XCTAssertGreaterThan(manager.journalSampleCount, 0)

        // Another app reset the sensor: the index restarts while the pipeline
        // still carries the previous session's delta and core state.
        emitPage(transport, baseIndex: 1, count: 1, sessionStart: start)
        XCTAssertEqual(manager.session.status, .restoringHistory)

        // The old journal describes the previous session and must be gone.
        XCTAssertEqual(manager.journalSampleCount, 1)
        XCTAssertEqual(fetch(manager).count, 0)

        emitPages(transport, from: 1, through: 175, sessionStart: start)
        XCTAssertEqual(fetch(manager).count, 0)

        emitPages(transport, from: 176, through: 180, sessionStart: start)
        let published = values(fetch(manager))
        XCTAssertEqual(published.count, 5)
        XCTAssertEqual(published, referenceValues(clock: clock, sessionStart: start))
    }

    func testReplayTimeoutSurfacesError() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true,
            lastIndex: 500
        )
        driveToStreaming(transport)

        emitRawPage(transport, baseIndex: 1, count: 1, baseEventTime: 0)
        XCTAssertEqual(manager.session.status, .restoringHistory)
        XCTAssertTrue(manager.isReplayingHistory)

        // No page ever arrives. The session's restore deadline, not a hang,
        // ends the replay.
        clock.date = clock.date.addingTimeInterval(181)
        manager.tick()

        XCTAssertEqual(manager.session.status, .failed("History restore timed out"))
        XCTAssertFalse(manager.isReplayingHistory)
        XCTAssertEqual(manager.lastReplayError, "History restore timed out")
        XCTAssertEqual(manager.cgmStatusHighlight?.state, .warning)
        XCTAssertEqual(fetch(manager).count, 0)
    }

    func testLaunchRebuildsPipelineWhenJournalIsAheadOfState() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let identity = identity()
        let state = SibionicsState(
            identity: identity,
            protocolMode: .v120,
            sensitivity: 1.44,
            sessionStart: start,
            sessionStartVerified: true
        )
        let directory = newJournalDirectory()

        // The first run writes the journal but its lastIndex is never persisted
        // (the state passed to the relaunched manager is the original value).
        let firstTransport = FakeTransport()
        let first = SibionicsCGMManager(
            state: state,
            transport: firstTransport,
            journalDirectory: directory,
            now: { clock.date }
        )
        driveToStreaming(firstTransport)
        emitPages(firstTransport, from: 1, through: 6, sessionStart: start)
        XCTAssertEqual(first.journalSampleCount, 6)

        let transport = FakeTransport()
        let relaunched = SibionicsCGMManager(
            state: state,
            transport: transport,
            journalDirectory: directory,
            now: { clock.date }
        )
        driveToStreaming(transport)

        // The restored pipeline snapshot does not cover the journal, so the
        // launch re-feeds from minute one and publishes nothing.
        XCTAssertTrue(relaunched.isReplayingHistory)
        XCTAssertEqual(fetch(relaunched).count, 0)

        // A live continuation ends the replay and publishes its new minutes.
        emitPages(
            transport,
            from: 7,
            through: 11,
            sessionStart: clock.date.addingTimeInterval(-10 * 60)
        )
        XCTAssertFalse(relaunched.isReplayingHistory)
        XCTAssertGreaterThan(fetch(relaunched).count, 0)
    }

    // MARK: - Upgrade path

    func testUpgradeReplayStartsFromIndexOneAndIsSafeToCallTwice() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true,
            lastIndex: 500
        )
        driveToStreaming(transport)

        manager.startUpgradeReplay()
        XCTAssertTrue(manager.isReplayingHistory)
        XCTAssertEqual(manager.session.status, .restoringHistory)
        XCTAssertEqual(manager.journalSampleCount, 0)
        XCTAssertTrue(transport.historyRequests.contains(
            Data(SibionicsHandshake.dataRequest(lastIndex: 0))
        ))

        // A second call must not restart the transfer or clear fresh records.
        emitPages(transport, from: 1, through: 5, sessionStart: start)
        let countAfterFirstPages = manager.journalSampleCount
        XCTAssertEqual(countAfterFirstPages, 5)

        manager.startUpgradeReplay()
        XCTAssertEqual(manager.journalSampleCount, countAfterFirstPages)

        // Re-delivering the same page must not duplicate journal entries.
        emitPages(transport, from: 1, through: 5, sessionStart: start)
        XCTAssertEqual(manager.journalSampleCount, countAfterFirstPages)
        XCTAssertEqual(fetch(manager).count, 0)

        emitPages(transport, from: 6, through: 175, sessionStart: start)
        XCTAssertEqual(fetch(manager).count, 0)
        XCTAssertTrue(manager.isReplayingHistory)

        emitPages(transport, from: 176, through: 180, sessionStart: start)
        XCTAssertFalse(manager.isReplayingHistory)
        XCTAssertGreaterThan(fetch(manager).count, 0)
    }

    // MARK: - Epoch refinement

    func testRefinedEpochDoesNotReemitPublishedIndices() {
        let clock = Clock()
        let start = clock.date.addingTimeInterval(-3 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            start: start,
            startVerified: true,
            lastIndex: 500
        )
        driveToStreaming(transport)

        // A restart whose page has no event time: the start is the phone clock
        // at detection, and it is not a sensor start.
        emitRawPage(transport, baseIndex: 1, count: 1, baseEventTime: 0)
        XCTAssertEqual(manager.session.status, .restoringHistory)
        XCTAssertTrue(manager.isReplayingHistory)

        // The replay reaches the current minute. Its pages carry real event
        // times, but they place the session hours after the detection instant,
        // so they cannot be the start the restart replaced.
        clock.date = clock.date.addingTimeInterval(3 * 60 * 60)
        let frontier = clock.date.addingTimeInterval(-10 * 60)
        emitPages(transport, from: 1, through: 6, sessionStart: frontier)
        XCTAssertTrue(manager.isReplayingHistory)
        emitPages(transport, from: 7, through: 11, sessionStart: frontier)

        let first = values(fetch(manager))
        XCTAssertGreaterThan(first.count, 0)
        XCTAssertFalse(manager.isReplayingHistory)
        let identifierBefore = manager.syncIdentifier(index: 11)
        XCTAssertFalse(manager.currentState.sessionStartVerified)

        // Sensor evidence that predates the detection instant refines the
        // clock-filled start; the sync epoch changes with it.
        let refined = clock.date.addingTimeInterval(-3 * 60 * 60 - 10 * 60)
        manager.refineSessionStartFromReplay([
            SibionicsReading(
                index: 1,
                rawMmol: 5.6,
                temperatureC: 24.8,
                impedance: 1200,
                eventTime: refined.addingTimeInterval(60),
                isCadence: false
            ),
        ])
        XCTAssertTrue(manager.currentState.sessionStartVerified)
        XCTAssertNotEqual(manager.syncIdentifier(index: 11), identifierBefore)

        // The same minutes are re-delivered under the new epoch. They were
        // already published, so they must not reach the delegate again.
        emitPages(transport, from: 7, through: 11, sessionStart: refined)
        XCTAssertEqual(fetch(manager).count, 0)
    }

    // MARK: - Reset execution

    func testResetPacketIsSentOnceAndPostsConfirmEvent() {
        let clock = Clock()
        let now = clock.date
        let start = now.addingTimeInterval(-22 * 24 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            variant: .sibionics2,
            start: start,
            startVerified: true
        )
        driveToStreaming(transport)

        // Two fresh, comfortable readings give the policy a glucose and a rate.
        emitPages(
            transport,
            from: 1,
            through: 6,
            sessionStart: now.addingTimeInterval(-6 * 60)
        )
        XCTAssertGreaterThan(fetch(manager).count, 0)
        XCTAssertTrue(manager.resetDecision(now: now).resetNow)

        let expectation = expectation(description: "reset confirm status")
        let observer = StatusObserver(expectation: expectation)
        manager.addStatusObserver(observer, queue: .main)

        XCTAssertTrue(manager.executeReset())
        wait(for: [expectation], timeout: 2)

        XCTAssertEqual(transport.resetWrites.count, 1)
        XCTAssertEqual(transport.resetWrites.first, Data(SibionicsHandshake.reset()))
        XCTAssertEqual(manager.currentState.lastResetAt, now)
        XCTAssertEqual(manager.currentState.lastResetResult, "sent")
        XCTAssertTrue(manager.isPostResetGuardActive)

        // The decision is still `resetNow` on the next evaluation; the guard
        // keeps it from being sent twice.
        XCTAssertTrue(manager.resetDecision(now: now).resetNow)
        XCTAssertFalse(manager.executeReset())
        XCTAssertEqual(transport.resetWrites.count, 1)
    }

    func testResetIsSentOncePerDecision() {
        let clock = Clock()
        let now = clock.date
        let start = now.addingTimeInterval(-22 * 24 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            variant: .sibionics2,
            start: start,
            startVerified: true
        )
        driveToStreaming(transport)
        emitPages(
            transport,
            from: 1,
            through: 6,
            sessionStart: now.addingTimeInterval(-6 * 60)
        )
        _ = fetch(manager)

        XCTAssertTrue(manager.executeReset())
        XCTAssertFalse(manager.executeReset())
        XCTAssertFalse(manager.executeReset())
        XCTAssertEqual(transport.resetWrites.count, 1)
    }

    func testResetSkippedWhenComfortGateBlocks() {
        let clock = Clock()
        let now = clock.date
        let start = now.addingTimeInterval(-22 * 24 * 60 * 60)
        let (manager, transport) = makeManager(
            clock: clock,
            variant: .sibionics2,
            start: start,
            startVerified: true,
            lastGlucose: 300,
            lastReadingAt: now
        )
        driveToStreaming(transport)

        XCTAssertFalse(manager.resetDecision(now: now).resetNow)
        XCTAssertFalse(manager.executeReset())
        XCTAssertEqual(transport.resetWrites.count, 0)
        XCTAssertNil(manager.currentState.lastResetAt)
        XCTAssertNil(manager.currentState.lastResetResult)
        XCTAssertFalse(manager.isPostResetGuardActive)
    }
}
