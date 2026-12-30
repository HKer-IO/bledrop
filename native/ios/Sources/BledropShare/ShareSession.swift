import BledropProtocol
import Foundation

/// A PC's INFO `device_id` (`SPEC.md` §3): 16 random bytes made once per install.
/// The identity of a PC everywhere in this package: the auto-send rule, picker rows, the last
/// target. Never a name, never a BLE address. It is not secret and proves nothing: a PAIRED
/// session authenticates the PC, and an ANON one trusts nothing.
public struct PcKey: Hashable, Sendable, CustomStringConvertible {
    public static let length = 16

    /// The 16 bytes of `device_id`.
    public let bytes: Data

    private init(_ bytes: Data) {
        self.bytes = bytes
    }

    /// The first 8 lowercase hex digits: what the sheet shows beside the name.
    public var fingerprint: String { String(hex.prefix(8)) }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    public var description: String { "PcKey(\(fingerprint))" }

    /// Nil unless `bytes` is 16 bytes long. A P-256 key kept from before v3 is no `device_id`.
    public static func parse(_ bytes: Data) -> PcKey? {
        bytes.count == length ? PcKey(Data(bytes)) : nil
    }

    public static func parseHex(_ hex: String) -> PcKey? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let hi = hexValue(digits[i]), let lo = hexValue(digits[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
        }
        return parse(bytes)
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// A PC whose key the phone has read over a connection. A scan hit alone is never a Pc.
public struct Pc: Hashable, Sendable {
    public let name: String
    public let key: PcKey

    public init(name: String, key: PcKey) {
        self.name = name
        self.key = key
    }
}

/// One picker row. Every row has a key because every row is a `Pc`. `bars` is 1...3.
public struct PcRow: Equatable, Sendable {
    public enum Mark: Equatable, Sendable {
        /// The last target, by key.
        case lastUsed

        /// The last target's name under another key: a reinstall, or someone posing as it.
        case differentKey
    }

    public let pc: Pc
    public let mark: Mark?
    public let bars: Int

    public init(pc: Pc, mark: Mark?, bars: Int) {
        self.pc = pc
        self.mark = mark
        self.bars = bars
    }
}

/// What the card at the top of the sheet says is shared.
public enum SharePreview: Equatable, Sendable {
    case link(host: String, url: String)
    case text(String)
    case files(names: [String], bytes: Int64)

    /// A secret is never shown, so this holds its length in code points and nothing else.
    case secret(chars: Int)

    public static func of(_ shared: String?) -> SharePreview {
        let body = sharedBody(shared)
        if let host = urlAuthority(body) { return .link(host: host, url: body) }
        return .text(body)
    }
}

/// The card at the top of the sheet. With `flips` set the user can still turn the text into a
/// secret or back, and `preview` follows: it is `.secret` exactly while the text goes as a secret.
public struct ShareCard: Equatable, Sendable {
    public let preview: SharePreview
    public let flips: Bool

    public init(preview: SharePreview, flips: Bool = false) {
        self.preview = preview
        self.flips = flips
    }
}

/// What one share carries, as the sharing app handed it over. Text arrives as what the sheet
/// takes it for. The user can flip it until the first write, when it can be sent both ways.
public enum Shared {
    /// A link or short text: PAIRED, or ANON to a PC that takes unpaired devices.
    case text(String?)

    /// Text that opens as a secret: no screen shows it, and it goes PAIRED, or with a pairing,
    /// never ANON. If a secret refuses it the share is refused. Nothing but the user's own flip
    /// sends it as text.
    case secret(String?)

    case files(any SharedFiles)

    /// Text as `guessKind` takes it.
    public static func text(_ text: String?, flaggedSensitive: Bool) -> Shared {
        guessKind(text, flaggedSensitive: flaggedSensitive) == .secret ? .secret(text) : .text(text)
    }
}

/// The PC the last share went to. `name` is nil when it was stored before names were kept.
public struct LastTarget: Equatable, Sendable {
    public let key: PcKey
    public let name: String?

    public init(key: PcKey, name: String?) {
        self.key = key
        self.name = name
    }
}

/// Where the last target lives. Called from the main actor.
public protocol LastPc {
    /// Nil when nothing is stored or the stored bytes are not a key.
    func load() -> LastTarget?
    func save(_ pc: Pc)
}

/// All in seconds. The defaults come from a real phone (Android 16) against the Linux
/// receiver. The LE connect alone took 1.29, 1.29, 1.32, 2.58, 3.85, 3.87 and over 3.9 seconds
/// across seven tries: multiples of the PC's 1.28 second advertising interval. A whole open,
/// which is the connect, service discovery and five reads, took about 2.6 seconds when the
/// connect was fast. Any of them may be `.infinity`.
public struct ShareTimings: Equatable, Sendable {
    /// With no sighting heard by then, looking gives up with "No PC nearby". A sighting that
    /// was heard is never given up on mid-read: looking waits for reads in flight, for at most
    /// `probe` more.
    public var lookFor: TimeInterval
    /// One open: the connect, discovery and the key and name reads. It covers a connect that
    /// lands on the fourth advertisement or later, because cutting a slow connect off and
    /// starting over costs another 1.3 to 3.9 seconds and may be just as slow.
    public var probe: TimeInterval
    /// The pause before a sighting whose read failed is read again.
    public var probeAgainAfter: TimeInterval
    /// The cancel window before an auto-send.
    public var cancelWindow: TimeInterval
    /// One write: the frames of a link or text, or for a secret or a file offer the new link
    /// and key exchange as well. A secret took about 3.5 seconds on a real phone, and a first
    /// one to a PC on a poor link may need many times that. Past this the PC is taken for gone,
    /// so "Sending" cannot stay up for minutes with nothing to tap.
    public var write: TimeInterval
    /// How long "Sent" stays up before the sheet goes away.
    public var sentLinger: TimeInterval

    public init(
        lookFor: TimeInterval = 8,
        probe: TimeInterval = 10,
        probeAgainAfter: TimeInterval = 1,
        cancelWindow: TimeInterval = 1,
        write: TimeInterval = 60,
        sentLinger: TimeInterval = 1.5
    ) {
        self.lookFor = lookFor
        self.probe = probe
        self.probeAgainAfter = probeAgainAfter
        self.cancelWindow = cancelWindow
        self.write = write
        self.sentLinger = sentLinger
    }
}

/// Everything the sheet can show, and nothing the phone cannot observe. `sent` means frames
/// were written. Whether the PC's user kept the message is not knowable here.
public enum ShareUiState: Equatable, Sendable {
    case looking

    /// Set once per window, not per tick. The view animates over `window` seconds itself.
    /// `restarts` counts the times the window began again, so a window that starts over is a
    /// new state.
    case countdown(pc: Pc, window: TimeInterval, restarts: Int)

    /// `rows` has the last target first, then strongest first. `chosen` is one of `rows`, or
    /// nil until the user taps one. `stillLooking` is true while a sighting is still being read.
    case pick(rows: [PcRow], chosen: PcKey?, stillLooking: Bool)

    /// `preparing` is true only while files are read and sealed before they can be offered.
    case sending(Pc, preparing: Bool = false)

    /// A secret to a PC this phone is not paired with goes with a pairing: type the code the
    /// PC shows. `again` after a code that was not 6 digits.
    case code(Pc, again: Bool)

    /// Files only: the offer was written, and the PC has not fetched them yet.
    case offered(Pc)

    /// For text and a secret, frames were written. For files, the PC fetched all of them.
    case sent(Pc)

    case noPcNearby

    case blocked(RadioProblem)

    case failed(Why)

    public enum Why: Equatable, Sendable {
        /// Refused before the radio was touched. Retrying cannot help.
        case unsendable(ShareTextProblem)

        /// Files that cannot be offered as they are, or from where the phone is.
        case cannotOffer(FileProblem)

        /// The offer reached the PC and the files were not fetched: ignored there, another network, or cancelled.
        case notFetched(Pc)

        /// The scan died (nil), or the link dropped and one reconnect did not help.
        case couldNotSend(Pc?)

        /// The PC the sheet named answered a reconnect with another `device_id`. Nothing was
        /// written to it.
        case keyChanged(chosen: Pc, now: PcKey)

        /// The PC speaks no v3, or answered `unsupported`: it needs a newer Sidepass.
        case needsUpdate(Pc)

        /// The PC takes messages only from paired devices now, and this phone is not paired.
        case pairFirst(Pc)

        /// A secret to a PC this phone is not paired with goes with a pairing, and the PC
        /// takes none now.
        case pairingOff(Pc)

        /// The PC answered the files offer: no room for them (`tooLarge`), or busy with others.
        case refused(Pc, tooLarge: Bool)
    }
}

/// One share, start to finish. Single-use: build one per share.
///
/// Everything runs on the main actor, and every task it starts inherits it, so there are no
/// locks. Time is only `clock`, so a test's virtual clock drives it.
///
/// To observe it, read `state` and `card`, and set `onChange`: it is called on the main actor
/// after every change of either, with both as they are then. An assignment that changes
/// nothing calls nothing.
@MainActor
public final class ShareSession {
    private let radio: any Radio
    private let lastPc: any LastPc
    private let timings: ShareTimings
    private let clock: ShareClock
    private let from: String

    /// Decided before the radio is touched. A secret that cannot go out as one is refused, never sent as text.
    private let load: Load

    public private(set) var state: ShareUiState {
        didSet { if state != oldValue { onChange?(state, card) } }
    }

    public private(set) var card: ShareCard {
        didSet { if card != oldValue { onChange?(state, card) } }
    }

    /// Called on the main actor after every change of `state` or `card`.
    public var onChange: ((ShareUiState, ShareCard) -> Void)?

    // Rendezvous: a tap reaches only the phase waiting on it. A stale or double tap finds no
    // one waiting and is dropped.
    private let sendTaps = Taps()
    private let changeTaps = Taps()
    private let retryTaps = Taps()
    private let codes = Codes()
    /// Codes asked for in this pairing: after the first, the field says to type it again.
    private var codesAsked = 0
    private let flips = Taps()
    private let chosen = Observed<PcKey?>(nil)

    private var started = false
    private var leaving = false

    /// Frames are on the air. Only then does leaving wait: a half-written message helps nobody.
    private var writing = false
    private var lap: Task<Void, Error>?

    /// The link that read the first PC, held so a zero-tap send to it needs no second connection.
    private var kept: (any PcLink)?

    /// `from` is shown on the PC prompt as the sender. Characters the wire forbids are dropped.
    public init(
        radio: any Radio,
        lastPc: any LastPc,
        shared: Shared,
        from: String,
        timings: ShareTimings = ShareTimings(),
        clock: ShareClock = SystemShareClock()
    ) {
        self.radio = radio
        self.lastPc = lastPc
        self.timings = timings
        self.clock = clock
        let from = senderName(from)
        self.from = from
        let load: Load
        switch shared {
        case .text(let text):
            load = Load.of(classical(text, from), secret(text, from))
        case .secret(let text):
            load = Load.of(secret(text, from), classical(text, from))
        case .files(let files):
            if let problem = files.problem {
                load = .refused(.cannotOffer(problem), Cargo.files(files).preview)
            } else {
                load = .ready(Ready(cargo: .files(files), other: nil))
            }
        }
        self.load = load
        switch load {
        case .refused(let why, let preview):
            state = .failed(why)
            card = ShareCard(preview: preview)
        case .ready(let ready):
            state = .looking
            card = ShareCard(preview: ready.cargo.preview, flips: ready.other != nil)
        }
    }

    /// Runs the share. Returns when the sheet should go away: after Sent has lingered, or
    /// after `close`. Cancelling the caller's task aborts hard, and every link closes on the way
    /// out. A second call returns at once and does nothing, which is the guard against sending twice.
    public func run() async {
        guard !started else { return }
        started = true
        if leaving { return }
        let lap = Task { @MainActor in try await self.laps() }
        self.lap = lap
        let ended = await withTaskCancellationHandler {
            await lap.result
        } onCancel: {
            lap.cancel()
        }
        // Only a radio or a file source that throws what its protocol does not allow gets here.
        if case .failure(let error) = ended, !(error is CancellationError), !leaving {
            state = .failed(.couldNotSend(nil))
        }
    }

    /// Countdown: send now. Pick: send to the chosen row, when one is chosen.
    public func send() {
        sendTaps.offer()
    }

    /// Countdown only: stop the timer and show the picker.
    public func changePc() {
        changeTaps.offer()
    }

    /// Pick only: highlight a row. Ignored unless `key` is a row on screen. Does not send.
    public func choose(_ key: PcKey) {
        guard case .pick(let rows, _, _) = state else { return }
        if rows.contains(where: { $0.pc.key == key }) { chosen.value = key }
    }

    /// Sends the text as a secret, or as the link or text it otherwise is. It works while
    /// `card` says it flips, which ends for good when the first write begins. During a
    /// countdown the cancel window starts over, so the new kind gets all of it. Idempotent.
    public func sendAsSecret(_ on: Bool) {
        guard case .ready(let load) = load, let next = load.other else { return }
        if load.cargo.isSecret == on { return }
        load.other = load.cargo
        load.cargo = next
        card = ShareCard(preview: next.preview, flips: true)
        flips.offer()
    }

    /// The code typed on `.code`, or nil to cancel the pairing (and the share).
    public func enterCode(_ code: String?) {
        // Cancel ends the share: nothing is sent or paired.
        guard let code else { return close() }
        codes.offer(code)
    }

    /// NoPcNearby, Blocked and the retryable failures: start over from Looking.
    public func retry() {
        retryTaps.offer()
    }

    /// The user is leaving. `run` returns at once, except while frames are being written:
    /// then the write finishes and the target is remembered first. Files that were offered
    /// and not fetched yet stay served. Idempotent.
    public func close() {
        leaving = true
        codes.close()
        if !writing { lap?.cancel() }
    }

    private func laps() async throws {
        guard case .ready(let load) = load else {
            // Refused: the failure stays up until the sheet goes away.
            try await Pending<Void>().value()
            return
        }
        while true {
            let rest = try await attempt(load)
            state = rest
            if leaving { break }
            if case .sent = rest {
                try await clock.sleep(timings.sentLinger)
                break
            }
            try await retryTaps.receive()
        }
    }

    /// One lap from Looking to the state to rest on. Leaves the radio idle however it ends.
    private func attempt(_ load: Ready) async throws -> ShareUiState {
        if let problem = radio.problem() { return .blocked(problem) }
        state = .looking
        chosen.value = nil
        let last = lastPc.load()
        let nearby = Observed(Nearby())
        defer { dropKept() }
        do {
            return try await whileScanning(nearby) { scan in
                try await self.look(load, nearby, last, scan)
            }
        } catch is RadioError {
            if let problem = radio.problem() { return .blocked(problem) }
            return .failed(.couldNotSend(nil))
        }
    }

    private func look(_ load: Ready, _ nearby: Observed<Nearby>, _ last: LastTarget?, _ scan: Scan) async throws -> ShareUiState {
        let first: Decision
        let decided = try await withTimeoutOrNil(timings.lookFor, on: clock) {
            try await nearby.first { decide($0, last) != .wait }
        }
        if let decided {
            first = decide(decided, last)
        } else {
            // Time is up, but a sighting that was heard is not given up on mid-read.
            _ = try await withTimeoutOrNil(timings.probe, on: clock) {
                try await nearby.first { decide($0, last) != .wait || $0.unread + $0.rereading == 0 }
            }
            first = decide(nearby.value, last)
        }
        if nearby.value.pcs.isEmpty { return .noPcNearby }
        let target: Pc
        if case .autoSend(let pc) = first, try await countdown(pc, nearby, last) {
            target = pc
        } else {
            dropKept()
            target = try await pick(nearby, last)
        }
        await scan.cancelAndJoin()
        return try await deliver(nearby.value.seen(target.key)!, load)
    }

    /// Runs `body` while `watch` scans, as Kotlin's coroutineScope does: a scan that fails
    /// cancels `body` and its error is thrown once `body` has unwound; when `body` ends, the
    /// scan is cancelled and waited for. `body` may stop the scan early through its `Scan`.
    private func whileScanning<T>(
        _ nearby: Observed<Nearby>,
        _ body: @escaping @MainActor (Scan) async throws -> T
    ) async throws -> T {
        let scanTask = Task { @MainActor in try await self.watch(nearby) }
        let out = Box<Result<T, Error>?>(nil)
        let bodyTask = Task { @MainActor in
            do { out.value = .success(try await body(Scan(scanTask))) } catch { out.value = .failure(error) }
        }
        let settled = Pending<Void>()
        let scanFailed = Box<Error?>(nil)
        Task { @MainActor in
            if case .failure(let error) = await scanTask.result, !(error is CancellationError) {
                scanFailed.value = error
                settled.finish(.success(()))
            }
        }
        Task { @MainActor in
            await bodyTask.value
            settled.finish(.success(()))
        }
        do {
            try await settled.value()
        } catch {
            scanTask.cancel()
            bodyTask.cancel()
            await bodyTask.value
            _ = await scanTask.result
            throw error
        }
        if let error = scanFailed.value {
            bodyTask.cancel()
            await bodyTask.value
            throw error
        }
        scanTask.cancel()
        _ = await scanTask.result
        return try out.value!.get()
    }

    /// Collects the scan and reads each new sighting, reads overlapping. A sighting counts as
    /// unread from the moment it is heard, so the rule sees a possible second PC at once.
    ///
    /// A sighting whose read failed is read again until `ShareTimings.lookFor` has passed: a
    /// first connect is often refused, and the PC is still there. A read that used its whole
    /// `ShareTimings.probe` ends after that point with the default timings, so it is not read
    /// again: the long budget is what lets a slow connect finish. Only the first read counts as
    /// unread. If the later ones did, one stale peer would hold the rule in Wait for good.
    ///
    /// A scan that dies once a PC is identified is not rethrown. The PCs on screen can still be
    /// sent to, unless the radio itself now has a problem to show.
    private func watch(_ nearby: Observed<Nearby>) async throws {
        let heard = Box(Set<String>())
        let rereads = Box(true)
        let children = Children()
        let clock = clock
        let timings = timings

        let read: @MainActor (any Sighting, @escaping (inout Nearby) -> Void) async throws -> Bool = { [unowned self] sighting, done in
            let link = try await self.open(sighting)
            if let link, heard.value.count == 1, self.kept == nil { self.kept = link } else { link?.close() }
            var now = nearby.value
            done(&now)
            now.pcs = now.pcs.with(link?.pc, sighting)
            nearby.value = now
            return link != nil
        }

        try await withTaskCancellationHandler {
            children.add {
                do { try await clock.sleep(timings.lookFor) } catch { return }
                rereads.value = false
            }
            do {
                for try await sighting in radio.scan() {
                    guard heard.value.insert(sighting.id).inserted else { continue }
                    nearby.value.unread += 1
                    children.add {
                        do {
                            var ok = try await read(sighting) { $0.unread -= 1 }
                            while !ok {
                                try await clock.sleep(timings.probeAgainAfter)
                                if !rereads.value { break }
                                nearby.value.rereading += 1
                                ok = try await read(sighting) { $0.rereading -= 1 }
                            }
                        } catch {
                            // Cancelled with the scan.
                        }
                    }
                }
            } catch let error as RadioError {
                if nearby.value.pcs.isEmpty || radio.problem() != nil {
                    children.cancelAll()
                    await children.join()
                    throw error
                }
            }
            if Task.isCancelled {
                children.cancelAll()
                await children.join()
                throw CancellationError()
            }
            await children.join()
        } onCancel: {
            Task { @MainActor in children.cancelAll() }
        }
    }

    /// Connects and reads the key, one retry inside the probe budget. Nil: not read this time.
    private func open(_ sighting: any Sighting) async throws -> (any PcLink)? {
        // Set inside the timed work so a link that opens just as the budget runs out is still
        // seen here and not leaked.
        let link = Box<(any PcLink)?>(nil)
        do {
            _ = try await withTimeoutOrNil(timings.probe, on: clock) {
                do {
                    link.value = try await sighting.open()
                } catch is RadioError {
                    link.value = try await sighting.open()
                }
            }
        } catch is RadioError {
            return nil
        } catch {
            link.value?.close()
            throw error
        }
        if Task.isCancelled {
            link.value?.close()
            throw CancellationError()
        }
        return link.value
    }

    private func dropKept() {
        kept?.close()
        kept = nil
    }

    /// The cancel window. True: send to `pc`. False: show the picker. It holds exactly as long
    /// as `decide` keeps answering autoSend for `pc`, so the rule is not restated here. A flip
    /// of what is sent starts the window over.
    private func countdown(_ pc: Pc, _ nearby: Observed<Nearby>, _ last: LastTarget?) async throws -> Bool {
        let changed = Pending<Void>()
        nearby.finish(changed, with: ()) { decide($0, last) != .autoSend(pc) }
        defer { changed.finish(.failure(CancellationError())) }
        var restarts = 0
        var ends: Window
        repeat {
            state = .countdown(pc: pc, window: timings.cancelWindow, restarts: restarts)
            restarts += 1
            let window = Pending<Window>()
            sendTaps.register(window, as: .send)
            changeTaps.register(window, as: .pick)
            flips.register(window, as: .again)
            changed.onDone { window.finish(.success(.pick)) }
            window.finish(after: timings.cancelWindow, with: .send, on: clock)
            ends = try await window.value()
        } while ends == .again
        return ends == .send
    }

    /// The picker. Rows keep arriving while it is up. Returns the PC the user sent to.
    private func pick(_ nearby: Observed<Nearby>, _ last: LastTarget?) async throws -> Pc {
        func picker(_ around: Nearby, _ tapped: PcKey?) -> ShareUiState {
            let asked = ask(around, last)
            let key = (tapped ?? asked.suggested).flatMap { k in asked.rows.contains { $0.pc.key == k } ? k : nil }
            return .pick(rows: asked.rows, chosen: key, stillLooking: around.unread > 0)
        }
        state = picker(nearby.value, chosen.value)
        let byRows = nearby.watch { [unowned self] in self.state = picker($0, self.chosen.value) }
        let byTap = chosen.watch { [unowned self] in self.state = picker(nearby.value, $0) }
        defer {
            nearby.unwatch(byRows)
            chosen.unwatch(byTap)
        }
        return try await sentTo()
    }

    private func sentTo() async throws -> Pc {
        while true {
            try await sendTaps.receive()
            guard case .pick(let rows, let chosen, _) = state else { continue }
            if let row = rows.first(where: { $0.pc.key == chosen }) { return row.pc }
        }
    }

    /// False when `write` took longer than `ShareTimings.write`. Such a write is not tried
    /// again: its frames may have arrived all the same, and a second try would show twice on the PC.
    /// Shows the code field and waits for it: the code, or nil for Cancel.
    private func askCode(_ pc: Pc) async -> String? {
        codesAsked += 1
        state = .code(pc, again: codesAsked > 1)
        // Nothing is on the air while the user types: Close may end it here.
        writing = false
        defer { writing = true }
        let typed: String?? = try? await codes.receive()
        guard let code = typed ?? nil, !leaving else { return nil }
        state = .sending(pc)
        return code
    }

    private func onAir(_ write: @escaping @MainActor () async throws -> Void) async throws -> Bool {
        try await withTimeoutOrNil(timings.write, on: clock, write) != nil
    }

    /// Writes the message and remembers the target, which happens nowhere else. A link
    /// encrypts to the key it read at open, and a reconnect is compared to the key on screen
    /// before anything is written, so the key shown is the key encrypted to.
    private func deliver(_ seen: Seen, _ load: Ready) async throws -> ShareUiState {
        let pc = seen.pc
        // Taken once, and the flip ends here: every frame and every retry carries this one cargo.
        let cargo = load.cargo
        load.other = nil
        card = ShareCard(preview: cargo.preview)
        state = .sending(pc)
        var link = kept
        kept = nil
        // Sealed for this one delivery. A later try seals again: its one-time key may then
        // go to another PC, and must not be the one this PC was told.
        var offer: FileOffer?
        defer {
            writing = false
            link?.close()
            offer?.close()
        }
        for _ in 0..<2 {
            if link == nil { link = try await open(seen.sighting) }
            guard let open = link else { continue }
            if open.pc.key != pc.key { return .failed(.keyChanged(chosen: pc, now: open.pc.key)) }
            // v3 only (`SPEC.md`): PAIRED to a paired PC, else ANON when its INFO takes
            // unpaired devices. A secret never goes ANON: unpaired, it goes with a pairing (§5.4).
            guard open.speaksV3 else { return .failed(.needsUpdate(pc)) }
            if !open.paired {
                if cargo.isSecret, !open.takesPairing { return .failed(.pairingOff(pc)) }
                if !cargo.isSecret, !open.takesUnpaired { return .failed(.pairFirst(pc)) }
            }
            do {
                switch cargo {
                case .text(let text):
                    writing = true
                    if !(try await onAir { try await open.send(text) }) { return .failed(.couldNotSend(pc)) }
                    lastPc.save(pc)
                    return .sent(pc)
                case .secret(let secret) where !open.paired:
                    // No onAir limit: the user types the code in the meantime.
                    writing = true
                    codesAsked = 0
                    // Never paired again on its own: a second pairing would ask the PC's user
                    // again, with a new code. A wrong code, a decline or a lost link end here,
                    // and Retry is the user's. Cancel is leaving: the code wait answers nil.
                    let sent: Bool
                    do {
                        sent = try await open.pairAndSend(secret) { [weak self] in await self?.askCode(pc) }
                    } catch {
                        return .failed(.couldNotSend(pc))
                    }
                    if !sent { return .failed(.couldNotSend(pc)) }
                    lastPc.save(pc)
                    return .sent(pc)
                case .secret(let secret):
                    writing = true
                    if !(try await onAir { try await open.secret(secret) }) { return .failed(.couldNotSend(pc)) }
                    lastPc.save(pc)
                    return .sent(pc)
                case .files(let files):
                    // One session, no signature, no sealed copy (`SPEC.md` §8).
                    let ready: FileOffer
                    if let offer {
                        ready = offer
                    } else {
                        ready = try await files.offerV3()
                        offer = ready
                    }
                    writing = true
                    let queued = Flag()
                    let from = from
                    let done: Bool
                    do {
                        done = try await onAir { queued.on = try await open.offerV3(ready, from: from) }
                    } catch {
                        // Not this offer again: a retry makes another, under a key of its own.
                        ready.close()
                        offer = nil
                        throw error
                    }
                    writing = false
                    if !done { return .failed(.couldNotSend(pc)) }
                    if !queued.on { return .failed(.needsUpdate(pc)) }
                    lastPc.save(pc)
                    ready.offeredTo(pc)
                    state = .offered(pc)
                    // The offer is with the PC's user now. Leaving must not take the files away.
                    if leaving {
                        offer = nil
                        return .offered(pc)
                    }
                    let fetched = await ready.fetched()
                    if Task.isCancelled {
                        if leaving { offer = nil }
                        throw CancellationError()
                    }
                    return fetched ? .sent(pc) : .failed(.notFetched(pc))
                }
            } catch let error as FilesError {
                return .failed(.cannotOffer(error.problem))
            } catch let error as KeyChangedError {
                return .failed(.keyChanged(chosen: pc, now: error.now))
            } catch let refused as PcRefusedError {
                return .failed(.refused(pc, tooLarge: refused.tooLarge))
            } catch is MaybeSentError {
                // It may have arrived: a second write could ask the PC's user twice.
                writing = false
                open.close()
                link = nil
                return .failed(.couldNotSend(pc))
            } catch is RadioError {
                writing = false
                open.close()
                link = nil
                // The user left during the write that just failed. Nothing goes out behind their back.
                if leaving { return .failed(.couldNotSend(pc)) }
            }
        }
        return .failed(.couldNotSend(pc))
    }
}

/// The scan of one lap, which the lap stops before it writes.
@MainActor
private struct Scan {
    let task: Task<Void, Error>

    init(_ task: Task<Void, Error>) {
        self.task = task
    }

    func cancelAndJoin() async {
        task.cancel()
        _ = await task.result
    }
}

/// One thing a link can write. Text and a secret are different types all the way down to
/// `PcLink`, so a secret has no path to the classical write. `preview` is drawn from the cargo
/// itself, so the card cannot say one kind while another goes out.
private enum Cargo {
    case text(ShareText)
    case secret(ShareSecret)
    case files(any SharedFiles)

    var preview: SharePreview {
        switch self {
        case .text(let text): return .of(text.body)
        case .secret(let secret): return .secret(chars: secretChars(secret.body))
        case .files(let files): return .files(names: files.names, bytes: files.bytes)
        }
    }

    var isSecret: Bool {
        if case .secret = self { return true }
        return false
    }

    var isFiles: Bool {
        if case .files = self { return true }
        return false
    }

}

/// `cargo` is what goes out. `other` is the same text in its other envelope while the user
/// may still flip to it, and nil for files, for text only one envelope takes, and from the
/// first write on.
private final class Ready {
    var cargo: Cargo
    var other: Cargo?

    init(cargo: Cargo, other: Cargo?) {
        self.cargo = cargo
        self.other = other
    }
}

/// What a session holds, parsed once.
private enum Load {
    case refused(ShareUiState.Why, SharePreview)
    case ready(Ready)

    /// A share that opens as `first`. When `first` is refused the share is, whatever `second` would take.
    static func of(_ first: Load, _ second: Load) -> Load {
        guard case .ready(let ready) = first else { return first }
        if case .ready(let other) = second { ready.other = other.cargo }
        return first
    }
}

private func classical(_ text: String?, _ from: String) -> Load {
    switch ShareText.parse(text, from: from) {
    case .success(let parsed): return .ready(Ready(cargo: .text(parsed), other: nil))
    case .failure(let problem): return .refused(.unsendable(problem), .of(text))
    }
}

private func secret(_ text: String?, _ from: String) -> Load {
    switch ShareSecret.parse(text, from: from) {
    case .success(let parsed): return .ready(Ready(cargo: .secret(parsed), other: nil))
    case .failure(let problem): return .refused(.unsendable(problem), .secret(chars: secretChars(text)))
    }
}

private enum Window {
    case send
    case pick
    case again
}

/// What the phone knows is around right now.
struct Nearby {
    /// Sightings not yet read. Each one might be a second PC.
    var unread: Int = 0
    /// Identified PCs, one per key, in arrival order. Two addresses with one key are one PC.
    var pcs: [Seen] = []
    /// Second and later reads in flight. The rule ignores them. Giving up waits for them.
    var rereading: Int = 0

    func seen(_ key: PcKey) -> Seen? {
        pcs.first { $0.pc.key == key }
    }
}

struct Seen {
    let pc: Pc
    let sighting: any Sighting
}

extension Array where Element == Seen {
    /// With `pc` heard through `sighting`. A PC already known keeps its place, and the
    /// stronger of its two sightings.
    func with(_ pc: Pc?, _ sighting: any Sighting) -> [Seen] {
        guard let pc else { return self }
        var out = self
        if let i = out.firstIndex(where: { $0.pc.key == pc.key }) {
            if out[i].sighting.rssi < sighting.rssi { out[i] = Seen(pc: pc, sighting: sighting) }
        } else {
            out.append(Seen(pc: pc, sighting: sighting))
        }
        return out
    }
}

enum Decision: Equatable {
    case wait
    case autoSend(Pc)
    case ask(Ask)
}

struct Ask: Equatable {
    let rows: [PcRow]
    let suggested: PcKey?
}

/// The product rule. Stricter than linux `plan()`: a PC that is not the last target is never
/// sent to without a tap. Only the key decides. The stored name never does.
///
///     nothing identified                              -> wait
///     one PC, it is the last target, nothing unread   -> autoSend
///     one PC, it is the last target, something unread -> wait
///     otherwise                                       -> ask
///
/// Two or more PCs in range always ask, with the last target as the chosen row.
///
/// The third row exists because stale peers often answer the scan. Asking at once would put
/// up the picker for good whenever a ghost is heard before the target is read. Waiting costs
/// at most one probe budget, and during a countdown the same row ends the auto-send.
func decide(_ nearby: Nearby, _ last: LastTarget?) -> Decision {
    if nearby.pcs.isEmpty { return .wait }
    if nearby.pcs.count == 1, let only = nearby.pcs.first, only.pc.key == last?.key {
        return nearby.unread == 0 ? .autoSend(only.pc) : .wait
    }
    return .ask(ask(nearby, last))
}

/// The picker's rows and default. A row is pre-chosen only when it is the last target, or when
/// it is the lone row and no last target is stored. With a last target stored, any other PC
/// costs a deliberate tap on its row, so a PC posing under the familiar name is one tap further
/// away than the real one ever was.
func ask(_ nearby: Nearby, _ last: LastTarget?) -> Ask {
    let rows = nearby.pcs.enumerated()
        .sorted { a, b in
            let aLast = a.element.pc.key == last?.key
            let bLast = b.element.pc.key == last?.key
            if aLast != bLast { return aLast }
            if a.element.sighting.rssi != b.element.sighting.rssi { return a.element.sighting.rssi > b.element.sighting.rssi }
            return a.offset < b.offset
        }
        .map { PcRow(pc: $0.element.pc, mark: mark($0.element.pc, last), bars: signalBars($0.element.sighting.rssi)) }
    let suggested = rows.first { $0.mark == .lastUsed } ?? (last == nil && rows.count == 1 ? rows[0] : nil)
    return Ask(rows: rows, suggested: suggested?.pc.key)
}

private func mark(_ pc: Pc, _ last: LastTarget?) -> PcRow.Mark? {
    if pc.key == last?.key { return .lastUsed }
    if let name = last?.name, pc.name == name { return .differentKey }
    return nil
}

/// Picker bars, 1...3, for a sighting's strength.
public func signalBars(_ rssi: Int) -> Int {
    if rssi >= -60 { return 3 }
    if rssi >= -75 { return 2 }
    return 1
}

/// A Bool a main-actor write sets.
@MainActor
private final class Flag {
    var on = false
}
