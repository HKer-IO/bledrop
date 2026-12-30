import AppKit
import BledropBLE
import BledropProtocol
import BledropV3
import CoreBluetooth
import os.log

private let log = Logger(subsystem: "org.bledrop.Bledrop", category: "send")

enum SendError: Error {
    case noReceivers
    case unreachable
    case emptyFiles
    /// More than one offer holds (`SPEC.md` §8.1).
    case tooManyFiles
    /// The names do not fit one offer.
    case offerTooLong
    /// The receiver began the download, but it broke off or stood still.
    case fetchBroke
}

/// Send lives in the process that owns the radio, not an external central
/// (docs/desktop.md, "Sending from a desktop").
@MainActor
final class SendController {
    private static let lastTargetKey = "lastSendTarget"
    private static let lastPeripheralKey = "lastSendPeripheral"
    /// The most items one offer holds (`SPEC.md` §8.1).
    private static let maxItems = 256
    /// How long an offered transfer waits for the receiver to start fetching it.
    private static let acceptWindow: Duration = .seconds(90)

    private struct Option {
        let receiver: DiscoveredReceiver
        let info: ReceiverInfo
    }

    /// Where a send from the menu goes.
    enum SendTo: Equatable {
        /// A paired receiver picked from the list, by device id: straight to where it was last
        /// reached, else a scan for it alone, with no second question.
        case paired(String)
        /// Others Nearby…, or nothing paired yet: scan, then ask which.
        case nearby
    }

    private let receive: ReceiveController
    private let prompter: NotificationPrompter
    private let central = BledropCentral()
    private var nearby: [UUID: DiscoveredReceiver] = [:]
    private let v3Pairs = V3Pairs(dir: IdentityStore.configDirectory)
    private static let v3LastKey = "v3LastDevice"
    /// Benches only (`BLEDROP_BENCH=1`): sends and pairings asked for by a distributed
    /// notification, the code typed by another.
    private let benchCode = BenchCode()

    /// The one send in flight. Cancelling it ends the scan or the wait and stops the server.
    private var task: Task<Void, Never>?

    /// Menu header while a send runs.
    private(set) var activity: String? {
        didSet { onChange?() }
    }

    var onChange: (() -> Void)?

    init(receive: ReceiveController, prompter: NotificationPrompter) {
        self.receive = receive
        self.prompter = prompter
        if ProcessInfo.processInfo.environment["BLEDROP_BENCH"] == "1" { listenForBench() }
    }

    func pairWithDevice() { start { await self.pair(askCode: Self.askCodeOnMain) } }

    /// The clipboard as text, or as a secret when a password manager marked it concealed: a
    /// marked clip is never sent as plain text (`SPEC.md` §7). Something secret copied from
    /// elsewhere goes by Send Clipboard as Secret, the ⌥ alternate.
    func sendClipboard() {
        if Self.markedSecret(NSPasteboard.general) {
            fputs("bledrop: clipboard is marked concealed; sending it as a secret\n", stderr)
            start(sendSecret)
        } else {
            start(sendText)
        }
    }

    /// Whether `pasteboard` holds a clip marked concealed (nspasteboard.org), as 1Password,
    /// Bitwarden and other password managers mark what they copy. Reads only the types.
    nonisolated static func markedSecret(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(NotificationPrompter.concealed) ?? false
    }

    /// Pairings, oldest first, for the menu.
    var pairings: [(id: String, name: String, autoFiles: Bool)] { v3Pairs.all().map { ($0.deviceId, $0.name, $0.autoFiles) } }

    /// Files from this pair saved with no prompt, or asked about again (SPEC.md §8.5).
    func setAutoFiles(_ id: String, _ on: Bool) {
        do {
            try v3Pairs.setAutoFiles(id, on)
        } catch {
            prompter.tell("Not changed", (error as? V3Error)?.description ?? "\(error)")
            return
        }
        onChange?()
    }

    func unpair(_ id: String) {
        guard let pair = v3Pairs.get(id) else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(pair.name)?"
        alert.informativeText = "Sends between you stop being trusted until you pair again."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runOnPointerScreen() == .alertFirstButtonReturn else { return }
        do {
            try v3Pairs.remove(id)
        } catch {
            prompter.tell("Not removed", (error as? V3Error)?.description ?? "\(error)")
            return
        }
        if UserDefaults.standard.string(forKey: Self.v3LastKey) == id { UserDefaults.standard.removeObject(forKey: Self.v3LastKey) }
        onChange?()
    }

    /// A link or text from the clipboard over v3: PAIRED to a paired receiver, direct first;
    /// ANON to any other that takes it.
    private func sendText() async {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            prompter.tell("Clipboard has no text", "Copy a link or some text, then try again.")
            return
        }
        guard let to = askTarget(preview: text, title: "Send to") else { return }
        do {
            guard let info = try await receive.pausingAdvertising({
                if case .paired(let id) = to, let sent = try await v3Direct(to: id, t: "auto", body: text) { return sent }
                return try await deliver(preview: text, title: "Send to", to: to) { peripheral, _ in
                    try await self.v3Send(peripheral, t: "auto", body: text)
                }
            }) else { return }
            fputs("bledrop: sent clipboard to \(info.name) id \(info.fingerprint)\n", stderr)
            prompter.tell("Sent to \(info.name)", (text.count > 80 ? String(text.prefix(79)) + "…" : text))
        } catch {
            fputs("bledrop: send clipboard failed: \(error)\n", stderr)
            if !Task.isCancelled { prompter.tell("Send failed", reason(error)) }
        }
    }

    var isBusy: Bool { task != nil }

    func sendClipboardAsSecret() { start(sendSecret) }

    func sendFiles() { start(pickAndSendFiles) }

    func cancel() { task?.cancel() }

    private func start(_ send: @escaping () async -> Void) {
        // One send or pairing at a time. A files send runs until the receiver fetches or the
        // hold ends, so a bench request posted then was dropped with no word: say so.
        guard task == nil else {
            fputs("bledrop: a send or pairing is still running; this one is not started\n", stderr)
            return
        }
        task = Task {
            await send()
            task = nil
            activity = nil
        }
        onChange?()
    }

    private func sendSecret() async {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            prompter.tell("Clipboard has no text", "Copy a secret, then try again.")
            return
        }
        do {
            try checkSecretFields(from: receive.receiverName, secret: text)
        } catch {
            prompter.tell("Can't send secret", reason(error))
            return
        }
        let preview = "(secret, \(text.unicodeScalars.count) characters)"
        guard let to = askTarget(preview: preview, title: "Send secret to") else { return }
        do {
            guard let info = try await receive.pausingAdvertising({
                if case .paired(let id) = to, let sent = try await v3Direct(to: id, t: "secret", body: text) { return sent }
                return try await deliver(preview: preview, title: "Send secret to", to: to) {
                    peripheral,
                    _ in
                    do {
                        return try await self.v3Send(peripheral, t: "secret", body: text)
                    } catch let needs as V3NeedsPairing {
                        // Not paired: a secret goes with a pairing (§5.4, §6).
                        fputs("bledrop: not paired with \(needs.name); pairing to send the secret\n", stderr)
                        return try await self.v3Pair(peripheral, first: text, askCode: Self.askCodeOnMain)
                    }
                }
            }) else { return }
            log.info("sent secret to \(info.name, privacy: .public) id \(info.fingerprint, privacy: .public)")
            fputs("bledrop: sent secret to \(info.name) id \(info.fingerprint)\n", stderr)
            prompter.tell("Sent secret to \(info.name)", "\(info.name) is asking its user.")
        } catch {
            log.error("send secret failed: \(String(describing: error), privacy: .public)")
            fputs("bledrop: send secret failed: \(error)\n", stderr)
            if !Task.isCancelled { prompter.tell("Send failed", reason(error)) }
        }
    }

    /// Receive pauses only for the scan and the offer. The receiver fetches the files after its
    /// user accepts, so the server stays up until it has them all or the accept window passes.
    private func pickAndSendFiles() async {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Choose files to send"
        panel.showOnPointerScreen()
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        await send(files: panel.urls)
    }

    private func send(files urls: [URL]) async {
        do {
            // Without Wi-Fi, the files go on the CoC (SPEC.md §8.6). `v3NoURL` offers
            // the CoC alone, as with no network (for testing).
            let ip = UserDefaults.standard.bool(forKey: "v3NoURL") ? nil : WifiAddress.ipv4()
            // Opened and checked before any receiver is looked for: empty, too large or
            // unreadable files fail here, not after a scan and a pick.
            let held = try HeldFiles(urls)
            defer { held.close() }
            let names = held.items.map(\.name)
            let what = names.count == 1 ? names[0] : "\(names.count) files"
            let (from, items) = (receive.receiverName, held.items)
            // What one offer cannot carry (§8.1) is refused before the radio is used.
            if items.count > Self.maxItems { throw SendError.tooManyFiles }
            guard V3Sender.canOffer(from: from, items: items) else { throw SendError.offerTooLong }
            guard let to = askTarget(preview: names.joined(separator: ", "), title: "Send files to") else { return }
            LocalNetworkPrivacy.triggerAlert()
            // The offer rides in MSG, and the body is served once, sealed under the key MSG made.
            let slot = BulkHTTPServer.V3Slot(held)
            let server = BulkHTTPServer(v3: slot)
            try await server.start()
            defer { server.stop() }
            let at = (ip.map { ["http://\($0):\(server.port.rawValue)\(server.path)"] } ?? []) + [v3AtL2CAP]
            let offerFiles: V3Job = { ch, info, psk in
                try V3Sender.offerFiles(ch, info: info, from: from, items: items, at: at, psk: psk, arm: slot.arm)
            }
            // After `queued` the CoC stays open for a fetch over it (§8.6), served by the same
            // server state as a GET, so the wait below sees either.
            let window = TimeInterval(Self.acceptWindow.components.seconds)
            let hold: V3Hold = { ch in
                var claimed = false
                let held = V3Sender.holdFiles(ch, hold: window) {
                    let pieces = server.cocPieces()
                    claimed = pieces != nil
                    return pieces
                }
                if claimed { server.cocEnded(whole: held.whole) }
                fputs("bledrop: v3 files CoC: \(held.how)\n", stderr)
            }
            guard let info = try await receive.pausingAdvertising({
                if case .paired(let id) = to, let sent = try await v3Direct(to: id, kind: "-files", offerFiles, hold: hold) { return sent }
                return try await deliver(preview: names.joined(separator: ", "), title: "Send files to", to: to) { peripheral, _ in
                    try await self.v3Send(peripheral, kind: "-files", offerFiles, hold: hold)
                }
            }) else { return }
            activity = "Waiting for \(info.name) to accept…"
            if try await fetched(from: server) {
                log.info("\(info.name, privacy: .public) fetched \(held.items.count, privacy: .public) file(s)")
                fputs("bledrop: \(info.name) id \(info.fingerprint) fetched \(held.items.count) file(s) over v3\n", stderr)
                prompter.tell("Sent \(what) to \(info.name)")
            } else {
                fputs("bledrop: \(info.name) did not fetch the offer\n", stderr)
                prompter.tell("\(info.name) didn't accept", what)
            }
        } catch {
            log.error("send files failed: \(String(describing: error), privacy: .public)")
            fputs("bledrop: send files failed: \(error)\n", stderr)
            if !Task.isCancelled { prompter.tell("Send failed", reason(error)) }
        }
    }

    /// True once the receiver has the whole body. False when no fetch began within the accept
    /// window. A fetch running is left to finish however big the files, but not one that stands
    /// still for `stallLimit`; one that began and broke off throws `fetchBroke`, since the
    /// receiver did accept.
    private func fetched(from server: BulkHTTPServer) async throws -> Bool {
        let deadline = ContinuousClock.now + Self.acceptWindow
        while true {
            switch server.fetch {
            case .served:
                return true
            case .sending where server.stillFor >= Self.stallLimit:
                throw SendError.fetchBroke
            case .waiting where server.fetchBegan && server.stillFor >= Self.retryGrace:
                // The receiver accepted and its download broke off. A moment for it to retry.
                throw SendError.fetchBroke
            case .waiting where ContinuousClock.now >= deadline:
                return false
            default:
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// A download that moves no byte for this long has stopped: the receiver slept or left Wi-Fi.
    private static let stallLimit: Duration = .seconds(60)
    /// How long a broken-off download has to start again before the send says it failed.
    private static let retryGrace: Duration = .seconds(10)

    /// Nil when the user cancels the picker.
    /// `to`: the receiver picked from the list, alone, with no second question; or all nearby,
    /// always asked. Without it (pairing, benches) a lone receiver that was the last target
    /// gets it directly.
    private func deliver(
        preview: String,
        title: String,
        to: SendTo? = nil,
        send: (CBPeripheral, String) async throws -> ReceiverInfo
    ) async throws -> ReceiverInfo? {
        var want: V3Pair?
        if case .paired(let id) = to { want = v3Pairs.get(id) }
        let last = want.flatMap { V3Known.get($0.deviceId)?.peripheral }
            ?? UserDefaults.standard.string(forKey: Self.lastPeripheralKey).flatMap(UUID.init(uuidString:))
        activity = "Looking for receivers…"
        let found = try await scan(waitingFor: last)
        guard let strongest = found.first else { throw SendError.noReceivers }
        var target = strongest.peripheral
        var name = strongest.name ?? "receiver"
        if let want, let there = found.first(where: { $0.peripheral.identifier == last }) {
            // Where the one picked was last reached.
            target = there.peripheral
            name = want.name
        } else if want != nil || to == .nearby || found.count > 1 || (last != nil && last != target.identifier) {
            guard let picked = try await choose(from: found, preview: preview, title: title, want: want) else {
                return nil
            }
            target = picked.receiver.peripheral
            name = picked.info.name
        }
        try Task.checkCancellation()
        activity = "Sending to \(name)…"
        let info = try await send(target, name)
        UserDefaults.standard.set(info.fingerprint, forKey: Self.lastTargetKey)
        UserDefaults.standard.set(target.identifier.uuidString, forKey: Self.lastPeripheralKey)
        return info
    }

    // MARK: v3 (`SPEC.md`)

    /// An unpaired secret for a v3 receiver: it goes only with a pairing (`SPEC.md` §5.4).
    struct V3NeedsPairing: Error {
        let name: String
    }

    /// Pairs with a receiver the user picks; `askCode` blocks for the code it shows.
    private func pair(askCode: @escaping @Sendable (String) -> String?) async {
        do {
            guard let info = try await receive.pausingAdvertising({
                try await deliver(preview: "Pair, then type the code it shows.", title: "Pair with") { peripheral, _ in
                    try await self.v3Pair(peripheral, askCode: askCode)
                }
            }) else { return }
            prompter.tell("Paired with \(info.name)", "Links and secrets between you are now trusted both ways.")
        } catch {
            fputs("bledrop: pairing failed: \(error)\n", stderr)
            if !Task.isCancelled { prompter.tell("Not paired", reason(error)) }
        }
    }

    /// A connected receiver's name and INFO, read from GATT NAME and INFO only (`SPEC.md`
    /// §3). It is named by INFO's `device_id`: `ReceiverInfo.fingerprint` holds its first 8 digits.
    /// One with no INFO speaks no v3, and nothing else is sent: it needs a newer Sidepass.
    private func v3Identify(_ peripheral: CBPeripheral) async throws -> (CentralLink, ReceiverInfo, V3Info) {
        let link = try await central.connect(peripheral)
        do {
            let name = String(decoding: try await link.read(GATT.name), as: UTF8.self)
            guard link.has(V3GATT.info), let info = try? V3Info(try await link.read(V3GATT.info)) else {
                throw V3Error("\(name.isEmpty ? "That receiver" : name) needs a newer Sidepass to receive from this Mac.")
            }
            let who = ReceiverInfo(name: name, fingerprint: Self.short(info.deviceId))
            identified[peripheral.identifier] = (who, Date())
            return (link, who, info)
        } catch {
            central.disconnect(link)
            throw error
        }
    }

    /// The first 8 digits of a `device_id`: what the picker and the log show.
    private static func short(_ deviceId: String) -> String { String(deviceId.prefix(8)) }

    /// `first`: a secret that rides in PAIR_FIN, delivered once the code checks out (§6).
    private func v3Pair(_ peripheral: CBPeripheral, first: String? = nil, askCode: @escaping @Sendable (String) -> String?) async throws -> ReceiverInfo {
        let t0 = Date()
        let (link, who, info) = try await v3Identify(peripheral)
        defer { central.disconnect(link) }
        // Over TCP with this read's token first; one that fails before the code is asked for
        // gives way to the CoC (SPEC.md §4.1). Should the link drop while the code is
        // typed, the pairing goes on over a new one (§6.1), over TCP first.
        let reopener = V3Reopener(central: central, peripheral: peripheral, psm: info.psm, info: info)
        defer { reopener.close() }
        let (from, myId, name) = (receive.receiverName, v3Pairs.deviceId, who.name)
        let channels: [() throws -> V3Channel] = [
            { guard let lan = V3Channel.overLan(info, token: true) else { throw V3Error("not on its network") }; return lan },
            { try blockingAwait(timeout: 10) { V3Channel(try await link.openChannel(psm: info.psm)) } },
        ]
        let psk = try await offMain {
            try V3Sender.pair(firstOf: channels, info: info, from: from, myId: myId, first: first, reopen: reopener.open) { askCode(name) }
        }
        try v3Pairs.put(V3Pair(deviceId: info.deviceId, name: who.name, psk: psk, created: UInt64(Date().timeIntervalSince1970)))
        V3Known.remember(info.deviceId, peripheral: peripheral.identifier, info: info.raw, fingerprint: who.fingerprint)
        UserDefaults.standard.set(info.deviceId, forKey: Self.v3LastKey)
        fputs("bledrop timing kind=v3-pair total_ms=\(msSince(t0)) outcome=paired\n", stderr)
        return who
    }

    /// A link, text or secret over v3. An unpaired secret throws `V3NeedsPairing`: it goes
    /// with a pairing (§5.4, §6).
    private func v3Send(_ peripheral: CBPeripheral, t: String, body: String) async throws -> ReceiverInfo {
        let from = receive.receiverName
        return try await v3Send(peripheral, kind: t == "secret" ? "-secret" : "") { ch, info, psk in
            try V3Sender.send(ch, info: info, t: t, from: from, body: body, psk: psk)
        }
    }

    /// One v3 session on a channel: the receiver's status name. The PSK when PAIRED, nil for ANON.
    typealias V3Job = @Sendable (V3Channel, V3Info, String?) throws -> String
    /// What runs on a v3 channel after `queued`, blocking, before it closes: a files offer's
    /// hold (`SPEC.md` §8.6). It runs on its own thread, so the send goes on.
    typealias V3Hold = @Sendable (V3Channel) -> Void

    /// `job` over v3: PAIRED when the receiver is paired with this Mac, else ANON when its INFO
    /// takes unpaired devices and this is no secret (`SPEC.md` §5.4, §8.1). ANON is
    /// unauthenticated: what must be private goes through pairing.
    private func v3Send(
        _ peripheral: CBPeripheral, kind: String, _ job: @escaping V3Job, hold: V3Hold? = nil
    ) async throws -> ReceiverInfo {
        // A paired receiver reached here before: its INFO is known, so the channel opens with no
        // GATT read, as on the direct path. Not reached, it is identified as below.
        if let known = V3Known.at(peripheral.identifier),
           let pair = v3Pairs.get(known.deviceId), let info = try? V3Info(known.info),
           benchTarget.map({ Self.benchNames(pair.name, $0) }) ?? true,
           let sent = try await v3Straight(peripheral, pair: pair, info: info, kind: kind, job, hold: hold) {
            return sent
        }
        let t0 = Date()
        let (link, who, info) = try await v3Identify(peripheral)
        let pair = v3Pairs.get(info.deviceId)
        if pair == nil, kind == "-secret" {
            central.disconnect(link)
            guard info.takesPairing else {
                throw V3Error("\(who.name) isn't taking pairings now. Turn on pairing there, then send the secret again.")
            }
            throw V3NeedsPairing(name: who.name)
        }
        guard pair != nil || info.takesUnpaired else {
            central.disconnect(link)
            throw V3Error("\(who.name) takes messages only from paired devices now. Pair with it first.")
        }
        let mode = pair == nil ? "v3-anon" : "v3-paired"
        var held = false
        defer { if !held { central.disconnect(link) } }
        let infoMs = msSince(t0)
        let c0 = Date()
        var ch = try await v3Channel(info, token: true, link: link)
        defer { if !held { ch.close() } }
        let channelMs = msSince(c0)
        let s0 = Date()
        let psk = pair?.psk
        // A new CoC on `link`: nothing is sent yet, so its failure is V3Unsent.
        let coc = { (info: V3Info) async throws -> V3Channel in
            do { return V3Channel(try await self.within(3, late: Self.closeLate) { try await link.openChannel(psm: info.psm) }) } catch { throw V3Unsent(error) }
        }
        var status: String
        do {
            status = try await offMain { [ch] in try job(ch, info, psk) }
        } catch is V3Unsent where ch.carrier != "l2cap" {
                // Nothing went out over TCP (refused, closed, someone else at that address): the CoC.
            // Nothing went out over TCP (refused, closed, someone else at that address): the CoC.
            ch.close()
            ch = try await coc(info)
            status = try await offMain { [ch] in try job(ch, info, psk) }
        }
        // An ANON over TCP whose token ran out: nothing was taken. INFO read again carries
        // a new token, tried once; then the CoC, when there is one (§4.1).
        // The INFO read last is the one the receiver binds now (its flags may have changed).
        if pair == nil, status == "not_nearby", ch.carrier != "l2cap" {
            ch.close()
            var latest = info
            if let raw = try? await link.read(V3GATT.info), let fresh = try? V3Info(raw) {
                latest = fresh
                if let lan = await v3OverLan(fresh, token: true) {
                    ch = lan
                    do {
                        status = try await offMain { [ch] in try job(ch, fresh, psk) }
                    } catch is V3Unsent {
                        // Nothing went out over TCP: the CoC, as on the first try.
                        status = "not_nearby"
                    }
                }
            }
            if status == "not_nearby", ch.carrier != "l2cap" {
                ch.close()
                ch = try await coc(latest)
                status = try await offMain { [ch, latest] in try job(ch, latest, psk) }
            }
        }
        fputs("bledrop timing kind=\(mode)\(kind) identify_ms=\(infoMs) channel_ms=\(channelMs) session_ms=\(msSince(s0)) outcome=\(status)\n", stderr)
        guard status == "queued" else { throw V3Error(Self.refusal(who.name, status)) }
        if let hold {
            held = true
            holdOpen(ch, link, hold)
        }
        if pair != nil {
            V3Known.remember(info.deviceId, peripheral: peripheral.identifier, info: info.raw, fingerprint: who.fingerprint)
            UserDefaults.standard.set(info.deviceId, forKey: Self.v3LastKey)
        }
        return who
    }

    /// What a receiver's status other than `queued` means, in words.
    private static func refusal(_ name: String, _ status: String) -> String {
        switch status {
        case "unsupported": return "\(name) can't take that over this version of Sidepass. Update it and send again."
        default: return "\(name): \(status)"
        }
    }

    /// The last paired receiver, straight to where it was last reached: no scan, no GATT
    /// (`SPEC.md` §5.4). Nil when there is none or it is not there, so the caller
    /// scans; throws only when the receiver answered and refused.
    private func v3Direct(to id: String? = nil, t: String, body: String) async throws -> ReceiverInfo? {
        let from = receive.receiverName
        return try await v3Direct(to: id, kind: t == "secret" ? "-secret" : "") { ch, info, psk in
            try V3Sender.send(ch, info: info, t: t, from: from, body: body, psk: psk)
        }
    }

    /// Runs `hold` on its own thread, then closes the channel and the link.
    private func holdOpen(_ ch: V3Channel, _ link: CentralLink?, _ hold: @escaping V3Hold) {
        let central = self.central
        Thread {
            hold(ch)
            ch.close()
            if let link { Task { @MainActor in central.disconnect(link) } }
        }.start()
    }

    /// A channel to `info`'s receiver: over the local network when it offers that (with this
    /// read's token when `token`), else the CoC on `link` (SPEC.md §4.1).
    private func v3Channel(_ info: V3Info, token: Bool, link: CentralLink) async throws -> V3Channel {
        if let lan = await v3OverLan(info, token: token) {
            fputs("bledrop: v3 over \(lan.carrier)\n", stderr)
            return lan
        }
        return V3Channel(try await within(3, late: Self.closeLate) { try await link.openChannel(psm: info.psm) })
    }

    /// `id`: the paired receiver picked from the list; else the last one.
    private func v3Direct(to id: String? = nil, kind: String, _ job: @escaping V3Job, hold: V3Hold? = nil) async throws -> ReceiverInfo? {
        // A record kept before fingerprints were (empty) goes by the scan once, which fills it in.
        guard let id = id ?? UserDefaults.standard.string(forKey: Self.v3LastKey), let pair = v3Pairs.get(id),
              let known = V3Known.get(id), let info = try? V3Info(known.info),
              let peripheral = try? await central.known(known.peripheral)
        else { return nil }
        // A bench `target=` names the receiver: the last one is not taken in its place.
        if let want = benchTarget, !Self.benchNames(pair.name, want) { return nil }
        return try await v3Straight(peripheral, pair: pair, info: info, kind: kind, job, hold: hold)
    }

    /// `job` on a paired receiver's channel, opened with the INFO kept from an earlier send and
    /// no GATT read (`SPEC.md` §5.4). Nil when it cannot be reached there; throws only
    /// when the receiver answered and refused, or may have the message.
    private func v3Straight(
        _ peripheral: CBPeripheral, pair: V3Pair, info: V3Info,
        kind: String, _ job: @escaping V3Job, hold: V3Hold?
    ) async throws -> ReceiverInfo? {
        let t0 = Date()
        activity = "Sending to \(pair.name)…"
        // On the receiver's network: straight over TCP, paired, with no token and no Bluetooth.
        // A kept address that did not answer last time is skipped until INFO is read again.
        let lanCh = info.lan != nil && !V3Known.lanFailed(pair.deviceId) ? await v3OverLan(info, token: false) : nil
        if info.lan != nil, lanCh == nil, !V3Known.lanFailed(pair.deviceId) {
            V3Known.markLanFailed(pair.deviceId)
        }
        if let ch = lanCh {
            let s0 = Date()
            let psk = pair.psk
            var held = false
            defer { if !held { ch.close() } }
            let status: String
            do {
                status = try await offMain { try job(ch, info, psk) }
            } catch is V3Unsent {
                status = ""
            } catch {
                throw V3Error("\(pair.name) may not have it: \(error)")
            }
            if !status.isEmpty {
                fputs("bledrop timing kind=v3-direct\(kind) carrier=\(ch.carrier) session_ms=\(msSince(s0)) total_ms=\(msSince(t0)) outcome=\(status)\n", stderr)
                guard status == "queued" else { throw V3Error(Self.refusal(pair.name, status)) }
                if let hold {
                    held = true
                    holdOpen(ch, nil, hold)
                }
                UserDefaults.standard.set(pair.deviceId, forKey: Self.v3LastKey)
                return ReceiverInfo(name: pair.name, fingerprint: Self.short(pair.deviceId))
            }
        }
        // A link to a Mac now and then dies about 2 s after it opens (a supervision timeout on
        // akyl's side), before anything is sent: one more try then usually goes through at once.
        for attempt in 1...2 {
            let a0 = Date()
            // Past the connect: the receiver is there, so a channel or HELLO that fails says the
            // kept INFO is out of date (a new PSM each time the receiver starts).
            var connected = false
            do {
                // Once a day, a receiver kept with no local network is asked again (§4.1).
                let refresh = V3Known.lanCheckDue(pair.deviceId, info: info)
                let central = central
                let link = try await within(refresh ? 6 : 3, late: { link in Task { @MainActor in central.disconnect(link) } }) {
                    try await central.connect(peripheral, discover: refresh)
                }
                var held = false
                defer { if !held { central.disconnect(link) } }
                connected = true
                let connectMs = msSince(a0)
                let c0 = Date()
                let ch = V3Channel(try await within(3, late: Self.closeLate) { try await link.openChannel(psm: info.psm) })
                defer { if !held { ch.close() } }
                let channelMs = msSince(c0)
                let s0 = Date()
                let psk = pair.psk
                let status: String
                do {
                    status = try await offMain { try job(ch, info, psk) }
                } catch let unsent as V3Unsent {
                    throw unsent
                } catch {
                    // MSG went out and the answer never came: the receiver may have it, so it is not sent again.
                    throw V3Error("\(pair.name) may not have it: \(error)")
                }
                fputs("bledrop timing kind=v3-direct\(kind) attempt=\(attempt) connect_ms=\(connectMs) channel_ms=\(channelMs) session_ms=\(msSince(s0)) total_ms=\(msSince(t0)) outcome=\(status)\n", stderr)
                if refresh, status == "queued" {
                    V3Known.refresh(pair.deviceId, peripheral: peripheral.identifier, raw: try? await link.read(V3GATT.info))
                }
                guard status == "queued" else { throw V3Error(Self.refusal(pair.name, status)) }
                if let hold {
                    held = true
                    holdOpen(ch, link, hold)
                }
                UserDefaults.standard.set(pair.deviceId, forKey: Self.v3LastKey)
                return ReceiverInfo(name: pair.name, fingerprint: Self.short(pair.deviceId))
            } catch let error as V3Error {
                central.disconnect(peripheral: peripheral)
                throw error
            } catch {
                // Nothing was sent: the connect, the channel or HELLO failed.
                central.disconnect(peripheral: peripheral)
                // A link that dropped is tried once more, as above. Anything else past the connect
                // would fail the same way again: the INFO is read afresh by the scan.
                if connected, !Self.dropped(error) {
                    V3Known.forget(pair.deviceId)
                    fputs("bledrop: v3 direct to \(pair.name) failed after \(msSince(a0)) ms (\(error)) with the INFO kept; scanning\n", stderr)
                    return nil
                }
                fputs("bledrop: v3 direct to \(pair.name) attempt \(attempt) failed after \(msSince(a0)) ms (\(error))\(attempt == 1 ? "; once more" : "; scanning")\n", stderr)
            }
        }
        return nil
    }

    /// Whether `error` is the link going away, not something the receiver did or did not answer.
    private static func dropped(_ error: Error) -> Bool {
        if case BLEError.disconnected = error { return true }
        if let unsent = error as? V3Unsent { return dropped(unsent.cause) }
        return false
    }

    /// A channel that opened after its `within` gave up.
    private static let closeLate: @Sendable (CBL2CAPChannel) -> Void = { V3Channel($0).close() }

    /// `body`, or a timeout after `seconds`, on time: a CoreBluetooth wait does not end when
    /// it is cancelled (it runs to its own 30 s), so `body` is left to finish alone, and what
    /// it opens too late goes to `late`. A task group would wait for it: a direct send to a
    /// receiver that had just restarted took 32 s to give up in place of 3.
    private func within<T: Sendable>(
        _ seconds: Double, late: @escaping @Sendable (T) -> Void = { _ in },
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let first = First<Result<T, Error>>()
        Task {
            let result: Result<T, Error>
            do { result = .success(try await body()) } catch { result = .failure(error) }
            if !first.offer(result), case .success(let value) = result { late(value) }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            first.offer(.failure(BLEError.timeout))
        }
        // Cancel (the menu's, or the send's) ends the wait at once, as a task group did.
        let result = await withTaskCancellationHandler {
            await first.wait()
        } onCancel: {
            first.offer(.failure(CancellationError()))
        }
        return try result.get()
    }

    /// The code the receiver shows, typed by the user. Blocks its (background) thread.
    nonisolated static func askCodeOnMain(_ name: String) -> String? {
        let done = DispatchSemaphore(value: 0)
        let box = BenchCode()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
                field.placeholderString = "000 000"
                let alert = NSAlert()
                alert.messageText = "Type the code \(name) shows"
                alert.informativeText = "Pair only with a device you have in front of you."
                alert.accessoryView = field
                alert.addButton(withTitle: "Pair")
                alert.addButton(withTitle: "Cancel")
                alert.window.initialFirstResponder = field
                if alert.runOnPointerScreen() == .alertFirstButtonReturn { box.set(field.stringValue) }
                done.signal()
            }
        }
        done.wait()
        return box.take(timeout: 0)
    }

    /// Benches: `{op: pair}`, `{op: send, text, secret, count}` (each may name `target`, a receiver name prefix), `{op: clip}` (Send Clipboard,
    /// as the menu does it), and `{op: code, code}` for a pairing waiting on one.
    /// The receiver a bench op goes to, by name prefix, in place of the picker.
    private var benchTarget: String?

    /// Whether a bench `target=` names `name`: a prefix, in any case. The same on every path,
    /// so a direct send (by the pair's name) and a scan (by INFO's name) agree.
    nonisolated static func benchNames(_ name: String, _ want: String) -> Bool {
        name.lowercased().hasPrefix(want.lowercased())
    }

    private func listenForBench() {
        DistributedNotificationCenter.default().addObserver(forName: .init("org.bledrop.bench"), object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let op = info["op"] as? String
            let text = info["text"] as? String ?? ""
            let secret = (info["secret"] as? String) == "1"
            let count = Int(info["count"] as? String ?? "1") ?? 1
            let code = info["code"] as? String
            let target = info["target"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                self.benchTarget = target
                switch op {
                case "code": self.benchCode.set(code ?? "")
                case "pair":
                    let box = self.benchCode
                    self.start { await self.pair(askCode: { _ in box.take(timeout: 60) }) }
                case "send": self.start { await self.benchSend(text, secret: secret, count: count) }
                case "clip": self.sendClipboard()
                // `paths=` one or more files, separated by `|`, all in the folder the app was
                // started with as `BLEDROP_BENCH_FILES`: any process can post this notification,
                // and it must not be able to send whatever file it names.
                case "files":
                    guard let dir = ProcessInfo.processInfo.environment["BLEDROP_BENCH_FILES"], !dir.isEmpty else {
                        fputs("bledrop: bench files needs BLEDROP_BENCH_FILES\n", stderr)
                        return
                    }
                    let root = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path + "/"
                    let urls = (info["paths"] as? String ?? "").split(separator: "|").map { URL(fileURLWithPath: String($0)).resolvingSymlinksInPath() }
                    guard !urls.isEmpty, urls.allSatisfy({ $0.path.hasPrefix(root) }) else {
                        fputs("bledrop: bench files outside BLEDROP_BENCH_FILES refused\n", stderr)
                        return
                    }
                    self.start { await self.send(files: urls) }
                default: break
                }
            }
        }
        fputs("bledrop: bench notifications on\n", stderr)
    }

    private func benchSend(_ text: String, secret: Bool, count: Int) async {
        for i in 0..<count {
            let t0 = Date()
            do {
                let sent: ReceiverInfo? = try await receive.pausingAdvertising {
                    if let sent = try await v3Direct(t: secret ? "secret" : "auto", body: text) { return sent }
                    return try await deliver(preview: text, title: "Send to") { peripheral, _ in
                        try await self.v3Send(peripheral, t: secret ? "secret" : "auto", body: text)
                    }
                }
                fputs("bledrop: bench \(i + 1) to \(sent?.name ?? "-") total_ms=\(msSince(t0))\n", stderr)
            } catch {
                fputs("bledrop: bench \(i + 1) failed after \(msSince(t0)) ms: \(error)\n", stderr)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Receivers seen within 2 s of the first one, strongest first, holding on for the last
    /// target. Gives up after 15 s: macOS can take over 10 s to see a BlueZ receiver that a
    /// phone beats by seconds.
    private func scan(waitingFor last: UUID?) async throws -> [DiscoveredReceiver] {
        nearby = [:]
        let stream = try await central.scan()
        let listen = Task {
            for await r in stream { nearby[r.peripheral.identifier] = r }
        }
        defer { listen.cancel() }
        let start = Date()
        var first: TimeInterval?
        func done(_ t: TimeInterval) -> Bool {
            if t >= 15 { return true }
            guard let first else { return false }
            let lastMissing = last.map { nearby[$0] == nil } ?? false
            return t >= first + 2 && !lastMissing
        }
        while true {
            try await Task.sleep(for: .milliseconds(100))
            let t = -start.timeIntervalSinceNow
            if first == nil, !nearby.isEmpty {
                first = t
                fputs("bledrop: send scan first receiver after \(String(format: "%.1f", t))s\n", stderr)
            }
            if done(t) { break }
        }
        return nearby.values.sorted { $0.rssi > $1.rssi }
    }

    /// `want`: the paired receiver picked from the list, taken without asking again.
    private func choose(
        from found: [DiscoveredReceiver],
        preview text: String,
        title: String,
        want: V3Pair? = nil
    ) async throws -> Option? {
        activity = "Checking receivers…"
        // A paired receiver reached at this peripheral before needs no connection to be named;
        // the others are identified all at once, so one slow to answer (a phone with Sidepass
        // in the background takes up to 15 s) does not hold up the rest.
        let candidates = Array(found.prefix(4))
        var infos: [ReceiverInfo?] = candidates.map { r in
            if let (info, at) = identified[r.peripheral.identifier], Date().timeIntervalSince(at) < Self.identifiedFor { return info }
            guard let known = V3Known.at(r.peripheral.identifier), let pair = v3Pairs.get(known.deviceId) else { return nil }
            // The name it advertises, as identifying it would read; the pairing's only without one.
            return ReceiverInfo(name: r.name ?? pair.name, fingerprint: Self.short(known.deviceId))
        }
        await withTaskGroup(of: (Int, ReceiverInfo?).self) { group in
            for (i, r) in candidates.enumerated() where infos[i] == nil {
                let peripheral = r.peripheral
                group.addTask { @MainActor in (i, try? await self.identify(peripheral)) }
            }
            for await (i, info) in group { infos[i] = info }
        }
        fputs("bledrop: send choosing among \(infos.map { $0.map { "\($0.name) \($0.fingerprint)" } ?? "unreachable" })\n", stderr)
        var options: [Option] = []
        for (r, info) in zip(candidates, infos) {
            guard let info, !options.contains(where: { $0.info.fingerprint == info.fingerprint }) else { continue }
            options.append(Option(receiver: r, info: info))
        }
        if let want {
            guard let match = options.first(where: { $0.info.fingerprint == Self.short(want.deviceId) }) else {
                throw V3Error("\(want.name) wasn't found nearby. Turn on receiving there, or choose Others Nearby….")
            }
            return match
        }
        guard !options.isEmpty else { throw SendError.unreachable }
        try Task.checkCancellation()
        // Benches name the receiver (`target=`), so no picker waits for a click.
        if let want = benchTarget {
            benchTarget = nil
            guard let match = options.first(where: { Self.benchNames($0.info.name, want) }) else { throw SendError.unreachable }
            return match
        }
        activity = "Choose a receiver"
        return pick(options, preview: text, title: title)
    }

    private func identify(_ peripheral: CBPeripheral) async throws -> ReceiverInfo {
        let (link, who, _) = try await v3Identify(peripheral)
        central.disconnect(link)
        return who
    }

    /// Receivers identified lately, by peripheral, and when: their names for the picker. A
    /// PAIRED send authenticates whom it reached; an ANON one trusts nothing anyway.
    private var identified: [UUID: (ReceiverInfo, Date)] = [:]
    private static let identifiedFor: TimeInterval = 14 * 60

    /// The first question of a send, before any scan: the paired receivers, the last target
    /// preselected, or Others Nearby…. With nothing paired it is not asked. Nil when cancelled.
    private func askTarget(preview text: String, title: String) -> SendTo? {
        let pairs = Self.listed(v3Pairs.all(), last: UserDefaults.standard.string(forKey: Self.v3LastKey))
        guard !pairs.isEmpty else { return .nearby }
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        popup.addItems(withTitles: pairs.map { "\($0.name) · \(Self.short($0.deviceId))" })
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text.count > 120 ? text.prefix(119) + "…" : text
        alert.accessoryView = popup
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Others Nearby…")
        switch alert.runOnPointerScreen() {
        case .alertFirstButtonReturn: return .paired(pairs[popup.indexOfSelectedItem].deviceId)
        case .alertThirdButtonReturn: return .nearby
        default: return nil
        }
    }

    /// The list's order: the last target, then the newest pairings. `pairs` comes oldest first.
    nonisolated static func listed(_ pairs: [V3Pair], last: String?) -> [V3Pair] {
        var newest = Array(pairs.reversed())
        if let i = newest.firstIndex(where: { $0.deviceId == last }) { newest.insert(newest.remove(at: i), at: 0) }
        return newest
    }

    private func pick(_ options: [Option], preview text: String, title: String) -> Option? {
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
        popup.addItems(withTitles: options.map { "\($0.info.name) · \($0.info.fingerprint)" })
        let last = UserDefaults.standard.string(forKey: Self.lastTargetKey)
        popup.selectItem(at: options.firstIndex { $0.info.fingerprint == last } ?? 0)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text.count > 120 ? text.prefix(119) + "…" : text
        alert.accessoryView = popup
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        guard alert.runOnPointerScreen() == .alertFirstButtonReturn else { return nil }
        return options[popup.indexOfSelectedItem]
    }

    private func reason(_ error: Error) -> String {
        if let v3 = error as? V3Error { return v3.description }
        if let unsent = error as? V3Unsent { return (unsent.cause as? V3Error)?.description ?? reason(unsent.cause) }
        switch error {
        case ProtocolError.tooLarge, ProtocolError.badLength:
            return "Clipboard is too long. The limit is \(maxPayloadScalars) characters."
        case ProtocolError.forbiddenCharacter:
            return "Clipboard or file name has characters that Sidepass can't send."
        case BLEError.unavailable:
            return "Bluetooth is off or not allowed for Sidepass."
        case BLEError.noChannel:
            return "That receiver is reached only over its network. Join the same Wi-Fi and send again."
        case BLEError.timeout, BLEError.disconnected:
            return "The receiver stopped responding. Try again closer to it."
        case SendError.noReceivers:
            return "No receivers nearby. Turn on receiving on the other device."
        case SendError.unreachable:
            return "Found receivers but could not connect to any."
        case SendError.tooManyFiles:
            return "Send at most \(Self.maxItems) files at a time."
        case SendError.offerTooLong:
            return "Those file names are too long to send together. Send fewer at a time."
        case SendError.fetchBroke:
            return "The receiver accepted, but the download didn't finish. Try again on the same Wi-Fi."
        case SendError.emptyFiles:
            return "Those files are empty."
        case is CocoaError:
            return "Couldn't read those files."
        default:
            return "Something went wrong. Try again."
        }
    }
}

/// One code handed from one thread to another.
final class BenchCode: @unchecked Sendable {
    private let cond = NSCondition()
    private var code: String?

    func set(_ value: String) {
        cond.lock()
        code = value
        cond.broadcast()
        cond.unlock()
    }

    /// The code, waiting up to `timeout` seconds for one; nil if none came.
    func take(timeout: TimeInterval) -> String? {
        cond.lock()
        defer { cond.unlock() }
        let until = Date().addingTimeInterval(timeout)
        while code == nil, cond.wait(until: until) {}
        defer { code = nil }
        return code.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The first value offered, to whoever waits for it; later offers are refused.
private final class First<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var waiting: CheckedContinuation<T, Never>?

    /// False when a value was already there.
    @discardableResult
    func offer(_ new: T) -> Bool {
        let resume = lock.withLock { () -> CheckedContinuation<T, Never>?? in
            guard value == nil else { return nil }
            value = new
            defer { waiting = nil }
            return .some(waiting)
        }
        guard let resume else { return false }
        resume?.resume(returning: new)
        return true
    }

    func wait() async -> T {
        await withCheckedContinuation { cont in
            let ready = lock.withLock { () -> T? in
                if let value { return value }
                waiting = cont
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }
    }
}
