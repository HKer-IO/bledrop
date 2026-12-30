import BledropProtocol
import XCTest
@testable import BledropShare

private let link = "https://transit.example.org/planner/routes/2026/winter-timetable"

/// `session.run()` in a task of its own, as the Android tests `launch` it.
@MainActor
private final class Running {
    private let done = Box(false)
    private let task: Task<Void, Never>
    private let clock: FakeClock

    init(_ session: ShareSession, _ clock: FakeClock) {
        let done = done
        self.clock = clock
        task = Task { @MainActor in
            await session.run()
            done.value = true
            clock.activity += 1
        }
    }

    var isCompleted: Bool { done.value }

    func cancelAndJoin() async {
        task.cancel()
        await task.value
        await clock.settle()
    }
}

@MainActor
final class ShareSessionTests: XCTestCase {
    private let clock = FakeClock()
    private let studio = Pc(name: "Studio-PC", key: FakePcs.studio)
    private let desk = Pc(name: "Desk-PC", key: FakePcs.studio)
    private let studio2 = Pc(name: "Studio-PC-2", key: FakePcs.studio2)
    private let macbook = Pc(name: "Mika's MacBook Air", key: FakePcs.macbook)
    private let read = ms(601)

    private func advance(_ seconds: TimeInterval) async {
        await clock.advance(by: seconds)
    }

    private func runCurrent() async {
        await clock.runCurrent()
    }

    private func advanceUntilIdle() async {
        await clock.advanceUntilIdle()
    }

    /// Studio-PC alone: heard at 200 ms, read by 600 ms.
    private func studioAlone(_ send: FakeRadio.Send = .works(), keyOnReconnect: PcKey? = nil) -> FakeRadio {
        FakeRadio(clock) { self.studio($0, send, keyOnReconnect: keyOnReconnect) }
    }

    /// The PC this phone sends to most: paired, so a secret goes to it with no code.
    private func studio(_ script: FakeRadio.Script, _ send: FakeRadio.Send = .works(), keyOnReconnect: PcKey? = nil) {
        script.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400), send: send, keyOnReconnect: keyOnReconnect, paired: true)
    }

    private func make(_ radio: FakeRadio, _ last: LastPc, _ shared: Shared, _ timings: ShareTimings = ShareTimings()) -> ShareSession {
        let session = ShareSession(radio: radio, lastPc: last, shared: shared, from: "Pixel 9", timings: timings, clock: clock)
        let clock = clock
        session.onChange = { _, _ in clock.activity += 1 }
        return session
    }

    private func session(
        _ radio: FakeRadio,
        _ last: LastPc? = nil,
        shared: String? = link,
        timings: ShareTimings = ShareTimings()
    ) -> ShareSession {
        make(radio, last ?? FakeLastPc(studio), .text(shared), timings)
    }

    private func launch(_ session: ShareSession) -> Running {
        Running(session, clock)
    }

    private func countdown(_ pc: Pc, _ window: TimeInterval = 1, restarts: Int = 0) -> ShareUiState {
        .countdown(pc: pc, window: window, restarts: restarts)
    }

    private func isPick(_ state: ShareUiState) -> Bool {
        if case .pick = state { return true }
        return false
    }

    func testThePcUsedLastGetsTheLinkWithNoTap() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)

        await advance(read)
        XCTAssertEqual(countdown(studio), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)
        await advance(1)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)

        await advanceUntilIdle()
        XCTAssertTrue(run.isCompleted)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testSendNowSendsBeforeTheWindowIsUp() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)
        await advance(read)

        session.send()
        await runCurrent()

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await run.cancelAndJoin()
    }

    func testATapOnSendNowAfterTheWindowExpiredDoesNotSendTwice() async {
        let radio = studioAlone()
        let session = session(radio)
        _ = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.sent(studio), session.state)

        session.send()
        session.send()
        await advanceUntilIdle()

        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
    }

    func testChangePcShowsThePickerAndSendsNothingUntilSend() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)
        await advance(read)

        session.changePc()
        await runCurrent()

        let picker = ShareUiState.pick(rows: [PcRow(pc: studio, mark: .lastUsed, bars: 2)], chosen: FakePcs.studio, stillLooking: false)
        XCTAssertEqual(picker, session.state)
        await advance(30)
        XCTAssertEqual(picker, session.state)
        XCTAssertTrue(radio.delivered.isEmpty)

        session.send()
        await advance(read)
        XCTAssertEqual(.sent(studio), session.state)
        await run.cancelAndJoin()
    }

    func testASecondPcHeardDuringTheCountdownShowsThePickerBeforeItIsEvenRead() async {
        let radio = FakeRadio(clock) {
            self.studio($0)
            $0.pc("Studio-PC-2", FakePcs.studio2, rssi: -50, heardAfter: ms(900), readTakes: 2)
        }
        let session = session(radio)
        let run = launch(session)
        await advance(read)
        XCTAssertEqual(countdown(studio), session.state)

        await advance(ms(300))
        XCTAssertEqual(
            .pick(rows: [PcRow(pc: studio, mark: .lastUsed, bars: 2)], chosen: FakePcs.studio, stillLooking: true),
            session.state
        )

        await advance(2)
        let rows = [PcRow(pc: studio, mark: .lastUsed, bars: 2), PcRow(pc: studio2, mark: nil, bars: 3)]
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio, stillLooking: false), session.state)
        await advance(30)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testASightingThatCannotBeReadDelaysTheZeroTapSendButDoesNotCostIt() async {
        let radio = FakeRadio(clock) {
            $0.pc("ghost", FakePcs.macbook, heardAfter: ms(100), readTakes: .infinity)
            self.studio($0)
        }
        let session = session(radio)
        _ = launch(session)

        await advance(10)
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(countdown(studio), session.state)
        await advance(1 + read)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testAPcWhoseOpenTakes5SecondsStillGetsTheLinkWithNoTapWhenItWasUsedLast() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: 5) }
        let session = session(radio)
        _ = launch(session)

        await advance(ms(5100))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(countdown(studio), session.state)
        await advance(1)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testAnUnknownPcWhoseOpenTakes5SecondsIsOfferedInThePicker() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: 5) }
        let session = session(radio, FakeLastPc())
        let run = launch(session)

        await advance(ms(5201))

        XCTAssertEqual(
            .pick(rows: [PcRow(pc: studio, mark: nil, bars: 2)], chosen: FakePcs.studio, stillLooking: false),
            session.state
        )
        await run.cancelAndJoin()
    }

    func testAnOpenThatStartsLateAndIsSlowIsWaitedForPastTheLookDeadline() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: 7, readTakes: 9) }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(15900))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(countdown(studio), session.state)
        await run.cancelAndJoin()
    }

    func testASightingWhoseOpenNeverCompletesEndsInNoPcNearbyOnceItsOneAttemptIsSpent() async {
        let radio = FakeRadio(clock) { $0.pc("ghost", FakePcs.macbook, heardAfter: ms(200), readTakes: .infinity) }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(10100))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(.noPcNearby, session.state)
        await advance(60)
        XCTAssertEqual(.noPcNearby, session.state)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testAPcThatRefusesItsFirstConnectsIsReadAgainAndStillGetsTheLinkWithNoTap() async {
        let radio = FakeRadio(clock) {
            $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400), readFails: 2)
        }
        let session = session(radio)
        _ = launch(session)

        await advance(ms(2300))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(countdown(studio), session.state)
        await advance(1)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testAPeerThatAlwaysRefusesDoesNotDelayTheZeroTapSendToTheLastPcBesideIt() async {
        let radio = FakeRadio(clock) {
            $0.pc("ghost", FakePcs.macbook, heardAfter: ms(100), readable: false)
            self.studio($0)
        }
        let session = session(radio)
        _ = launch(session)

        await advance(read)
        XCTAssertEqual(countdown(studio), session.state)
        await advance(1)
        XCTAssertEqual(.sending(studio), session.state)
        await advance(read)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testAPeerThatAlwaysRefusesAloneEndsInNoPcNearbyAtTheLookDeadline() async {
        let radio = FakeRadio(clock) { $0.pc("ghost", FakePcs.macbook, heardAfter: ms(100), readable: false) }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(7900))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(200))
        XCTAssertEqual(.noPcNearby, session.state)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testAPcWhoseFirstReadTimesOutIsReadAgainAndStillGetsTheLinkWithNoTap() async {
        let radio = FakeRadio(clock) {
            $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400), firstReadTakes: .infinity)
        }
        let session = session(radio, timings: ShareTimings(probe: 4))
        _ = launch(session)

        await advance(ms(5500))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(countdown(studio), session.state)
        await advance(1)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testAPcWhoseFirstReadTimesOutWhileThePickerIsUpJoinsItAsARow() async {
        let radio = FakeRadio(clock) {
            self.studio($0)
            $0.pc("Studio-PC-2", FakePcs.studio2, rssi: -50, heardAfter: ms(300), readTakes: ms(400), firstReadTakes: .infinity)
        }
        let session = session(radio, FakeLastPc(), timings: ShareTimings(probe: 4))
        let run = launch(session)

        await advance(ms(4400))
        let alone = [PcRow(pc: studio, mark: nil, bars: 2)]
        XCTAssertEqual(.pick(rows: alone, chosen: FakePcs.studio, stillLooking: false), session.state)

        await advance(ms(1400))
        let both = [PcRow(pc: studio2, mark: nil, bars: 3), PcRow(pc: studio, mark: nil, bars: 2)]
        XCTAssertEqual(.pick(rows: both, chosen: nil, stillLooking: false), session.state)
        await run.cancelAndJoin()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testLookingGivesUpAsSoonAsTheLastReadInFlightHasFailed() async {
        let radio = FakeRadio(clock) { $0.pc("ghost", FakePcs.macbook, heardAfter: 5, readTakes: .infinity) }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(14900))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(101))
        XCTAssertEqual(.noPcNearby, session.state)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testSightingsThatKeepArrivingCannotHoldLookingPastOneProbeAfterItsDeadline() async {
        let radio = FakeRadio(clock) {
            $0.pc("ghost", FakePcs.macbook, heardAfter: ms(100), readTakes: .infinity)
            $0.pc("ghost 2", FakePcs.studio2, heardAfter: ms(7900), readTakes: .infinity)
            $0.pc("ghost 3", FakePcs.studioReinstalled, heardAfter: ms(17800), readTakes: .infinity)
        }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(17950))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(51))
        XCTAssertEqual(.noPcNearby, session.state)
        await run.cancelAndJoin()
    }

    func testAScanThatDiesWhileThePickerIsUpKeepsItsRowsAndTheyCanStillBeSentTo() async {
        let radio = FakeRadio(clock) {
            self.studio($0)
            $0.pc("Studio-PC-2", FakePcs.studio2, rssi: -50, heardAfter: ms(300))
            $0.scanFails(after: 3)
        }
        let session = session(radio)
        let run = launch(session)
        await advance(2)
        let rows = [PcRow(pc: studio, mark: .lastUsed, bars: 2), PcRow(pc: studio2, mark: nil, bars: 3)]
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio, stillLooking: false), session.state)

        await advance(30)
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio, stillLooking: false), session.state)

        session.choose(FakePcs.studio2)
        await runCurrent()
        session.send()
        await advance(read)
        XCTAssertEqual(.sent(studio2), session.state)
        XCTAssertEqual([FakePcs.studio2: [link]], radio.delivered)
        await run.cancelAndJoin()
    }

    func testAScanThatDiesBeforeAnyPcIsIdentifiedIsAFailureThatTryAgainCanLeave() async {
        let radio = FakeRadio(clock) {
            $0.pc("Studio-PC", FakePcs.studio, heardAfter: ms(200), readTakes: 3)
            $0.scanFails(after: 1)
        }
        let session = session(radio)
        let run = launch(session)

        await advance(ms(1001))
        XCTAssertEqual(.failed(.couldNotSend(nil)), session.state)
        XCTAssertEqual(0, radio.openLinks)

        session.retry()
        await runCurrent()
        XCTAssertEqual(.looking, session.state)
        await run.cancelAndJoin()
    }

    func testBluetoothTurnedOffWhileThePickerIsUpBlocksSinceNoRowCanBeSentTo() async {
        let radio = studioAlone()
        let session = session(radio, FakeLastPc())
        let run = launch(session)
        await advance(read)
        XCTAssertTrue(isPick(session.state))

        radio.problemNow = .bluetoothOff
        await runCurrent()

        XCTAssertEqual(.blocked(.bluetoothOff), session.state)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testAFirstEverPcIsSuggestedInThePickerAndGetsNothingUntilSend() async {
        let radio = studioAlone()
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)

        await advance(30)
        XCTAssertEqual(
            .pick(rows: [PcRow(pc: studio, mark: nil, bars: 2)], chosen: FakePcs.studio, stillLooking: false),
            session.state
        )
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertNil(last.stored)

        session.send()
        await advance(read)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        XCTAssertEqual(LastTarget(key: FakePcs.studio, name: "Studio-PC"), last.stored)
        await run.cancelAndJoin()
    }

    func testALonePcWhoseKeyIsNotTheLastTargetIsNotPreChosenAndSendDoesNothingUntilItsRowIsTapped() async {
        let radio = studioAlone()
        let session = session(radio, FakeLastPc(studio2))
        let run = launch(session)

        await advance(30)
        let row = [PcRow(pc: studio, mark: nil, bars: 2)]
        XCTAssertEqual(.pick(rows: row, chosen: nil, stillLooking: false), session.state)

        session.send()
        await advance(30)
        XCTAssertEqual(.pick(rows: row, chosen: nil, stillLooking: false), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)

        session.choose(FakePcs.studio)
        await runCurrent()
        XCTAssertEqual(.pick(rows: row, chosen: FakePcs.studio, stillLooking: false), session.state)
        session.send()
        await advance(read)
        XCTAssertEqual(.sent(studio), session.state)
        await run.cancelAndJoin()
    }

    func testAPcWithTheLastPcsNameAndAnotherKeyIsBadgedNotPreChosenAndGetsNothingWithoutATap() async {
        let poser = Pc(name: "Studio-PC", key: FakePcs.studioReinstalled)
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studioReinstalled, rssi: -40, heardAfter: ms(200)) }
        let last = FakeLastPc(studio)
        let session = session(radio, last)
        let run = launch(session)

        await advance(30)

        XCTAssertEqual(
            .pick(rows: [PcRow(pc: poser, mark: .differentKey, bars: 3)], chosen: nil, stillLooking: false),
            session.state
        )
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertEqual(LastTarget(key: FakePcs.studio, name: "Studio-PC"), last.stored)
        await run.cancelAndJoin()
    }

    func testTappingSendTwiceInThePickerSendsOnce() async {
        let radio = studioAlone(.works(takes: ms(500)))
        let session = session(radio, FakeLastPc())
        let run = launch(session)
        await advance(read)

        session.send()
        session.send()
        await runCurrent()
        session.send()
        await advance(30)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await run.cancelAndJoin()
    }

    func testThreePcsListTheLastTargetFirstAndTheTextGoesToTheRowThatWasChosen() async {
        let radio = FakeRadio(clock) {
            $0.pc("Mika's MacBook Air", FakePcs.macbook, rssi: -80, heardAfter: ms(100))
            $0.pc("Studio-PC-2", FakePcs.studio2, rssi: -50, heardAfter: ms(200))
            $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(300))
        }
        let last = FakeLastPc(studio)
        let session = session(radio, last)
        let run = launch(session)
        await advance(1)

        let rows = [
            PcRow(pc: studio, mark: .lastUsed, bars: 2),
            PcRow(pc: studio2, mark: nil, bars: 3),
            PcRow(pc: macbook, mark: nil, bars: 1),
        ]
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio, stillLooking: false), session.state)

        session.choose(FakePcs.studioReinstalled)
        await runCurrent()
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio, stillLooking: false), session.state)

        session.choose(FakePcs.studio2)
        await runCurrent()
        XCTAssertEqual(.pick(rows: rows, chosen: FakePcs.studio2, stillLooking: false), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)

        session.send()
        await runCurrent()
        XCTAssertEqual(.sent(studio2), session.state)
        XCTAssertEqual([FakePcs.studio2: [link]], radio.delivered)
        XCTAssertEqual(LastTarget(key: FakePcs.studio2, name: "Studio-PC-2"), last.stored)
        await run.cancelAndJoin()
    }

    func testTwoSightingsWithOneKeyAreOneRow() async {
        let radio = FakeRadio(clock) {
            $0.pc("Studio-PC", FakePcs.studio, rssi: -80, heardAfter: ms(100))
            $0.pc("Studio-PC", FakePcs.studio, rssi: -50, heardAfter: ms(200))
        }
        let session = session(radio, FakeLastPc())
        let run = launch(session)

        await advance(1)

        XCTAssertEqual(
            .pick(rows: [PcRow(pc: studio, mark: nil, bars: 3)], chosen: FakePcs.studio, stillLooking: false),
            session.state
        )
        await run.cancelAndJoin()
    }

    func testAChosenPcThatReconnectsWithAnotherKeyIsNotWrittenTo() async {
        let radio = studioAlone(keyOnReconnect: FakePcs.studioReinstalled)
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)

        session.send()
        await advance(1)

        XCTAssertEqual(.failed(.keyChanged(chosen: studio, now: FakePcs.studioReinstalled)), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertNil(last.stored)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    /// Two photos, and a record of what the session did with each offer it asked for.
    private final class FakeFiles: SharedFiles {
        let names = ["a.jpg", "b.jpg"]
        let bytes: Int64 = 2048
        let problem: FileProblem?
        private let failsWith: FileProblem?
        var fetched: [Pending<Bool>] = []
        var closed: [Int] = []
        var told: [String] = []
        var streamed: [Bool] = []
        /// v3 offers served, and the keys they were armed with.
        var v3Served = 0
        /// Runs as each offer starts.
        var during: () -> Void = {}

        init(problem: FileProblem? = nil, failsWith: FileProblem? = nil) {
            self.problem = problem
            self.failsWith = failsWith
        }

        @MainActor
        func offerV3() async throws -> FileOffer {
            during()
            if let failsWith { throw FilesError(failsWith) }
            let n = fetched.count
            let done = Pending<Bool>()
            fetched.append(done)
            v3Served += 1
            return FileOffer(
                items: names.map { TransferItem(name: $0, size: 1024, sha256: nil) },
                at: [TransferLocation(via: "http", url: "http://192.168.1.9:4000/v3/00")],
                served: { @MainActor in (try? await done.value()) ?? false },
                stop: { self.closed.append(n) },
                told: { self.told.append($0) },
                arm: { _ in }
            )
        }
    }

    func testFilesToAPairedPcGoOverV3AndAskNoTrust() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, paired: true, v3Files: "queued") }
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)

        await advance(read + 1)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual([["a.jpg", "b.jpg"]], radio.offered[FakePcs.studio])
        files.fetched[0].finish(.success(true))
        await runCurrent()
        XCTAssertEqual(.sent(studio), session.state)
        await run.cancelAndJoin()
    }

    func testAPairedPcWithNoRoomOrBusyIsSaidSoAndNotAskedAgain() async {
        for (answer, tooLarge) in [("too_large", true), ("busy", false)] {
            let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, paired: true, v3Files: answer) }
            let files = FakeFiles()
            let session = fileSession(radio, files)
            let run = launch(session)

            await advance(read + 1)
            XCTAssertEqual(.failed(.refused(studio, tooLarge: tooLarge)), session.state)
            XCTAssertEqual(1, radio.askedV3[FakePcs.studio])
            XCTAssertEqual([0], files.closed)
            await run.cancelAndJoin()
        }
    }

    func testFilesAPcAnswersUnsupportedSaysToUpdateItAndOfferNothingElse() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, paired: true, v3Files: "unsupported") }
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)

        await advance(read + 1)
        XCTAssertEqual(.failed(.needsUpdate(studio)), session.state)
        XCTAssertEqual(1, radio.askedV3[FakePcs.studio])
        XCTAssertNil(radio.offered[FakePcs.studio])
        XCTAssertEqual([0], files.closed)
        await run.cancelAndJoin()
    }

    func testAPcWithNoV3GetsNothingAndIsSaidToNeedUpdating() async {
        for shared in [Shared.text(link), .secret(password)] {
            let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, speaksV3: false) }
            let session = make(radio, FakeLastPc(studio), shared)
            let run = launch(session)
            await advance(read + 1)
            XCTAssertEqual(.failed(.needsUpdate(studio)), session.state)
            XCTAssertTrue(radio.delivered.isEmpty && radio.secrets.isEmpty && radio.pairings.isEmpty)
            await run.cancelAndJoin()
        }
    }

    func testAnUnpairedPhoneIsToldToPairFirstWhereOnlyPairedDevicesAreTaken() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, takesUnpaired: false) }
        let session = session(radio)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.failed(.pairFirst(studio)), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testAnUnpairedSecretWherePairingIsOffSaysSoAndPairsNothing() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, takesPairing: false) }
        let session = make(radio, FakeLastPc(studio), .secret(password))
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.failed(.pairingOff(studio)), session.state)
        XCTAssertTrue(radio.pairings.isEmpty && radio.secrets.isEmpty)
        await run.cancelAndJoin()
    }

    private func fileSession(_ radio: FakeRadio, _ files: SharedFiles, _ last: LastPc? = nil) -> ShareSession {
        make(radio, last ?? FakeLastPc(studio), .files(files))
    }

    func testFilesAreOfferedAndSentWaitsForThePcToFetchThem() async {
        let radio = studioAlone()
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)

        await advance(read + 1)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual([["a.jpg", "b.jpg"]], radio.offered[FakePcs.studio])
        XCTAssertEqual(.files(names: ["a.jpg", "b.jpg"], bytes: 2048), session.card.preview)

        await advance(40)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual(1, files.fetched.count)
        files.fetched[0].finish(.success(true))
        await runCurrent()
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([0], files.closed)
        await run.cancelAndJoin()
    }

    func testFilesTheServingGaveUpOnStopBeingServedHoweverLongThatTookAndTryAgainSealsThemAnew() async {
        let radio = studioAlone()
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)

        await advance(read + 1 + 500)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual(1, files.fetched.count)
        files.fetched[0].finish(.success(false))
        await runCurrent()
        XCTAssertEqual(.failed(.notFetched(studio)), session.state)
        XCTAssertEqual([0], files.closed)

        session.retry()
        await advance(read + 1)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual(2, files.fetched.count)
        await run.cancelAndJoin()
    }

    func testFilesThatCannotBeOfferedNeverTouchTheRadio() async {
        let radio = studioAlone()
        let session = fileSession(radio, FakeFiles(problem: .noSpace))
        let run = launch(session)

        await advance(10)
        XCTAssertEqual(.failed(.cannotOffer(.noSpace)), session.state)
        XCTAssertTrue(radio.offered.isEmpty)
        await run.cancelAndJoin()
    }

    func testFilesThatTurnOutUnreadableAreAFailureAndNothingIsOffered() async {
        let radio = studioAlone()
        let session = fileSession(radio, FakeFiles(failsWith: .unreadable))
        let run = launch(session)

        await advance(read + 1)
        XCTAssertEqual(.failed(.cannotOffer(.unreadable)), session.state)
        XCTAssertTrue(radio.offered.isEmpty)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testLeavingAfterTheOfferKeepsTheFilesServed() async {
        let radio = studioAlone()
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.offered(studio), session.state)

        session.close()
        await runCurrent()

        XCTAssertTrue(run.isCompleted)
        XCTAssertEqual(["Studio-PC"], files.told)
        XCTAssertTrue(files.closed.isEmpty)
    }

    func testLeavingWhileTheOfferIsBeingWrittenLetsItFinishAndKeepsTheFilesServed() async {
        let radio = studioAlone(.works(takes: 2))
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)
        await advance(read + 1 + ms(500))
        XCTAssertEqual(.sending(studio), session.state)

        session.close()
        await runCurrent()
        XCTAssertFalse(run.isCompleted)
        await advance(2)

        XCTAssertTrue(run.isCompleted)
        XCTAssertEqual([["a.jpg", "b.jpg"]], radio.offered[FakePcs.studio])
        XCTAssertEqual(["Studio-PC"], files.told)
        XCTAssertTrue(files.closed.isEmpty)
    }

    func testNothingHeardFor8SecondsShowsNoPcNearbyAndLookAgainFindsAPcThatHasAppeared() async {
        let radio = FakeRadio(clock)
        let session = session(radio)
        let run = launch(session)

        await advance(ms(7900))
        XCTAssertEqual(.looking, session.state)
        await advance(ms(200))
        XCTAssertEqual(.noPcNearby, session.state)

        radio.add { self.studio($0) }
        session.retry()
        await runCurrent()
        XCTAssertEqual(.looking, session.state)
        await advance(read + 1)
        XCTAssertEqual(.sent(studio), session.state)
        await run.cancelAndJoin()
    }

    func testAMissingPermissionBlocksAndAfterTheFixARetryLooks() async {
        let radio = studioAlone()
        radio.problemNow = .permissionMissing
        let session = session(radio)
        let run = launch(session)

        await advance(30)
        XCTAssertEqual(.blocked(.permissionMissing), session.state)

        session.retry()
        await runCurrent()
        XCTAssertEqual(.blocked(.permissionMissing), session.state)

        radio.problemNow = nil
        session.retry()
        await advance(read)
        XCTAssertEqual(countdown(studio), session.state)
        await run.cancelAndJoin()
    }

    func testBluetoothTurnedOffWhileLookingBlocksAndTheShareSurvivesIt() async {
        let radio = FakeRadio(clock)
        let session = session(radio)
        let run = launch(session)
        await advance(1)

        radio.problemNow = .bluetoothOff
        await runCurrent()

        XCTAssertEqual(.blocked(.bluetoothOff), session.state)
        XCTAssertFalse(run.isCompleted)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testALinkThatDropsOnceIsReconnectedAndTheTextArrivesOnce() async {
        let radio = studioAlone(.fails(times: 1))
        let session = session(radio)
        _ = launch(session)

        await advance(read + 2)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        await advanceUntilIdle()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testASendThatKeepsFailingIsReportedForgetsNothingAndTryAgainCanWork() async {
        let radio = studioAlone(.fails(times: 2))
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)

        session.send()
        await advance(2)
        XCTAssertEqual(.failed(.couldNotSend(studio)), session.state)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertNil(last.stored)
        XCTAssertEqual(0, radio.openLinks)

        session.retry()
        await advance(read)
        session.send()
        await advance(1)
        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        XCTAssertEqual(LastTarget(key: FakePcs.studio, name: "Studio-PC"), last.stored)
        await run.cancelAndJoin()
    }

    func testASendThatMayHaveArrivedIsReportedAndNeverSentAgain() async {
        let radio = studioAlone(.arrivesThenFails)
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)

        session.send()
        await advance(5)
        XCTAssertEqual(.failed(.couldNotSend(studio)), session.state)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testTextTheWireRefusesFailsBeforeAnythingIsLookedFor() async {
        let refused: [(String?, ShareTextProblem)] = [
            (nil, .empty),
            (String(repeating: "a", count: 2001), .tooLong),
            ("bell\u{07}", .forbiddenCharacter),
        ]
        for (shared, problem) in refused {
            let radio = studioAlone()
            let session = session(radio, shared: shared)
            XCTAssertEqual(.failed(.unsendable(problem)), session.state)
            let run = launch(session)

            await advance(30)
            session.retry()
            session.send()
            await advance(30)

            XCTAssertEqual(.failed(.unsendable(problem)), session.state)
            XCTAssertTrue(radio.delivered.isEmpty)
            session.close()
            await runCurrent()
            XCTAssertTrue(run.isCompleted)
        }
    }

    func testClosingDuringTheCountdownSendsNothing() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)
        await advance(read)
        XCTAssertEqual(1, radio.openLinks)

        session.close()
        await runCurrent()

        XCTAssertTrue(run.isCompleted)
        await advance(30)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testClosingWhileStillReconnectingForASendLeavesAtOnceAndSendsNothing() async {
        let radio = studioAlone()
        let session = session(radio, FakeLastPc())
        let run = launch(session)
        await advance(read)
        await runCurrent()
        session.send()
        await runCurrent()
        XCTAssertEqual(.sending(studio), session.state)

        session.close()
        await runCurrent()

        XCTAssertTrue(run.isCompleted)
        await advance(30)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testClosingWhileReconnectingAfterAFailedWriteLeavesAtOnceAndSendsNothing() async {
        let radio = studioAlone(.fails(times: 1))
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)
        await runCurrent()
        session.send()
        await advance(ms(600))
        XCTAssertEqual(.sending(studio), session.state)

        session.close()
        await runCurrent()

        XCTAssertTrue(run.isCompleted)
        await advance(30)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertNil(last.stored)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testClosingDuringAWriteThatThenFailsSendsNothingOnANewLink() async {
        let radio = studioAlone(.fails(times: 1, after: 2))
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)
        session.send()
        await advance(1)
        XCTAssertEqual(.sending(studio), session.state)

        session.close()
        await advance(30)

        XCTAssertTrue(run.isCompleted)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertNil(last.stored)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testClosingWhileSendingStillFinishesTheWriteAndRemembersThePc() async {
        let radio = studioAlone(.works(takes: 2))
        let last = FakeLastPc()
        let session = session(radio, last)
        let run = launch(session)
        await advance(read)
        session.send()
        await advance(1)
        XCTAssertEqual(.sending(studio), session.state)

        session.close()
        await runCurrent()
        XCTAssertFalse(run.isCompleted)
        await advance(2)

        XCTAssertTrue(run.isCompleted)
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        XCTAssertEqual(LastTarget(key: FakePcs.studio, name: "Studio-PC"), last.stored)
        XCTAssertEqual(0, radio.openLinks)
    }

    func testCancellingTheShareClosesTheLinkItWasHolding() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)
        await advance(read)
        XCTAssertEqual(1, radio.openLinks)

        await run.cancelAndJoin()

        XCTAssertEqual(0, radio.openLinks)
        XCTAssertTrue(radio.delivered.isEmpty)
    }

    func testASessionCannotBeRunTwice() async {
        let radio = studioAlone()
        let session = session(radio)
        let run = launch(session)
        await advanceUntilIdle()
        XCTAssertTrue(run.isCompleted)

        // Kotlin throws here; the Swift run() returns at once and does nothing.
        await session.run()
        await advanceUntilIdle()
        XCTAssertEqual([FakePcs.studio: [link]], radio.delivered)
        XCTAssertEqual(.sent(studio), session.state)
    }

    private let secret = "hunter2 \u{1F511}\n"

    private func secretSession(_ radio: FakeRadio, _ shared: String?? = .none, last: LastPc? = nil) -> ShareSession {
        let text: String? = shared ?? secret
        return make(radio, last ?? FakeLastPc(studio), .secret(text))
    }

    func testASecretGoesOutAsASecretAsItWasCopiedAndNeverAsText() async {
        let radio = studioAlone()
        let last = FakeLastPc()
        let session = secretSession(radio, last: last)
        let run = launch(session)
        await advance(read)

        session.send()
        await advance(read)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [secret]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertEqual(LastTarget(key: FakePcs.studio, name: "Studio-PC"), last.stored)
        await run.cancelAndJoin()
        XCTAssertEqual(0, radio.openLinks)
    }

    func testThePreviewOfASecretIsItsLengthInCharactersAndHoldsNoneOfIt() {
        let session = secretSession(studioAlone())

        XCTAssertEqual(.secret(chars: 10), session.card.preview)
        XCTAssertFalse(String(describing: session.card.preview).contains("hunter2"))
    }

    func testASecretThatCannotBeSentIsRefusedBeforeTheRadioIsTouchedAndIsNotSentAsText() async {
        let refused: [(String?, ShareTextProblem)] = [
            (nil, .empty),
            ("", .empty),
            ("pass\u{07}word", .forbiddenCharacter),
            (String(repeating: "a", count: 2001), .tooLong),
        ]
        for (shared, problem) in refused {
            let radio = studioAlone()
            let session = secretSession(radio, .some(shared))
            let run = launch(session)

            await advance(30)

            XCTAssertEqual(.failed(.unsendable(problem)), session.state)
            XCTAssertTrue(radio.secrets.isEmpty)
            XCTAssertTrue(radio.delivered.isEmpty)
            XCTAssertEqual(0, radio.openLinks)
            await run.cancelAndJoin()
        }
    }

    func testASecretThePcNeverTakesFailsAfterOneTryAndDoesNotStayOnSending() async {
        let radio = studioAlone(.neverFinishes)
        let session = secretSession(radio)
        let run = launch(session)
        await advance(read + 1 + 10)
        XCTAssertEqual(.sending(studio), session.state)

        await advance(55)

        XCTAssertEqual(.failed(.couldNotSend(studio)), session.state)
        XCTAssertTrue(radio.secrets.isEmpty)
        XCTAssertEqual(0, radio.openLinks)
        await run.cancelAndJoin()
    }

    func testASecretWhoseLinkDropsIsSentOnceOnANewLink() async {
        let radio = studioAlone(.fails(times: 1))
        let session = secretSession(radio)
        let run = launch(session)

        await advance(read + 1 + read)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [secret]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    private func unpinnedStudio() -> FakeRadio {
        FakeRadio(clock) {
            $0.pc("Studio-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
    }

    func testASecretToAnUnpairedV3OnlyPcPairsWithTheCodeTypedAndGoesWithIt() async {
        let windows = FakeRadio(clock) {
            $0.pc("Desk-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
        let session = secretSession(windows)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.code(desk, again: false), session.state)
        XCTAssertTrue(windows.secrets.isEmpty)

        // Not 6 digits: asked again, nothing sent.
        session.enterCode("12")
        await advanceUntilIdle()
        XCTAssertEqual(.code(desk, again: true), session.state)

        session.enterCode("123 456")
        await advanceUntilIdle()
        XCTAssertEqual(.sent(desk), session.state)
        XCTAssertEqual([FakePcs.studio], windows.paired)
        XCTAssertEqual([FakePcs.studio: [secret]], windows.secrets)
        await run.cancelAndJoin()
    }

    func testASecretToAnUnpairedPcPairsWithTheCodeAndGoesWithIt() async {
        // A secret never goes ANON.
        let mac = FakeRadio(clock) {
            $0.pc("Desk-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
        let session = secretSession(mac)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.code(desk, again: false), session.state)
        session.enterCode("123456")
        await advanceUntilIdle()
        XCTAssertEqual(.sent(desk), session.state)
        XCTAssertEqual([FakePcs.studio: [secret]], mac.secrets)
        await run.cancelAndJoin()
    }

    func testFilesToAnUnpairedPcThatSpeaksV3GoAnonAndAskNoTrust() async {
        let radio = FakeRadio(clock) { $0.pc("Studio-PC", FakePcs.studio, v3Files: "queued") }
        let files = FakeFiles()
        let session = fileSession(radio, files)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.offered(studio), session.state)
        XCTAssertEqual([["a.jpg", "b.jpg"]], radio.offered[FakePcs.studio])
        files.fetched[0].finish(.success(true))
        await runCurrent()
        XCTAssertEqual(.sent(studio), session.state)
        await run.cancelAndJoin()
    }

    func testAWrongCodeEndsTheShareAndNeverPairsAgainOnItsOwn() async {
        let windows = FakeRadio(clock) {
            $0.pc("Desk-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
        let session = secretSession(windows)
        let run = launch(session)
        await advance(read + 1)
        session.enterCode("654321")
        await advanceUntilIdle()
        XCTAssertEqual(.failed(.couldNotSend(desk)), session.state)
        // A second pairing would put a new code before the PC's user.
        XCTAssertEqual([FakePcs.studio: 1], windows.pairings)
        XCTAssertTrue(windows.secrets.isEmpty)
        XCTAssertTrue(windows.paired.isEmpty)
        await run.cancelAndJoin()
    }

    func testClosingTheSheetOnTheCodeSendsNothing() async {
        let windows = FakeRadio(clock) {
            $0.pc("Desk-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
        let session = secretSession(windows)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.code(desk, again: false), session.state)
        session.close()
        await advanceUntilIdle()
        XCTAssertTrue(run.isCompleted)
        XCTAssertTrue(windows.secrets.isEmpty)
        // A code typed after it is dropped.
        session.enterCode("123456")
        await advanceUntilIdle()
        XCTAssertTrue(windows.secrets.isEmpty)
    }

    func testCancellingTheCodeSendsNothing() async {
        let windows = FakeRadio(clock) {
            $0.pc("Desk-PC", FakePcs.studio, rssi: -70, heardAfter: ms(200), readTakes: ms(400))
        }
        let session = secretSession(windows)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.code(desk, again: false), session.state)
        session.enterCode(nil)
        await advanceUntilIdle()
        XCTAssertTrue(run.isCompleted)
        XCTAssertTrue(windows.secrets.isEmpty)
        XCTAssertTrue(windows.paired.isEmpty)
        XCTAssertEqual(0, windows.openLinks)
    }

    private let password = "Tr0ub4dor&3"

    func testTextThatCanGoBothWaysOpensAsItWasHandedOverAndSaysItFlips() {
        XCTAssertEqual(ShareCard(preview: .text("see you at 8"), flips: true), session(studioAlone(), shared: "see you at 8").card)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 11), flips: true), secretSession(studioAlone(), password).card)
    }

    func testFlippedToASecretWhileLookingTheTextGoesOutAsASecretAndNeverAsText() async {
        let radio = studioAlone()
        let session = session(radio, shared: password)
        let run = launch(session)
        XCTAssertEqual(.looking, session.state)

        session.sendAsSecret(true)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 11), flips: true), session.card)
        XCTAssertFalse(String(describing: session.card).contains(password))
        await advance(read + 1)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [password]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testFlippedToTextWhileLookingAGuessedSecretGoesOutAsText() async {
        let radio = studioAlone()
        let session = secretSession(radio, password)
        let run = launch(session)

        session.sendAsSecret(false)
        XCTAssertEqual(ShareCard(preview: .text(password), flips: true), session.card)
        await advance(read + 1)

        XCTAssertEqual([FakePcs.studio: [password]], radio.delivered)
        XCTAssertTrue(radio.secrets.isEmpty)
        await run.cancelAndJoin()
    }

    func testAFlipDuringTheCountdownStartsTheCancelWindowOver() async {
        let radio = studioAlone()
        let session = session(radio, shared: password)
        let run = launch(session)
        await advance(read + ms(900))
        XCTAssertEqual(countdown(studio), session.state)

        session.sendAsSecret(true)
        await runCurrent()
        XCTAssertEqual(countdown(studio, restarts: 1), session.state)
        await advance(ms(900))
        XCTAssertEqual(countdown(studio, restarts: 1), session.state)
        XCTAssertTrue(radio.secrets.isEmpty)
        await advance(ms(101))

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [password]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testSettingTheKindItAlreadyHasDoesNotStartTheCancelWindowOver() async {
        let radio = studioAlone()
        let session = session(radio, shared: password)
        let run = launch(session)
        await advance(read + ms(900))

        session.sendAsSecret(false)
        await advance(ms(101))

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [password]], radio.delivered)
        await run.cancelAndJoin()
    }

    func testFlippedInThePickerTheChosenPcGetsASecret() async {
        let radio = studioAlone()
        let session = session(radio, FakeLastPc(), shared: password)
        let run = launch(session)
        await advance(read)
        XCTAssertTrue(isPick(session.state))

        session.sendAsSecret(true)
        session.send()
        await advance(read)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual([FakePcs.studio: [password]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testFlippedWhileNothingIsNearbyOrBluetoothIsOffTheNextLookSendsASecret() async {
        for blocked in [false, true] {
            let radio = FakeRadio(clock)
            if blocked { radio.problemNow = .bluetoothOff }
            let session = session(radio, shared: password)
            let run = launch(session)
            await advance(30)
            XCTAssertEqual(blocked ? .blocked(.bluetoothOff) : .noPcNearby, session.state)

            session.sendAsSecret(true)
            XCTAssertEqual(ShareCard(preview: .secret(chars: 11), flips: true), session.card)
            radio.problemNow = nil
            radio.add { self.studio($0) }
            session.retry()
            await advance(read + 1)

            XCTAssertEqual(.sent(studio), session.state)
            XCTAssertEqual([FakePcs.studio: [password]], radio.secrets)
            XCTAssertTrue(radio.delivered.isEmpty)
            await run.cancelAndJoin()
        }
    }

    func testOnceSendingHasBegunAFlipChangesNothingThroughARetryToo() async {
        let radio = studioAlone(.fails(times: 2))
        let session = secretSession(radio, password)
        let run = launch(session)
        await advance(read + 1)
        XCTAssertEqual(.sending(studio), session.state)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 11)), session.card)

        session.sendAsSecret(false)
        await advance(read)
        XCTAssertEqual(.failed(.couldNotSend(studio)), session.state)
        session.sendAsSecret(false)
        session.retry()
        await runCurrent()
        XCTAssertEqual(.looking, session.state)
        session.sendAsSecret(false)
        await advance(read + 1 + read)

        XCTAssertEqual(.sent(studio), session.state)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 11)), session.card)
        XCTAssertEqual([FakePcs.studio: [password]], radio.secrets)
        XCTAssertTrue(radio.delivered.isEmpty)
        await run.cancelAndJoin()
    }

    func testTextOnlyOneEnvelopeTakesDoesNotFlip() {
        let padded = password + String(repeating: " ", count: 1995)
        let classicalOnly = session(studioAlone(), shared: padded)
        XCTAssertEqual(ShareCard(preview: .text(password)), classicalOnly.card)
        classicalOnly.sendAsSecret(true)
        XCTAssertEqual(ShareCard(preview: .text(password)), classicalOnly.card)

        let secretOnly = secretSession(studioAlone(), "   ")
        XCTAssertEqual(ShareCard(preview: .secret(chars: 3)), secretOnly.card)
        secretOnly.sendAsSecret(false)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 3)), secretOnly.card)
    }

    func testASecretTheSecretEnvelopeRefusesDoesNotFlipToTextAndStaysRefused() async {
        let radio = studioAlone()
        let session = secretSession(radio, password + String(repeating: " ", count: 1995))
        let run = launch(session)

        session.sendAsSecret(false)
        await advance(30)

        XCTAssertEqual(.failed(.unsendable(.tooLong)), session.state)
        XCTAssertEqual(ShareCard(preview: .secret(chars: 2006)), session.card)
        XCTAssertTrue(radio.delivered.isEmpty)
        XCTAssertTrue(radio.secrets.isEmpty)
        await run.cancelAndJoin()
    }

    func testFilesDoNotFlip() {
        let session = fileSession(studioAlone(), FakeFiles())

        session.sendAsSecret(true)

        XCTAssertFalse(session.card.flips)
        if case .files = session.card.preview {} else { XCTFail("not files") }
    }
}
