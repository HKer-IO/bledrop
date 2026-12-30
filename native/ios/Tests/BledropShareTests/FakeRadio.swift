import BledropProtocol
import Foundation
@testable import BledropShare

/// Virtual time, as kotlinx-coroutines-test gives the Android tests. Sleeps wait for
/// `advance(by:)`. Between wake-ups the clock lets every task that can run, run: it yields the
/// main actor many times and pauses briefly in real time so work that hopped off the main
/// actor (a call into a non-isolated protocol method) can come back. Durations are kept in
/// whole nanoseconds so 0.2 + 0.4 is exactly 0.6.
@MainActor
final class FakeClock: ShareClock {
    private(set) var now: Int64 = 0
    private var sleepers: [(id: Int, at: Int64, wake: Pending<Void>)] = []
    private var nextId = 0

    /// Bumped by anything that happens, so `settle` can tell when nothing more does.
    var activity = 0

    nonisolated init() {}

    func sleep(_ seconds: TimeInterval) async throws {
        if seconds <= 0 { return }
        activity += 1
        let at = seconds.isFinite ? now + Int64((seconds * 1e9).rounded()) : .max
        let wake = Pending<Void>()
        let id = nextId
        nextId += 1
        sleepers.append((id, at, wake))
        wake.onDone { [weak self] in
            self?.sleepers.removeAll { $0.id == id }
            self?.activity += 1
        }
        try await wake.value()
    }

    /// Kotlin's `advanceTimeBy`: runs everything due strictly before now + `seconds`, then
    /// stands at that instant without running what is due exactly then.
    func advance(by seconds: TimeInterval) async {
        let target = now + Int64((seconds * 1e9).rounded())
        await settle()
        while let next = sleepers.map(\.at).min(), next < target {
            now = next
            wakeDue()
            await settle()
        }
        now = target
        await settle()
    }

    /// Kotlin's `runCurrent`: runs what is due now.
    func runCurrent() async {
        await settle()
        while sleepers.contains(where: { $0.at <= now }) {
            wakeDue()
            await settle()
        }
    }

    /// Kotlin's `advanceUntilIdle`: runs everything that will ever be due.
    func advanceUntilIdle() async {
        await settle()
        while let next = sleepers.map(\.at).filter({ $0 != .max }).min() {
            now = max(now, next)
            wakeDue()
            await settle()
        }
    }

    private func wakeDue() {
        let due = sleepers.filter { $0.at <= now }
        for sleeper in due { sleeper.wake.finish(.success(())) }
    }

    /// Lets every runnable task run until nothing has happened for a few rounds.
    func settle() async {
        var quiet = 0
        var seen = activity
        while quiet < 4 {
            for _ in 0..<30 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 200_000)
            for _ in 0..<10 { await Task.yield() }
            if activity == seen {
                quiet += 1
            } else {
                quiet = 0
                seen = activity
            }
        }
    }
}

func ms(_ n: Double) -> TimeInterval {
    n / 1000
}

/// A scripted radio. All waiting is on the fake clock, so tests step it with virtual time.
///
///     FakeRadio(clock) {
///         $0.pc("Studio-PC", key: FakePcs.studio, rssi: -48, heardAfter: ms(200))
///         $0.pc("Studio-PC-2", key: FakePcs.studio2, heardAfter: ms(900))
///     }
final class FakeRadio: Radio, @unchecked Sendable {
    let clock: FakeClock
    private let script = Script()
    private var scans: [AsyncThrowingStream<any Sighting, Error>.Continuation] = []

    /// Set mid-scan to model Bluetooth turned off: the running scan fails.
    var problemNow: RadioProblem? {
        didSet {
            guard let problemNow else { return }
            for scan in scans { scan.finish(throwing: RadioError("scan stopped: \(problemNow)")) }
        }
    }

    /// File offers each PC queued, as the names offered, in order.
    var offered: [PcKey: [[String]]] = [:]
    /// Files offers each PC was asked, whatever it answered.
    var askedV3: [PcKey: Int] = [:]

    /// Links and text that reached each PC through `PcLink.send`, in order.
    var delivered: [PcKey: [String]] = [:]

    /// What reached each PC as a secret, PAIRED or with a pairing, in order.
    var secrets: [PcKey: [String]] = [:]
    /// PCs paired from the sheet, to send a secret.
    var paired: [PcKey] = []
    /// Pairings started, each one a code on the PC's screen.
    var pairings: [PcKey: Int] = [:]

    struct PairingFailed: Error { let why: String }

    /// Links open right now.
    fileprivate(set) var openLinks = 0

    init(_ clock: FakeClock, _ build: (Script) -> Void = { _ in }) {
        self.clock = clock
        build(script)
    }

    /// More PCs, heard by scans that start after this call.
    func add(_ more: (Script) -> Void) {
        more(script)
    }

    func problem() -> RadioProblem? {
        problemNow
    }

    func scan() -> AsyncThrowingStream<any Sighting, Error> {
        AsyncThrowingStream { continuation in
            scans.append(continuation)
            if let problemNow {
                continuation.finish(throwing: RadioError("scan stopped: \(problemNow)"))
                return
            }
            let clock = clock
            var tasks: [Task<Void, Never>] = []
            if let after = script.scanFailsAfter {
                tasks.append(Task { @MainActor in
                    do { try await clock.sleep(after) } catch { return }
                    continuation.finish(throwing: RadioError("scan failed"))
                })
            }
            let pcs = script.pcs.enumerated().sorted { ($0.element.heardAfter, $0.offset) < ($1.element.heardAfter, $1.offset) }.map(\.element)
            tasks.append(Task { @MainActor [self] in
                var at: TimeInterval = 0
                for (i, pc) in pcs.enumerated() {
                    do { try await clock.sleep(pc.heardAfter - at) } catch { return }
                    at = pc.heardAfter
                    continuation.yield(FakeSighting("fake-\(i)", pc, self))
                }
            })
            let producers = tasks
            continuation.onTermination = { _ in producers.forEach { $0.cancel() } }
        }
    }

    final class Script {
        fileprivate var pcs: [FakePc] = []
        fileprivate var scanFailsAfter: TimeInterval?

        /// Every scan dies this long after it starts, with no `problem` to explain it.
        func scanFails(after: TimeInterval) {
            scanFailsAfter = after
        }

        func pc(
            _ name: String,
            _ key: PcKey,
            rssi: Int = -50,
            heardAfter: TimeInterval = 0,
            readTakes: TimeInterval = 0,
            /// How long the first open takes, when that differs from the ones after it.
            firstReadTakes: TimeInterval? = nil,
            /// false: open() throws once `readTakes` has passed.
            readable: Bool = true,
            /// The first this many opens throw, as a refused connect does. Later ones work.
            readFails: Int = 0,
            send: Send = .works(),
            /// The `device_id` every open after the first answers with.
            keyOnReconnect: PcKey? = nil,
            /// This phone is paired with the PC: everything goes PAIRED.
            paired: Bool = false,
            /// What the PC answers a files offer: "queued", "unsupported", "too_large", "busy".
            v3Files: String = "queued",
            /// The PC serves INFO. Without it, it needs a newer Sidepass.
            speaksV3: Bool = true,
            /// INFO's UNPAIRED and PAIRING.
            takesUnpaired: Bool = true,
            takesPairing: Bool = true,
            pairCode: String = "123456"
        ) {
            pcs.append(FakePc(
                name: name, key: key, rssi: rssi, heardAfter: heardAfter, readTakes: readTakes,
                firstReadTakes: firstReadTakes ?? readTakes, readable: readable, readFails: readFails, send: send,
                keyOnReconnect: keyOnReconnect, paired: paired, v3Files: v3Files,
                speaksV3: speaksV3, takesUnpaired: takesUnpaired, takesPairing: takesPairing, pairCode: pairCode
            ))
        }
    }

    enum Send {
        case works(takes: TimeInterval = 0)

        /// The first `times` writes fail, each `after` that long on the air. Later ones work.
        case fails(times: Int = .max, after: TimeInterval = 0)

        case neverFinishes

        /// Each write arrives, then its answer is lost: the PC has it, the phone cannot know.
        case arrivesThenFails
    }

    fileprivate final class FakePc {
        let name: String
        let key: PcKey
        let rssi: Int
        let heardAfter: TimeInterval
        let readTakes: TimeInterval
        let firstReadTakes: TimeInterval
        let readable: Bool
        let readFails: Int
        let send: Send
        let keyOnReconnect: PcKey?
        let paired: Bool
        let v3Files: String
        let speaksV3: Bool
        let takesUnpaired: Bool
        let takesPairing: Bool
        let pairCode: String
        var tries = 0
        var opens = 0
        var failedWrites = 0

        init(name: String, key: PcKey, rssi: Int, heardAfter: TimeInterval, readTakes: TimeInterval, firstReadTakes: TimeInterval,
             readable: Bool, readFails: Int, send: Send, keyOnReconnect: PcKey?, paired: Bool, v3Files: String,
             speaksV3: Bool, takesUnpaired: Bool, takesPairing: Bool, pairCode: String) {
            self.name = name
            self.key = key
            self.rssi = rssi
            self.heardAfter = heardAfter
            self.readTakes = readTakes
            self.firstReadTakes = firstReadTakes
            self.readable = readable
            self.readFails = readFails
            self.send = send
            self.keyOnReconnect = keyOnReconnect
            self.paired = paired
            self.v3Files = v3Files
            self.speaksV3 = speaksV3
            self.takesUnpaired = takesUnpaired
            self.takesPairing = takesPairing
            self.pairCode = pairCode
        }
    }

    private final class FakeSighting: Sighting, @unchecked Sendable {
        let id: String
        private let script: FakePc
        private let radio: FakeRadio

        init(_ id: String, _ script: FakePc, _ radio: FakeRadio) {
            self.id = id
            self.script = script
            self.radio = radio
        }

        var rssi: Int { script.rssi }

        @MainActor
        func open() async throws -> any PcLink {
            script.tries += 1
            let nth = script.tries
            try await radio.clock.sleep(nth == 1 ? script.firstReadTakes : script.readTakes)
            if !script.readable || nth <= script.readFails { throw RadioError("\(script.name) did not answer") }
            let key = (script.opens > 0 ? script.keyOnReconnect : nil) ?? script.key
            script.opens += 1
            radio.openLinks += 1
            radio.clock.activity += 1
            return FakeLink(Pc(name: script.name, key: key), script, radio)
        }
    }

    private final class FakeLink: PcLink, @unchecked Sendable {
        let pc: Pc
        private let script: FakePc
        private let radio: FakeRadio
        private var isOpen = true

        init(_ pc: Pc, _ script: FakePc, _ radio: FakeRadio) {
            self.pc = pc
            self.script = script
            self.radio = radio
        }

        var speaksV3: Bool { script.speaksV3 }
        var paired: Bool { script.paired }
        var takesUnpaired: Bool { script.takesUnpaired }
        var takesPairing: Bool { script.takesPairing }

        @MainActor
        func send(_ text: ShareText) async throws {
            try await write()
            radio.delivered[pc.key, default: []].append(text.body)
            try answerLost()
        }

        @MainActor
        func secret(_ secret: ShareSecret) async throws {
            precondition(script.paired, "a secret goes PAIRED only")
            try await write()
            radio.secrets[pc.key, default: []].append(secret.body)
            try answerLost()
        }

        @MainActor
        func offerV3(_ files: FileOffer, from: String) async throws -> Bool {
            radio.askedV3[pc.key, default: 0] += 1
            try await write()
            switch script.v3Files {
            case "queued":
                radio.offered[pc.key, default: []].append(files.items.map(\.name))
                return true
            case "too_large": throw PcRefusedError(tooLarge: true)
            case "busy": throw PcRefusedError(tooLarge: false)
            default: return false
            }
        }

        @MainActor
        func pairAndSend(_ secret: ShareSecret, askCode: @escaping @Sendable () async -> String?) async throws -> Bool {
            radio.pairings[pc.key, default: 0] += 1
            while true {
                // As the core, which throws its own error, not a RadioError.
                guard let code = await askCode() else { throw PairingFailed(why: "cancelled") }
                // A code that is not 6 digits is asked for again; a wrong one ends it.
                let digits = code.filter(\.isNumber)
                if digits.count != 6 { continue }
                guard digits == script.pairCode else { throw PairingFailed(why: "the code didn't match") }
                radio.paired.append(pc.key)
                radio.secrets[pc.key, default: []].append(secret.body)
                return true
            }
        }

        @MainActor
        private func write() async throws {
            switch script.send {
            case .works(let takes):
                try await radio.clock.sleep(takes)
            case .fails(let times, let after):
                if script.failedWrites < times {
                    try await radio.clock.sleep(after)
                    script.failedWrites += 1
                    throw RadioError("the link to \(pc.name) dropped")
                }
            case .neverFinishes:
                try await Pending<Void>().value()
            case .arrivesThenFails:
                break
            }
            radio.clock.activity += 1
        }

        private func answerLost() throws {
            if case .arrivesThenFails = script.send { throw MaybeSentError("\(pc.name) took it, then the link dropped") }
        }

        func close() {
            if isOpen { radio.openLinks -= 1 }
            isOpen = false
        }
    }
}

/// A last target held in memory.
final class FakeLastPc: LastPc {
    var stored: LastTarget?

    init(_ stored: LastTarget? = nil) {
        self.stored = stored
    }

    convenience init(_ pc: Pc) {
        self.init(LastTarget(key: pc.key, name: pc.name))
    }

    func load() -> LastTarget? {
        stored
    }

    func save(_ pc: Pc) {
        stored = LastTarget(key: pc.key, name: pc.name)
    }

}

/// `device_id`s, as INFO carries them.
enum FakePcs {
    static let studio = key("68f53e51da51e02cac2fcf149f90d086")
    static let studio2 = key("23385f21a89e2ca951a05914ccfa417e")
    static let macbook = key("0c66d39a0c87577a23c70a75c8fce40e")
    static let studioReinstalled = key("f7be4be7b7dd3634dceebcb955e288df")

    private static func key(_ hex: String) -> PcKey {
        PcKey.parseHex(hex)!
    }
}
