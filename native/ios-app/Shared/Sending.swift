import CryptoKit
import Foundation
import os
import UIKit
import UserNotifications
import BledropProtocol
import BledropShare
import BledropV3

/// What the progress of a send shows right now. Pure, so the wording is tested off the phone.
struct SendNote: Equatable {
    let title: String
    let text: String
    /// Out of 1000, or nil when nothing can be measured yet.
    let permille: Int?
}

/// What one send carries, as its notification names it: a lone file by its name, several by their number.
enum Outbound: Equatable {
    case one(String)
    case many(Int)
}

func outbound(_ names: [String]) -> Outbound { names.count == 1 ? .one(names[0]) : .many(names.count) }

extension Words {
    /// One sentence about `what`: `one` takes the file's name first, `many` the number of files, and both then take `more`.
    func about(_ what: Outbound, _ one: String, _ many: String, _ more: CVarArg...) -> String {
        switch what {
        case .one(let name): return text(one, [name as CVarArg] + more)
        case .many(let count): return self.count(many, count, [count as CVarArg] + more)
        }
    }
}

/// `preparing` is the bytes sealed so far while the sealed copy is still being made. `pc` is
/// nil until the offer has been written. `sent` is nil until the PC starts fetching.
func sendNote(_ words: Words, _ what: Outbound, pc: String?, sent: UInt64?, total: UInt64, preparing: UInt64? = nil) -> SendNote {
    func permille(_ done: UInt64) -> Int? { total > 0 ? Int(min(done * 1000 / total, 1000)) : nil }
    if let preparing {
        return SendNote(
            title: words.about(what, "preparing_file", "preparing_files"),
            text: total > 0 ? words.text("progress_of", bytes(preparing), bytes(total)) : bytes(preparing),
            permille: permille(preparing)
        )
    }
    guard let pc else {
        return SendNote(title: words.about(what, "sending_file", "sending_files"), text: words.text("asking_pc"), permille: nil)
    }
    let title = words.about(what, "sending_file_to", "sending_files_to", pc)
    guard let sent else { return SendNote(title: title, text: words.text("waiting_accept", pc), permille: nil) }
    return SendNote(title: title, text: words.text("progress_of", bytes(sent), bytes(total)), permille: permille(sent))
}

/// Something that completes once with a value, and that any number of callers can wait for.
final class Outcome<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var waiters: [CheckedContinuation<T, Never>] = []

    var isCompleted: Bool { lock.withLock { value != nil } }

    /// False when it had already completed.
    @discardableResult
    func complete(_ result: T) -> Bool {
        let waiting = lock.withLock { () -> [CheckedContinuation<T, Never>]? in
            guard value == nil else { return nil }
            value = result
            let waiting = waiters
            waiters.removeAll()
            return waiting
        }
        guard let waiting else { return false }
        waiting.forEach { $0.resume(returning: result) }
        return true
    }

    func wait() async -> T {
        await withCheckedContinuation { cont in
            let ready = lock.withLock { () -> T? in
                if let value { return value }
                waiters.append(cont)
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }
    }
}

/// Serves shared files to the PC and is the one place that says how a send went, the way a
/// browser shows a download: progress and Cancel while it runs, then "Sent" or why it
/// stopped. The sheet may be long gone: the PC gives its user a minute to accept, and a
/// large transfer takes as long as it takes. One send at a time. A new one replaces the old.
///
/// Android shows this in a notification. iOS notifications cannot show progress, so the
/// home screen shows it, and the outcome is a notification.
@MainActor
final class SendCenter: ObservableObject {
    static let shared = SendCenter()

    /// One send. `sealsFirst` is false for a send that seals as it is fetched: it has nothing to prepare.
    final class Serving: @unchecked Sendable {
        let what: Outbound
        let expected: UInt64
        let sealsFirst: Bool
        let outcome = Outcome<Bool>()
        private let lock = NSLock()
        private var _prepared: UInt64 = 0
        var prepared: UInt64 {
            get { lock.withLock { _prepared } }
            set { lock.withLock { _prepared = newValue } }
        }
        var server: BulkHTTPServer?
        var file: URL?
        /// Lets go of the shared files, held open while they are served unsealed.
        var release: (() -> Void)?
        var plain: UInt64 = 0
        var pc: String?
        var offeredAt: Date?
        /// How long the offer is served before an Accept: a v3 sender holds 90 s (§8.4).
        var acceptWithin: TimeInterval = defaultAcceptWithin

        init(what: Outbound, expected: UInt64, sealsFirst: Bool) {
            self.what = what
            self.expected = expected
            self.sealsFirst = sealsFirst
        }

        /// What the home screen counts while the sealed copy is being made, and nil at any other time.
        var preparing: UInt64? { sealsFirst && server == nil ? prepared : nil }

        /// Stops serving and lets go of what was served.
        func drop() {
            server?.stop()
            if let file { try? FileManager.default.removeItem(at: file) }
            release?()
            release = nil
        }
    }

    private let words: Words = BundleWords.user

    /// What the home screen shows while a send runs, or nil.
    @Published private(set) var note: SendNote?
    private(set) var current: Serving?
    private var watching: Task<Void, Never>?
    private var background: UIBackgroundTaskIdentifier = .invalid

    /// Posts the outcome as a notification. The Share Extension cannot outlive its sheet, so
    /// there the sheet stays up and says it.
    var reports = true

    /// The sealed copy being served right now, if any. Read off the main actor while sealing.
    nonisolated static func servingFile() -> URL? { servingLock.withLock { servingNow } }
    private nonisolated static let servingLock = NSLock()
    private nonisolated(unsafe) static var servingNow: URL?

    /// Starts a send. With `sealsFirst` its sealed copy does not exist yet, so the preparing shows.
    func begin(what: Outbound, expected: UInt64, sealsFirst: Bool = true) -> Serving {
        let serving = Serving(what: what, expected: expected, sealsFirst: sealsFirst)
        if let old = current { end(old, fetched: false, report: false) }
        current = serving
        if reports, background == .invalid, let app = Self.app {
            background = app.beginBackgroundTask(withName: "sidepass-send") { [weak self] in
                // iOS takes the time back: the send stops without the user asking, so say so,
                // and why. Ended before this returns, or iOS stops the app instead.
                MainActor.assumeIsolated {
                    guard let self, let current = self.current else { return }
                    self.end(current, fetched: false, report: true, expired: true)
                }
            }
        }
        watching?.cancel()
        watching = Task { await watch(serving) }
        return serving
    }

    /// `server` serves the send: the sealed copy in `file`, or held files, sealed as they are
    /// fetched, that `release` lets go of.
    func ready(_ serving: Serving, server: BulkHTTPServer, plain: UInt64, file: URL? = nil, release: (() -> Void)? = nil) {
        serving.file = file
        serving.release = release
        serving.plain = plain
        serving.server = server
        if current === serving, let file { Self.servingLock.withLock { Self.servingNow = file } }
        // Cancelled in the moment between the last sealed byte and here.
        if serving.outcome.isCompleted { serving.drop() }
    }

    /// The offer was written to `pc`: the wait for Accept starts now.
    func offeredTo(_ serving: Serving, pc: String) {
        serving.pc = pc
        serving.offeredAt = Date()
    }

    /// The sheet gives `serving` up: it was never offered, or the offer failed. No-op once it has ended.
    func stop(_ serving: Serving) {
        guard !serving.outcome.isCompleted else { return }
        end(serving, fetched: false, report: false)
    }

    /// The user's Cancel.
    /// The user's own Cancel says nothing afterwards, as Android's notification Cancel.
    func cancel(report: Bool = false) {
        guard let current else { return }
        end(current, fetched: false, report: report)
    }

    /// Follows one send to its end. Waiting for Accept has a deadline. A fetch has none, only
    /// a limit on how long it may stand still, so a large transfer is never cut off for being large.
    private func watch(_ serving: Serving) async {
        var lastSent: UInt64 = .max
        var movedAt = Date()
        while current === serving, !Task.isCancelled {
            let now = Date()
            guard let server = serving.server else {
                note = sendNote(words, serving.what, pc: nil, sent: nil, total: serving.expected, preparing: serving.preparing)
                try? await Task.sleep(nanoseconds: tick)
                continue
            }
            if server.fetched {
                trace("send fetched: \(server.sent) of \(server.length) bytes")
                end(serving, fetched: true, report: true)
                return
            }
            if !server.requested {
                if serving.pc != nil, let at = serving.offeredAt, now.timeIntervalSince(at) > serving.acceptWithin {
                    end(serving, fetched: false, report: true)
                    return
                }
            } else if server.sent != lastSent {
                lastSent = server.sent
                movedAt = now
            } else if now.timeIntervalSince(movedAt) > stalledAfter {
                end(serving, fetched: false, report: true)
                return
            }
            note = sendNote(words, serving.what, pc: serving.pc, sent: server.requested ? server.sent : nil, total: server.length)
            try? await Task.sleep(nanoseconds: tick)
        }
    }

    /// Ends `serving` every way it can end. `report` posts the outcome, unless the PC was never told.
    /// `expired`: iOS took back the time it gave the app once it left the screen.
    private func end(_ serving: Serving, fetched: Bool, report: Bool, expired: Bool = false) {
        let started = serving.server?.requested == true
        serving.drop()
        guard serving.outcome.complete(fetched) else { return }
        if report, reports, let pc = serving.pc {
            let content = UNMutableNotificationContent()
            if fetched {
                content.title = words.about(serving.what, "sent_file_to", "sent_files_to", pc)
                content.body = bytes(serving.plain)
            } else if expired {
                content.title = words.about(serving.what, "stopped_file_to", "stopped_files_to", pc)
                content.body = words.text("ios_stopped_in_background")
            } else if started {
                content.title = words.about(serving.what, "stopped_file_to", "stopped_files_to", pc)
                content.body = words.text("stopped_body", pc)
            } else {
                content.title = words.about(serving.what, "pc_refused_file", "pc_refused_files", pc)
                content.body = words.text("pc_refused_body")
            }
            // As quiet as a finished download: it shows, and makes no sound.
            content.threadIdentifier = "sent"
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "sidepass.sent", content: content, trigger: nil)
            )
        }
        guard current === serving else { return }
        current = nil
        note = nil
        Self.servingLock.withLock { Self.servingNow = nil }
        watching?.cancel()
        if background != .invalid {
            Self.app?.endBackgroundTask(background)
            background = .invalid
        }
    }

    /// The app object, which an extension has none of.
    private static var app: UIApplication? {
        Bundle.main.bundlePath.hasSuffix(".appex") ? nil
            : UIApplication.value(forKeyPath: #keyPath(UIApplication.shared)) as? UIApplication
    }
}

private let tick: UInt64 = 500_000_000
/// The PC's prompt gives its user a minute. The rest is for a slow link either way.
private let defaultAcceptWithin: TimeInterval = 150
private let stalledAfter: TimeInterval = 60

/// Files another app shared, or the user picked. `urls` are readable now: copies the app
/// owns, or security-scoped URLs from the document picker.
final class PickedFiles: SharedFiles {
    private let urls: [URL]
    let names: [String]
    let bytes: Int64
    let problem: FileProblem?

    /// `problem` is one already found, as files that could not be read at all.
    init(urls: [URL], names: [String?]? = nil, problem: FileProblem? = nil) {
        self.urls = urls
        let shown = names ?? urls.map { $0.lastPathComponent }
        self.names = sendableNames(shown)
        self.bytes = urls.reduce(Int64(0)) { total, url in
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
        self.problem = problem ?? sendProblem(self.names)
    }

    /// An error as the log may show it in public: its kind and code. Its text can hold a
    /// shared file's name or path, which stays out of the log.
    private static func logged(_ error: Error) -> String {
        let ns = error as NSError
        return "\(type(of: error)) \(ns.domain) \(ns.code)"
    }

    /// The shared files held open, with the security scope each needed. `release` closes them
    /// and gives the scopes back, once: a fetch still running then ends short.
    private final class Held: @unchecked Sendable {
        let files: [OpenFile]
        private let scoped: [URL]
        private let lock = NSLock()
        private var released = false

        init(files: [OpenFile], scoped: [URL]) {
            self.files = files
            self.scoped = scoped
        }

        func release() {
            guard lock.withLock({ () -> Bool in defer { released = true }; return !released }) else { return }
            files.forEach { $0.close() }
            scoped.forEach { $0.stopAccessingSecurityScopedResource() }
        }
    }

    /// Opens every file, to be sealed as the PC fetches it. Nil when that cannot be done for
    /// all of them: the offer carries each exact size, and only a plain file tells it up front. An open descriptor stays readable when the sheet's copy of a shared file is
    /// removed.
    private func hold() -> Held? {
        var files: [OpenFile] = []
        var scoped: [URL] = []
        var all = true
        for url in urls {
            if url.startAccessingSecurityScopedResource() { scoped.append(url) }
            guard let file = try? OpenFile(url) else {
                all = false
                break
            }
            files.append(file)
        }
        let held = Held(files: files, scoped: scoped)
        guard all, files.reduce(UInt64(0), { $0 + $1.size }) <= V3Bulk.maxPlaintext else {
            held.release()
            return nil
        }
        return held
    }

    /// Serves the files for a v3 offer: held open, and sealed only after the session armed the
    /// server with its key. Throws `FilesError`: `unreadable` when a file cannot be held open,
    /// `empty`, and `tooMany` for what one offer cannot carry (`SPEC.md` §8.1).
    func offerV3() async throws -> FileOffer {
        guard let held = hold() else { throw FilesError(problem: .unreadable) }
        let items = zip(names, held.files).map { TransferItem(name: $0, size: $1.size, sha256: nil) }
        let plain = held.files.reduce(UInt64(0)) { $0 + $1.size }
        // Without Wi-Fi the offer names only its CoC (`SPEC.md` §8.6).
        let ip = ProcessInfo.processInfo.arguments.contains("-v3_no_url") ? nil : WifiAddress.ipv4()
        guard plain > 0 else {
            held.release()
            throw FilesError(problem: .empty)
        }
        guard V3Sender.canOffer(from: UIDevice.current.name, items: items) else {
            held.release()
            throw FilesError(problem: .tooMany)
        }
        let slot = V3Slot(files: held.files)
        let server = BulkHTTPServer(v3: slot, path: "/v3/" + random(16).hex)
        let serving = await SendCenter.shared.begin(what: outbound(names), expected: plain, sealsFirst: false)
        serving.acceptWithin = 90
        if ip != nil {
            do {
                try await server.start()
            } catch {
                held.release()
                await SendCenter.shared.stop(serving)
                throw FilesError(problem: .noWifi)
            }
        }
        await SendCenter.shared.ready(serving, server: server, plain: plain, release: held.release)
        let offer = try await offered(
            serving, server, items: items, ip: ip, arm: slot.arm,
            coc: (claim: server.cocPieces, ended: server.cocEnded)
        )
        sendLog.notice("v3 files: \(items.count, privacy: .public) files, \(plain, privacy: .public) B, served once armed")
        return offer
    }

    private func offered(
        _ serving: SendCenter.Serving,
        _ server: BulkHTTPServer,
        items: [TransferItem],
        ip: String?,
        arm: ((Data) -> Void)? = nil,
        coc: (claim: () -> (() throws -> Data?)?, ended: (Bool) -> Void)? = nil
    ) async throws -> FileOffer {
        // Closed while the server started: nothing is offered for files nobody serves.
        if Task.isCancelled {
            await SendCenter.shared.stop(serving)
            throw CancellationError()
        }
        return FileOffer(
            items: items,
            at: (ip.map { [TransferLocation(via: "http", url: "http://\($0):\(server.port.rawValue)\(server.path)")] } ?? [])
                + (coc != nil ? [TransferLocation(via: "l2cap")] : []),
            served: {
                // Returns at once when the session cancels the wait; the value is then ignored.
                // Only this wait ends: the serve itself goes on and reports as before.
                let waited = Outcome<Bool>()
                Task { waited.complete(await serving.outcome.wait()) }
                return await withTaskCancellationHandler {
                    await waited.wait()
                } onCancel: {
                    waited.complete(false)
                }
            },
            stop: { Task { @MainActor in SendCenter.shared.stop(serving) } },
            told: { pc in Task { @MainActor in SendCenter.shared.offeredTo(serving, pc: shownName(BundleWords.user, pc)) } },
            arm: arm,
            coc: coc
        )
    }
}

/// Sends, in release builds too: `log stream --predicate 'subsystem == "org.bledrop.nearlink"'`
/// or Console.app. Says whether the files went streamed or as a sealed copy, and why.
let sendLog = Logger(subsystem: "org.bledrop.nearlink", category: "send")

func random(_ count: Int) -> Data {
    var data = Data(count: count)
    _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
    return data
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
