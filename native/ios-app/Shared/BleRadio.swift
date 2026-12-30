import CoreBluetooth
import CryptoKit
import Foundation
import os
import BledropBLE
import BledropProtocol
import BledropShare
import BledropV3

/// `Radio` over `BledropCentral`, as Android's `BleRadio` is over `BledropSender`.
final class BleRadio: NSObject, Radio, CBCentralManagerDelegate {
    let central = BledropCentral()
    private let from: String
    /// Only for the power and permission state: `problem()` must answer at once.
    private var watch: CBCentralManager?
    private var state: CBManagerState = .unknown

    init(from: String) {
        self.from = from
        super.init()
        watchIfAsked()
    }

    /// A central manager asks for Bluetooth the moment it exists. Not yet asked, the sheet
    /// shows Allow first, as Android does, and only its tap asks.
    private func watchIfAsked() {
        guard watch == nil, CBManager.authorization != .notDetermined else { return }
        watch = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        state = central.state
    }

    /// Once Bluetooth is allowed: the power state known, so `problem()` can say Bluetooth is off
    /// rather than let a scan fail. A new manager learns it a moment after it is made.
    @MainActor
    func ready() async {
        watchIfAsked()
        for _ in 0..<20 where state == .unknown && watch != nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // Permission first, as on Android: not yet asked shows Allow before any scan.
    func problem() -> RadioProblem? {
        switch CBManager.authorization {
        case .notDetermined: return .permissionMissing
        case .denied, .restricted: return .permissionRefused
        default: watchIfAsked()
        }
        switch state {
        case .poweredOff: return .bluetoothOff
        case .unauthorized: return .permissionRefused
        default: return nil
        }
    }

    func scan() -> AsyncThrowingStream<any Sighting, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let stream = try await central.scan()
                    for await found in stream {
                        if Task.isCancelled { break }
                        continuation.yield(BleSighting(radio: self, peripheral: found.peripheral, rssi: found.rssi))
                    }
                    // The stream ends early only when Bluetooth goes away under it.
                    if Task.isCancelled { continuation.finish() } else {
                        continuation.finish(throwing: RadioError(message: "Bluetooth stopped"))
                    }
                } catch {
                    if case BLEError.unavailable(let s) = error { await MainActor.run { self.state = s } }
                    continuation.finish(throwing: RadioError(message: "\(error)"))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One advertisement source. Opening it connects and reads the name and INFO.
    final class BleSighting: Sighting {
        private let radio: BleRadio
        let peripheral: CBPeripheral
        let rssi: Int

        init(radio: BleRadio, peripheral: CBPeripheral, rssi: Int) {
            self.radio = radio
            self.peripheral = peripheral
            self.rssi = rssi
        }

        var id: String { peripheral.identifier.uuidString }

        /// Gives up at once when its task is cancelled, as the session needs when a read runs
        /// past its budget. A link that opens after that is closed, never leaked.
        func open() async throws -> any PcLink {
            try await untilCancelled({ try await self.openNow() }, late: { $0.close() })
        }

        private func openNow() async throws -> any PcLink {
            if let direct = direct() { return direct }
            return try await openGatt()
        }

        /// A paired receiver this phone has reached before opens with no connection: its send
        /// goes straight over L2CAP or TCP (`DirectLink`).
        private func direct() -> (any PcLink)? {
            #if DEBUG
                if UserDefaults.standard.bool(forKey: "share_anon") { return nil }
            #endif
            // By where it was paired or last reached, or else by the `device_id` last read here:
            // iOS may hear one desktop under two identifiers, and the record keeps one.
            let known = KnownPcs.shared.entry(for: peripheral.identifier)
            guard let pairs = V3Store.pairs,
                  let deviceId = V3Known.at(peripheral.identifier)?.deviceId ?? known?.deviceId,
                  let pair = pairs.get(deviceId),
                  let seen = V3Known.get(deviceId),
                  let info = try? V3Info(seen.info),
                  let key = PcKey.parseHex(deviceId)
            else { return nil }
            let name = known?.deviceId == deviceId ? known!.name : pcName(pair.name)
            trace("paired v3 receiver: shown without connecting")
            return DirectLink(radio: radio, pc: Pc(name: name, key: key), peripheral: peripheral, info: info, pair: pair, sighting: self)
        }

        /// Connects and reads the name and INFO. A receiver with no INFO needs a newer Sidepass:
        /// it opens as one that `speaksV3` not, named by this phone's identifier for it.
        func openGatt() async throws -> BleLink {
            let central = radio.central
            let link: CentralLink
            do {
                link = try await central.connect(peripheral)
            } catch {
                throw RadioError(message: "\(error)")
            }
            do {
                let name = pcName(String(decoding: try await link.read(GATT.name), as: UTF8.self))
                guard link.has(V3GATT.info) else {
                    let key = PcKey.parse(withUnsafeBytes(of: peripheral.identifier.uuid) { Data($0) })!
                    return BleLink(radio: radio, pc: Pc(name: name, key: key), link: link, peripheral: peripheral, v3: nil)
                }
                let info: V3Info
                do {
                    info = try V3Info(try await link.read(V3GATT.info))
                } catch {
                    throw RadioError(message: "INFO: \(error)")
                }
                guard let key = PcKey.parseHex(info.deviceId) else { throw RadioError(message: "not a Sidepass receiver") }
                KnownPcs.shared.remember(peripheral.identifier, deviceId: info.deviceId, name: name)
                let pair = radio.pair(for: info, at: peripheral)
                return BleLink(
                    radio: radio, pc: Pc(name: name, key: key), link: link, peripheral: peripheral, v3: (info, pair)
                )
            } catch {
                central.disconnect(link)
                if error is RadioError { throw error }
                throw RadioError(message: "\(error)")
            }
        }
    }

    /// The pair when this phone is paired with the receiver whose INFO this is, remembered for
    /// the direct path next time.
    fileprivate func pair(for info: V3Info, at peripheral: CBPeripheral) -> V3Pair? {
        #if DEBUG
            // Bench: `-share_anon YES` sends as if unpaired, to try ANON with paired devices.
            if UserDefaults.standard.bool(forKey: "share_anon") { return nil }
        #endif
        guard let pair = V3Store.pairs?.get(info.deviceId) else { return nil }
        V3Known.remember(info.deviceId, peripheral: peripheral.identifier, info: info.raw, fingerprint: String(info.deviceId.prefix(8)))
        return pair
    }

    /// A paired v3 receiver, opened with no connection: a link, text, secret or files go over a
    /// channel that is the first connection, as the Mac's and Android's direct sends do. When
    /// that channel will not open, nothing was sent and the share reads the PC over GATT.
    final class DirectLink: PcLink {
        private let radio: BleRadio
        let pc: Pc
        private let peripheral: CBPeripheral
        private let info: V3Info
        private let pair: V3Pair
        private let sighting: BleSighting
        private var gatt: BleLink?

        init(radio: BleRadio, pc: Pc, peripheral: CBPeripheral, info: V3Info, pair: V3Pair, sighting: BleSighting) {
            self.radio = radio
            self.pc = pc
            self.peripheral = peripheral
            self.info = info
            self.pair = pair
            self.sighting = sighting
        }

        /// The GATT link, opened on first need. Only to the `device_id` the sheet showed.
        private func overGatt() async throws -> BleLink {
            if let gatt { return gatt }
            let opened: BleLink
            do {
                opened = try await sighting.openGatt()
            } catch let error as RadioError {
                throw error
            } catch {
                throw RadioError(message: "\(error)")
            }
            guard opened.pc.key == pc.key else {
                opened.close()
                throw KeyChangedError(now: opened.pc.key)
            }
            gatt = opened
            return opened
        }

        /// True when sent; false, with nothing sent, when the channel did not open.
        private func direct(_ t: String, body: String, from: String) async throws -> Bool {
            let (info, pair) = (info, pair)
            return try await direct(kind: t == "secret" ? "-secret" : "") { ch in
                try await sendV3(ch, info: info, pair: pair, t: t, from: from, body: body)
                return nil
            }
        }

        /// Runs `session` on a v3 channel that is the first connection. True when it ran;
        /// false, with nothing sent, when the channel did not open or it threw `V3NotSent`.
        private func direct(kind: String, _ session: @escaping @Sendable (V3Channel) async throws -> V3Hold?) async throws -> Bool {
            let t0 = Date()
            let (central, peripheral, info, pair) = (radio.central, peripheral, info, pair)
            // On the receiver's network, straight over TCP: a paired send needs no token, and no
            // Bluetooth at all (SPEC.md §4.1).
            trace("v3-direct\(kind): start, lan=\(info.lan.map { "\($0.addrs):\($0.port)" } ?? "none") lanFailed=\(V3Known.lanFailed(pair.deviceId))")
            // A kept address that did not answer last time is skipped until INFO is read again.
            let lanCh = info.lan != nil && !V3Known.lanFailed(pair.deviceId) ? await v3OverLan(info, token: false) : nil
            if info.lan != nil, lanCh == nil, !V3Known.lanFailed(pair.deviceId) {
                V3Known.markLanFailed(pair.deviceId)
                trace("v3-direct: the kept local address did not answer; Bluetooth until INFO is read again")
            }
            if let ch = lanCh {
                do {
                    let s0 = Date()
                    if let hold = try await session(ch) {
                        holdOpen(ch, hold) {}
                    } else {
                        ch.close()
                    }
                    trace("v3-direct\(kind) over \(ch.carrier) session_ms=\(msSince(s0)) total_ms=\(msSince(t0))")
                    sendLog.notice("bledrop timing kind=v3-direct\(kind, privacy: .public) carrier=lan session_ms=\(msSince(s0), privacy: .public) total_ms=\(msSince(t0), privacy: .public) outcome=queued")
                    return true
                } catch let unsent as V3NotSent {
                    ch.close()
                    trace("v3-direct over \(ch.carrier) not sent (\(unsent.why)); over Bluetooth")
                }
            }
            // Once a day, a receiver kept with no local network is asked again (§4.1).
            let refresh = V3Known.lanCheckDue(pair.deviceId, info: info)
            do {
                try await untilCancelled({
                    try await overRadio {
                        let link: CentralLink
                        do {
                            link = try await within(refresh ? 6 : 3) { try await central.connect(peripheral, discover: refresh) }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw V3NotSent(why: "connect: \(error)")
                        }
                        var held = false
                        defer { if !held { central.disconnect(link) } }
                        let connectMs = msSince(t0)
                        let channel: CBL2CAPChannel
                        do {
                            channel = try await within(3) { try await link.openChannel(psm: info.psm) }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw V3NotSent.channel(error)
                        }
                        let ch = V3Channel(channel)
                        defer { if !held { ch.close() } }
                        let s0 = Date()
                        if let hold = try await session(ch) {
                            held = true
                            holdOpen(ch, hold) { central.disconnect(link) }
                        }
                        trace("v3-direct\(kind) connect_ms=\(connectMs) session_ms=\(msSince(s0)) total_ms=\(msSince(t0))")
                        if refresh {
                            V3Known.refresh(pair.deviceId, peripheral: peripheral.identifier, raw: try? await link.read(V3GATT.info))
                            trace("v3-direct: INFO read again; local network \(V3Known.get(pair.deviceId).flatMap { try? V3Info($0.info) }?.lan != nil ? "offered" : "not offered")")
                        }
                        sendLog.notice("bledrop timing kind=v3-direct\(kind, privacy: .public) connect_ms=\(connectMs, privacy: .public) session_ms=\(msSince(s0), privacy: .public) total_ms=\(msSince(t0), privacy: .public) outcome=queued")
                    }
                }, late: { _ in })
                return true
            } catch is CancellationError {
                radio.central.disconnect(peripheral: peripheral)
                throw CancellationError()
            } catch let unsent as V3NotSent {
                radio.central.disconnect(peripheral: peripheral)
                // Past the connect, a channel that will not open says the kept INFO is out of
                // date: the receiver has a new PSM each time it starts. It is read afresh over
                // GATT, now and on later sends, as the Mac's sends do.
                if unsent.isChannel { V3Known.forget(pair.deviceId) }
                trace("v3-direct failed after \(msSince(t0)) ms (\(unsent.why)); over GATT")
                sendLog.notice("v3 direct failed after \(msSince(t0), privacy: .public) ms (\(unsent.why, privacy: .public)); over GATT")
                return false
            }
        }

        func send(_ text: ShareText) async throws {
            if try await direct("auto", body: text.body, from: text.from) { return }
            try await overGatt().send(text)
        }

        func secret(_ secret: ShareSecret) async throws {
            if try await direct("secret", body: secret.body, from: secret.from) { return }
            try await overGatt().secret(secret)
        }

        func offerV3(_ files: FileOffer, from: String) async throws -> Bool {
            let (info, pair) = (info, pair)
            do {
                if try await direct(kind: "-files", { ch in try await offerV3Files(ch, info: info, pair: pair, name: pair.name, from: from, files: files) }) {
                    return true
                }
            } catch is V3Unsupported {
                return false
            }
            return try await overGatt().offerV3(files, from: from)
        }

        func pairAndSend(_ secret: ShareSecret, askCode: @escaping @Sendable () async -> String?) async throws -> Bool {
            false
        }

        func close() {
            gatt?.close()
        }

        var speaksV3: Bool { true }
        var paired: Bool { true }
        var takesUnpaired: Bool { info.takesUnpaired }
        var takesPairing: Bool { info.takesPairing }
    }

    /// A PC read over GATT. Every send goes to the `device_id` the sheet showed: PAIRED when
    /// this phone is paired with it, else ANON, or a secret with a pairing.
    final class BleLink: PcLink {
        private let radio: BleRadio
        let pc: Pc
        /// The connection the name and INFO were read on.
        private let link: CentralLink
        private let peripheral: CBPeripheral
        /// INFO, and the pair when this phone is paired with `pc`. Nil for a PC with no v3.
        private var v3: (info: V3Info, pair: V3Pair?)?

        init(radio: BleRadio, pc: Pc, link: CentralLink, peripheral: CBPeripheral, v3: (info: V3Info, pair: V3Pair?)?) {
            self.radio = radio
            self.pc = pc
            self.link = link
            self.peripheral = peripheral
            self.v3 = v3
        }

        var speaksV3: Bool { v3 != nil }
        var paired: Bool { v3?.pair != nil }
        var takesUnpaired: Bool { v3?.info.takesUnpaired ?? false }
        var takesPairing: Bool { v3?.info.takesPairing ?? false }

        /// PAIRED when paired, else ANON: the session sends only what the PC takes.
        private func overV3(_ t: String, body: String, from: String) async throws {
            let name = pc.name
            try await overV3(kind: t == "secret" ? "-secret" : "") { ch, v3 in
                try await sendV3(ch, info: v3.info, pair: v3.pair, name: name, t: t, from: from, body: body)
                return nil
            }
        }

        /// Runs `session` on a v3 channel: over the local network with this read's token first,
        /// else the CoC. Throws `RadioError`, with nothing sent, when no channel opened.
        private func overV3(kind: String, _ session: @escaping @Sendable (V3Channel, (info: V3Info, pair: V3Pair?)) async throws -> V3Hold?) async throws {
            guard let v3 else { throw RadioError(message: "\(pc.name) has no v3") }
            let mode = v3.pair == nil ? "v3-anon" : "v3-paired"
            let t0 = Date()
            let link = link
            do {
                try await onAir {
                    // INFO was read on this link, with a token: the local network first (§4.1).
                    // Nothing sent there (refused, closed, someone else at that address) goes on
                    // over the CoC.
                    // A token that ran out (a retry, a slow code) is refused not_nearby: INFO
                    // read again carries a new one, tried once (§4.1).
                    var v3 = v3
                    var tries = 0
                    while let lan = await v3OverLan(v3.info, token: true) {
                        tries += 1
                        do {
                            if let hold = try await session(lan, v3) {
                                holdOpen(lan, hold) {}
                            } else {
                                lan.close()
                            }
                            trace("\(mode) over \(lan.carrier)")
                            return
                        } catch let unsent as V3NotSent {
                            lan.close()
                            trace("\(mode) over \(lan.carrier) not sent (\(unsent.why))")
                            guard unsent.isNotNearby, tries < 2, let fresh = await self.infoAgain() else { break }
                            v3 = (fresh, v3.pair)
                            self.v3 = v3
                        }
                    }
                    let ch: V3Channel
                    do {
                        let channel: CBL2CAPChannel
                        do {
                            channel = try await within(3) { try await link.openChannel(psm: v3.info.psm) }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw V3NotSent(why: "channel: \(error)")
                        }
                        ch = V3Channel(channel)
                    }
                    // The link stays until this PcLink closes; the hold keeps only the channel.
                    if let hold = try await session(ch, v3) {
                        holdOpen(ch, hold) {}
                    } else {
                        ch.close()
                    }
                }
            } catch let unsent as V3NotSent {
                trace("\(mode) not sent (\(unsent.why))")
                sendLog.notice("v3 not sent (\(unsent.why, privacy: .public))")
                throw RadioError(message: "not sent: \(unsent.why)")
            }
            trace("\(mode)\(kind) total_ms=\(msSince(t0))")
            sendLog.notice("bledrop timing kind=\(mode, privacy: .public)\(kind, privacy: .public) total_ms=\(msSince(t0), privacy: .public) outcome=queued")
        }

        /// INFO read again on this link, for a new token; nil when it will not read.
        private func infoAgain() async -> V3Info? {
            try? V3Info(try await within(3) { [link] in try await link.read(V3GATT.info) })
        }

        func send(_ text: ShareText) async throws {
            try await overV3("auto", body: text.body, from: text.from)
        }

        /// PAIRED only: the session pairs first (`pairAndSend`) for an unpaired PC.
        func secret(_ secret: ShareSecret) async throws {
            guard paired else { throw RadioError(message: "a secret goes PAIRED only") }
            try await overV3("secret", body: secret.body, from: secret.from)
        }

        func offerV3(_ files: FileOffer, from: String) async throws -> Bool {
            let name = pc.name
            // Unpaired files go ANON (`SPEC.md` §8.1): unauthenticated, as a link is;
            // what must be private goes through pairing.
            do {
                try await overV3(kind: "-files") { ch, v3 in
                    try await offerV3Files(ch, info: v3.info, pair: v3.pair, name: name, from: from, files: files)
                }
                return true
            } catch is V3Unsupported {
                return false
            }
        }

        func close() {
            radio.central.disconnect(link)
        }

        /// Pairs and sends the secret in PAIR_FIN (`SPEC.md` §6): over the local
        /// network with this read's token first, else the CoC; a link cut while the code is
        /// typed resumes on a new one (§6.1). The pair is kept, as one made in the app is.
        func pairAndSend(_ secret: ShareSecret, askCode: @escaping @Sendable () async -> String?) async throws -> Bool {
            guard let v3, v3.pair == nil, let pairs = V3Store.pairs else { return false }
            let link = link
            let info = v3.info
            let (central, peripheral, name) = (radio.central, peripheral, pc.name)
            let reopener = V3Reopener(central: central, peripheral: peripheral, psm: info.psm, info: info)
            defer { reopener.close() }
            let channels: [() throws -> V3Channel] = [
                { guard let lan = V3Channel.overLan(info, token: true) else { throw V3Error("not on its network") }; return lan },
                { try blockingAwait(timeout: 10) { V3Channel(try await link.openChannel(psm: info.psm)) } },
            ]
            let (from, body, myId) = (secret.from, secret.body, pairs.deviceId)
            let t0 = Date()
            let psk = try await offMain {
                try V3Sender.pair(firstOf: channels, info: info, from: from, myId: myId, first: body, reopen: reopener.open) {
                    // The user's time: up to the code's own life on the PC.
                    (try? blockingAwait(timeout: 180) { await askCode() }) ?? nil
                }
            }
            try pairs.put(V3Pair(deviceId: info.deviceId, name: name, psk: psk, created: UInt64(Date().timeIntervalSince1970)))
            V3Known.remember(info.deviceId, peripheral: peripheral.identifier, info: info.raw, fingerprint: String(info.deviceId.prefix(8)))
            self.v3 = (info, pairs.get(info.deviceId))
            trace("v3-pair-secret total_ms=\(msSince(t0))")
            sendLog.notice("bledrop timing kind=v3-pair-secret total_ms=\(msSince(t0), privacy: .public) outcome=paired")
            return true
        }

        /// A write ends the moment the session cancels it (Cancel, or the write timeout), as
        /// Android's does: the link is dropped so the Bluetooth work under it stops too.
        private func onAir(_ work: @escaping () async throws -> Void) async throws {
            do {
                try await untilCancelled({ try await overRadio(work) }, late: { _ in })
            } catch is CancellationError {
                radio.central.disconnect(peripheral: peripheral)
                throw CancellationError()
            }
        }
    }
}

/// Runs `work` and returns its result, or throws `CancellationError` as soon as the caller is
/// cancelled, whichever is first. CoreBluetooth waits out its own timeouts, so the work itself
/// may finish later: its result then goes to `late`.
func untilCancelled<T>(_ work: @escaping () async throws -> T, late: @escaping (T) -> Void) async throws -> T {
    // nil means the caller was cancelled first.
    let outcome = Outcome<Result<T, Error>?>()
    Task {
        let result: Result<T, Error>
        do { result = .success(try await work()) } catch { result = .failure(error) }
        // Too late: nobody is waiting for it, so hand it to `late`.
        if !outcome.complete(result), case .success(let value) = result { late(value) }
    }
    let result = await withTaskCancellationHandler {
        await outcome.wait()
    } onCancel: {
        outcome.complete(nil)
    }
    guard let result else { throw CancellationError() }
    return try result.get()
}

/// CoreBluetooth and the library throw more kinds than the sheet tells apart. Every one of
/// them is a failed attempt, except what the session tells apart itself.
private func overRadio(_ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch is CancellationError {
        throw CancellationError()
    } catch let error as RadioError {
        throw error
    } catch let error as MaybeSentError {
        throw error
    } catch let error as PcRefusedError {
        throw error
    } catch let error as KeyChangedError {
        throw error
    } catch let error as V3NotSent {
        throw error
    } catch let error as V3Unsupported {
        throw error
    } catch {
        throw RadioError(message: "\(error)")
    }
}

/// What runs on a v3 channel after `queued`, blocking, before it closes: a files offer's
/// hold (`SPEC.md` §8.6).
typealias V3Hold = @Sendable (V3Channel) -> Void

/// Runs `hold` on its own thread, then closes the channel and runs `after`.
private func holdOpen(_ ch: V3Channel, _ hold: @escaping V3Hold, after: @escaping @Sendable () -> Void) {
    Thread {
        hold(ch)
        ch.close()
        after()
    }.start()
}

/// Nothing went out: the connect, the channel or HELLO failed, so another way may still send it.
struct V3NotSent: Error {
    let why: String

    /// REFUSE not_nearby over TCP: the token ran out or was spent. INFO read again carries a new one.
    static let notNearby = V3NotSent(why: "not nearby: the token ran out")
    var isNotNearby: Bool { why == Self.notNearby.why }

    /// The L2CAP channel did not open, past the connect: most often a PSM kept from before the
    /// receiver last started.
    static func channel(_ error: Error) -> V3NotSent { V3NotSent(why: "channel: \(error)") }
    var isChannel: Bool { why.hasPrefix("channel: ") }
}

/// The PC answered a files offer `unsupported`: it takes no files.
struct V3Unsupported: Error {}

/// Offers files served for v3. Queued returns; `unsupported` is `V3Unsupported`, and any
/// other answer is the PC's refusal.
private func offerV3Files(_ ch: V3Channel, info: V3Info, pair: V3Pair?, name: String, from: String, files: FileOffer) async throws -> V3Hold? {
    guard let arm = files.arm else { throw RadioError(message: "files not served for v3") }
    let at = files.at.compactMap { $0.via == "l2cap" ? v3AtL2CAP : $0.url }
    let status: String
    do {
        status = try await offMain {
            try V3Sender.offerFiles(ch, info: info, from: from, items: files.items, at: at, psk: pair?.psk, arm: arm)
        }
    } catch let unsent as V3Unsent {
        throw V3NotSent(why: "\(unsent)")
    } catch {
        throw MaybeSentError("\(name) may not have it: \(error)")
    }
    switch status {
    case "queued":
        // After queued the CoC stays open for a fetch over it (`SPEC.md` §8.6).
        guard let coc = files.coc, at.contains(v3AtL2CAP) else { return nil }
        return { ch in
            var claimed = false
            let held = V3Sender.holdFiles(ch, hold: 90) {
                let pieces = coc.claim()
                claimed = pieces != nil
                return pieces
            }
            if claimed { coc.ended(held.whole) }
            trace("v3 files CoC: \(held.how)")
            sendLog.notice("v3 files CoC: \(held.how, privacy: .public)")
        }
    case "unsupported": throw V3Unsupported()
    case "not_nearby": throw V3NotSent.notNearby
    // Offering again would only be refused again.
    case "too_large": throw PcRefusedError(tooLarge: true)
    case "busy": throw PcRefusedError(tooLarge: false)
    default: throw MaybeSentError("\(name) answered \(status)")
    }
}

/// MSG on an open v3 channel, then its ACK: PAIRED with `pair`, else ANON (`SPEC.md`
/// §5). Throws `V3NotSent` before MSG was written, `MaybeSentError` after it (the PC may have
/// it), and `RadioError` when the PC refused. `name` is the PC's, for errors.
private func sendV3(_ ch: V3Channel, info: V3Info, pair: V3Pair?, name: String? = nil, t: String, from: String, body: String) async throws {
    let name = name ?? pair?.name ?? "the PC"
    let status: String
    do {
        status = try await offMain { try V3Sender.send(ch, info: info, t: t, from: from, body: body, psk: pair?.psk) }
    } catch let unsent as V3Unsent {
        throw V3NotSent(why: "\(unsent)")
    } catch {
        throw MaybeSentError("\(name) may not have it: \(error)")
    }
    // Over TCP whose token ran out: the receiver took nothing, the CoC may (§4.1).
    if status == "not_nearby" { throw V3NotSent.notNearby }
    guard status == "queued" else { throw RadioError(message: "\(name) answered \(status)") }
}

/// `body`, or `BLEError.timeout` after `seconds`, whichever is first. A connect or channel
/// that will not open is given up on, as Android's watchdog does, so the share can go another
/// way. CoreBluetooth's waits do not end on cancellation, so the work is left to finish on its
/// own: the caller drops the peripheral's link, which ends it.
private func within<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let outcome = Outcome<Result<T, Error>>()
    let work = Task {
        do { outcome.complete(.success(try await body())) } catch { outcome.complete(.failure(error)) }
    }
    let timer = Task {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        outcome.complete(.failure(BLEError.timeout))
    }
    let result = await withTaskCancellationHandler {
        await outcome.wait()
    } onCancel: {
        outcome.complete(.failure(CancellationError()))
    }
    timer.cancel()
    work.cancel()
    return try result.get()
}
