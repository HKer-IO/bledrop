import AppKit
import BledropBLE
import BledropProtocol
import BledropV3
import CoreBluetooth
import Foundation
import os.log

private let log = Logger(subsystem: "org.bledrop.Bledrop", category: "receive")

/// Why Receive is on but nothing advertises, when no setting explains it.
enum ReceiveFault {
    case bluetoothDenied, bluetoothOff, noBluetooth, startFailed

    /// Nil for the states that pass or settle by themselves.
    init?(_ state: CBManagerState) {
        switch state {
        case .unauthorized: self = .bluetoothDenied
        case .poweredOff: self = .bluetoothOff
        case .unsupported: self = .noBluetooth
        default: return nil
        }
    }

    init(_ error: Error) {
        if case BLEError.unavailable(let state) = error, let fault = ReceiveFault(state) {
            self = fault
        } else {
            self = .startFailed
        }
    }

    var text: String {
        switch self {
        case .bluetoothDenied: "Bluetooth isn't allowed"
        case .bluetoothOff: "Bluetooth is off"
        case .noBluetooth: "This Mac has no Bluetooth"
        case .startFailed: "Couldn't start receiving"
        }
    }
}

@MainActor
final class ReceiveController {
    private(set) var identity: Identity
    private var peripheral: V3Peripheral?
    /// v3's receiver, kept to stop its local-network listener with the peripheral.
    private var v3Receiver: V3Receiver?
    private var messageTask: Task<Void, Never>?
    private var advertising = false
    private var starting = false
    private var sending = false
    private(set) var fault: ReceiveFault?
    let transfers = TransferBoard()

    let want: WantReceive
    let prompter: NotificationPrompter
    var onStatusChange: (() -> Void)?

    var isAdvertising: Bool { advertising }
    /// What senders name this Mac by: the first 8 hex of INFO's `device_id`.
    var fingerprint: String { String(V3Pairs(dir: IdentityStore.configDirectory).deviceId.prefix(8)) }
    var receiverName: String { identity.name }

    init(identity: Identity, want: WantReceive, prompter: NotificationPrompter) {
        self.identity = identity
        self.want = want
        self.prompter = prompter
        want.onChange = { [weak self] in
            Task { await self?.reconcile() }
        }
        prompter.onPauseChange = { [weak self] in
            Task { await self?.reconcile() }
        }
        transfers.onChange = { [weak self] in
            self?.writeStatus()
            self?.onStatusChange?()
        }
        if UserDefaults.standard.object(forKey: "airAcceptTransfer") != nil {
            fputs(
                "bledrop: airAcceptTransfer bool is ignored; use airAcceptSender=<8 hex>\n",
                stderr
            )
        }
        if let fp = Self.airAcceptSenderFingerprint() {
            fputs(
                "bledrop: WARNING air-accept enabled for sender key \(fp) (auto-Accept matching transfers)\n",
                stderr
            )
        }
    }

    /// `defaults write org.bledrop.Bledrop airAcceptSender -string <8 hex>`.
    /// Bare YES / true / 1 via the old bool key do not auto-accept.
    static func airAcceptSenderFingerprint() -> String? {
        enum Cache {
            static var loggedInvalid = false
            static var value: String??
        }
        if let cached = Cache.value { return cached }
        let raw = UserDefaults.standard.string(forKey: "airAcceptSender")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            Cache.value = .some(nil)
            return nil
        }
        let lower = raw.lowercased()
        guard lower.count == 8, lower.allSatisfy(\.isHexDigit) else {
            if !Cache.loggedInvalid {
                Cache.loggedInvalid = true
                fputs(
                    "bledrop: invalid airAcceptSender=\(raw); need 8 hex sender ML-DSA fingerprint\n",
                    stderr
                )
            }
            Cache.value = .some(nil)
            return nil
        }
        Cache.value = .some(lower)
        return lower
    }

    static var downloads: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// The one sweep, which every Accept waits for: a transfer must not start writing while
    /// the sweep may still list and remove `.bledrop-tmp-*` files.
    private static var sweep: Task<Void, Never>?

    /// Hidden files in Downloads are what a transfer left when the app was quit or stopped
    /// mid-way. Swept at the first Accept, not at launch: listing Downloads asks for folder
    /// access, and that prompt belongs next to the Accept that needs it, off the main thread.
    private static func sweepStaleOnce(in folder: URL) async {
        if sweep == nil { sweep = Task.detached { DirectorySink.removeStale(in: folder) } }
        await sweep?.value
    }

    /// Why `bytes` cannot be saved in `folder`, or nil when they fit. Files are fetched to
    /// disk, so the disk, not memory, bounds an offer: one that cannot fit is refused before
    /// the first byte, not when the disk is full.
    static func noRoom(bytes: UInt64, in folder: URL) -> String? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage, free >= 0, UInt64(free) < bytes
        else { return nil }
        log.error("transfer refused: \(bytes) bytes, \(free) free")
        let need = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        return "Needs \(need) free in Downloads."
    }

    static func airAccepts(senderFp: String?) -> Bool {
        guard let want = airAcceptSenderFingerprint(), let got = senderFp?.lowercased() else {
            return false
        }
        return want == got
    }

    /// Pick up System Settings computer-name changes (AirDrop-style; no in-app rename).
    func syncSystemName() {
        let name = IdentityStore.systemName()
        guard name != identity.name else { return }
        identity = Identity(name: name)
        stopPeripheral()
    }

    private var shouldAdvertise: Bool {
        want.value && !prompter.isPaused && !sending
    }

    func reconcile() async {
        syncSystemName()
        if shouldAdvertise {
            await startIfNeeded()
        } else {
            stopPeripheral()
        }
        writeStatus()
        onStatusChange?()
    }

    /// Advertising stays off while `body` runs, then follows Receive again.
    func pausingAdvertising<T>(_ body: () async throws -> T) async rethrows -> T {
        sending = true
        await reconcile()
        defer {
            sending = false
            Task { await reconcile() }
        }
        return try await body()
    }

    private func startIfNeeded() async {
        if advertising || starting { return }
        starting = true
        defer { starting = false }
        // A peripheral kept from a start that failed may still have its service or L2CAP
        // channel published: take it down before making the next one.
        stopPeripheral()
        // v3 (`SPEC.md`): NAME, INFO and its channel, pairing with a code.
        let v3 = V3Receiver(pairs: V3Pairs(dir: IdentityStore.configDirectory))
        let p = V3Peripheral(name: identity.name, channel: v3)
        v3.deliver = { [weak p] incoming in p?.deliver(incoming) ?? false }
        // Answered before the user is asked: `too_large` when Downloads has no room, `busy` when
        // enough offers already wait, so the sender hears it at once (SPEC.md §8.4).
        v3.deliverFiles = { [weak self] offer in
            guard let self else { return .busy }
            if Self.noRoom(bytes: offer.plain, in: Self.downloads) != nil { return .tooLarge }
            guard Self.filesWaiting.take() else { return .busy }
            let arrived = Date()
            Task { @MainActor in
                defer { Self.filesWaiting.give() }
                await self.handleV3Files(offer, arrived: arrived)
            }
            return .queued
        }
        v3.events = { [weak self] event in
            Task { @MainActor in self?.onV3(event) }
        }
        p.onBluetoothStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                // Recover once Bluetooth is back, unless Receive was stopped since.
                if state == .poweredOn, self.shouldAdvertise,
                   self.peripheral != nil, !self.advertising, !self.starting
                {
                    self.stopPeripheral()
                    await self.reconcile()
                } else if let fault = ReceiveFault(state) {
                    self.advertising = false
                    self.fault = fault
                    self.writeStatus()
                    self.onStatusChange?()
                }
            }
        }
        do {
            try await p.start()
            guard shouldAdvertise else {
                p.stop()
                return
            }
            peripheral = p
            // Senders on the same network come over TCP (SPEC.md §4.1): a paired one straight,
            // with no Bluetooth link, which a stock BlueZ drops under a busy Mac radio.
            v3.startLan()
            v3Receiver = v3
            advertising = true
            fault = nil
            let psm = p.l2capPsm
            log.info("advertising as \(self.identity.name, privacy: .public) id \(self.fingerprint, privacy: .public) l2cap_psm \(psm, privacy: .public)")
            fputs(
                "bledrop: advertising as \(identity.name) id \(fingerprint) l2cap_psm \(psm)\n",
                stderr
            )
            writeStatus()
            startMessageLoop(p)
        } catch {
            advertising = false
            // Kept so its Bluetooth state callback can start Receive once Bluetooth is on or allowed.
            peripheral = p
            fault = ReceiveFault(error)
            log.error("start failed: \(String(describing: error), privacy: .public)")
            fputs("bledrop: start failed: \(error)\n", stderr)
            writeStatus()
        }
    }

    private func onV3(_ event: V3Event) {
        switch event {
        case let .pairCode(link, from, code, decline):
            prompter.showPairCode(id: "v3-pair-\(link)", from: from, code: code, cancel: decline)
        case let .pairEnded(link, from, paired):
            prompter.endPairCode(id: "v3-pair-\(link)")
            if paired {
                prompter.tell("Paired with \(from)", "Links and secrets between you are now trusted both ways.")
            } else {
                prompter.tell("Not paired with \(from)", "The code didn't match, or the other device left. Nothing was saved.")
            }
        }
    }

    private func writeStatus() {
        let url = IdentityStore.configDirectory.appendingPathComponent("status.txt")
        let login = UserDefaults.standard.bool(forKey: "startAtLogin")
        var lines = [
            // Shared desk schema (docs/desktop.md) — same keys as bledropd status.
            "name=\(identity.name)",
            "key=\(fingerprint)",
            "receive=\(want.switchOn)",
            "login=\(login)",
            "locked=\(want.sessionLocked)",
            "session=\(!want.sessionLocked)",
            "can_prompt=\(want.canPrompt)",
            "paused=\(prompter.isPaused)",
            "advertising=\(advertising)",
            // Mac extras kept for local tooling / prior readers.
            "want=\(want.value)",
            "switch=\(want.switchOn)",
            "canPrompt=\(want.canPrompt)",
            "l2cap_psm=\(peripheral?.l2capPsm ?? 0)",
            "error=\(fault?.text ?? "")",
            "updated=\(ISO8601DateFormatter().string(from: Date()))",
        ]
        let xfer = transfers.lines
        if !xfer.isEmpty {
            lines.append(xfer)
        }
        lines.append("")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func stopPeripheral() {
        messageTask?.cancel()
        messageTask = nil
        peripheral?.stop()
        peripheral = nil
        v3Receiver?.stopLan()
        v3Receiver = nil
        advertising = false
    }

    private func startMessageLoop(_ p: V3Peripheral) {
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            for await incoming in p.messages {
                guard let self, !Task.isCancelled else { break }
                // Never await a prompt here: `messages` buffers only 2 and drops newer deliveries.
                Task { await self.handle(incoming) }
            }
        }
    }

    /// A v3 text, link or secret (`SPEC.md` §7). A paired sender is named with its
    /// device id; an ANON one carries none and is shown unverified.
    private func handle(_ incoming: Incoming) async {
        let message = incoming.message
        let payload: String
        switch message.payload {
        case .url(let u): payload = u
        case .text(let t), .secret(let t), .transfer(let t): payload = t
        }
        let senderId: String?
        switch incoming {
        case .secret(let meta):
            senderId = meta.senderId.isEmpty ? nil : Self.shownId(meta.senderId)
        case .link(let link):
            senderId = Self.shownId(link.senderId)
        case .classical, .transfer:
            senderId = nil
        }
        fputs("bledrop: message type=\(message.payload.type) from=\(message.from) paired=\(senderId ?? "-")\n", stderr)
        let view = PromptModel.make(message, senderKeyFingerprint: senderId)
        // Nothing reaches the clipboard until the user picks Copy (or clicks a text's banner):
        // no sender, paired or not, sets it unseen (`SPEC.md` §8.5, §9).
        let secret: Bool
        if case .secret = incoming { secret = true } else { secret = false }
        _ = await prompter.prompt(view, payload: payload, isTransfer: false, secret: secret)
    }

    /// How a paired sender is shown: the first 8 hex of its `device_id`, as its own panel shows it.
    nonisolated static func shownId(_ deviceId: Data) -> String {
        deviceId.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// A v3 files offer (`SPEC.md` §8): asked like a v2 transfer, fetched only after
    /// Accept, from a private address only, and named only once every chunk has opened.
    /// v3 files offers between their ACK and the end of their prompt and fetch.
    nonisolated static let filesWaiting = Slots(4)

    /// How long a sender serves an offer (SPEC.md §8.4), less a margin for the fetch
    /// to begin: an Accept after this finds nothing to fetch.
    static let senderHold: TimeInterval = 85

    private func handleV3Files(_ offer: V3FilesOffer, arrived: Date) async {
        // An offer not fetched over its CoC lets the channel go (SPEC.md §8.6).
        defer { offer.coc?.close() }
        let message = offer.message
        let senderFp = offer.senderId.map(Self.shownId)
        fputs("bledrop: v3 files from=\(offer.from) items=\(offer.items.count) bytes=\(offer.plain) paired=\(senderFp ?? "-") at=\(offer.at.map { $0 == v3AtL2CAP ? $0 : "http" })\n", stderr)
        let overLan = offer.at.contains { $0.hasPrefix("http://") }
        let view = PromptModel.make(message, senderKeyFingerprint: senderFp)
            .appendingBodyLines([overLan ? "Accept fetches from the local network." : "Accept fetches over Bluetooth."])
        let dest = Self.downloads
        if let short = Self.noRoom(bytes: offer.plain, in: dest) {
            prompter.tell("Not enough space", "\(view.title)\n\(short)")
            return
        }
        let action: PromptAction
        if let id = offer.senderId, V3Pairs(dir: IdentityStore.configDirectory).get(id.hex)?.autoFiles == true {
            // Auto-accept (SPEC.md §8.5): the offer came over this pair's key, and the
            // user turned it on for this pair.
            fputs("bledrop: auto-accept files from \(offer.from) (paired \(senderFp ?? "?"))\n", stderr)
            action = .accept
        } else if senderFp != nil, Self.airAccepts(senderFp: senderFp) {
            fputs("bledrop: airAcceptSender — auto Accept (paired \(senderFp ?? "?"))\n", stderr)
            action = .accept
        } else {
            guard case .transfer(let summary) = message.payload else { return }
            action = await prompter.prompt(view, payload: summary, isTransfer: true)
        }
        guard action == .accept else { return }
        if Date().timeIntervalSince(arrived) > Self.senderHold {
            prompter.tell("Too late to fetch", "\(view.title)\nThe sender stopped offering these. Ask them to send again.")
            return
        }
        LocalNetworkPrivacy.triggerAlert()
        let xferId = transfers.openFetch(
            total: offer.bodyLength, from: offer.from, kind: "files", count: UInt64(offer.items.count),
            label: offer.items.count == 1 ? offer.items[0].name : ""
        )
        defer { transfers.close(xferId) }
        do {
            if let short = Self.noRoom(bytes: offer.plain, in: dest) {
                prompter.tell("Not enough space", "\(view.title)\n\(short)")
                return
            }
            await Self.sweepStaleOnce(in: dest)
            let sink = try DirectorySink(directory: dest, items: offer.items)
            let started = Date()
            try await acceptV3Files(offer, sink: sink) { [weak self] done, total in
                Task { @MainActor in self?.transfers.update(xferId, done: done, total: total) }
            }
            let files = sink.written
            for f in files { fputs("bledrop: transfer wrote \(f.path)\n", stderr) }
            fputs("bledrop: v3 files fetched \(offer.plain) bytes in \(msSince(started)) ms\n", stderr)
            prompter.tell(
                files.count == 1 ? "Saved 1 file" : "Saved \(files.count) files",
                files.map(\.lastPathComponent).joined(separator: ", "),
                reveal: files
            )
        } catch {
            log.error("v3 files fetch failed: \(String(describing: error), privacy: .public)")
            fputs("bledrop: v3 files fetch failed: \(error)\n", stderr)
            prompter.tell("Fetch failed", "\(view.title)\n\(Self.fetchFailure(error))")
        }
    }

    /// A count of free places, taken and given back from any thread.
    final class Slots: @unchecked Sendable {
        private let lock = NSLock()
        private var free: Int

        init(_ n: Int) { free = n }

        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard free > 0 else { return false }
            free -= 1
            return true
        }

        func give() {
            lock.lock()
            free += 1
            lock.unlock()
        }
    }

    private static func fetchFailure(_ error: Error) -> String {
        switch error {
        case is TransferTimeout: "The sender stopped responding."
        case is URLError: "Couldn't reach the sender. Check that both are on the same Wi‑Fi."
        case is ProtocolError: "What arrived didn't match what was sent, so it was thrown away."
        case is CocoaError, is POSIXError: "Couldn't save to Downloads."
        default: "The transfer didn't finish."
        }
    }
}
