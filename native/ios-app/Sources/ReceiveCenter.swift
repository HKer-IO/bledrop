import CoreBluetooth
import Foundation
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import BledropBLE
import BledropProtocol
import BledropV3

/// Whether Sidepass keeps receiving after the home screen leaves the foreground.
enum ReceivePrefs {
    // The key of the older "Keep receiving" switch, so its setting carries over.
    private static let key = "nearlink_keep_receiving"

    static var background: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// This phone as a receiver, with the app in front or out of sight. It is the one owner of
/// the advertisement and the GATT service, and it asks about each arrival with a notification,
/// as Android's `ReceiveService` does.
///
/// iOS has no foreground service. With the background switch on, the `bluetooth-peripheral`
/// background mode keeps the advertisement up and wakes the app for each arrival.
@MainActor
final class ReceiveCenter: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = ReceiveCenter()

    enum Tap { case ignore, copy, open }

    private final class Waiting {
        let id: Int
        let arrival: Arrival
        let prompt: Prompt
        let answer = Outcome<Tap>()

        init(id: Int, arrival: Arrival, prompt: Prompt) {
            self.id = id
            self.arrival = arrival
            self.prompt = prompt
        }
    }

    private let words: Words = BundleWords.user

    /// The first gate that keeps this phone from receiving.
    @Published private(set) var mode: ReceiveMode = .off
    /// Name and key while the advertisement is up.
    @Published private(set) var receiver: (name: String, key: String)?
    /// Receiving is on, but Bluetooth is off: it starts again by itself when Bluetooth is on.
    @Published private(set) var bluetoothOff = false
    /// An accepted transfer arriving, `from` a sender `quoted`: (fetched, total), or (0, 0) before the first byte.
    @Published private(set) var fetchProgress: (from: String, done: UInt64, total: UInt64)?
    /// A prompt the user opened by tapping its notification, shown on the home screen.
    @Published var opened: Prompt?
    /// A device pairing with this phone, and the code to type on it (`SPEC.md` §6).
    @Published private(set) var pairCode: PairCode?

    struct PairCode: Equatable {
        let link: Int
        let from: String
        let code: String
    }

    /// Tells the pairing device "declined" and ends it.
    private var declinePairing: (() -> Void)?

    /// The home screen is in front.
    var inFront = false {
        didSet {
            syncLan()
            sync()
        }
    }
    /// The test tools run their own receiver, and two must never advertise at once. While
    /// this is set receiving stays down whatever the switch says.
    var benchReceives = false { didSet { sync() } }

    private var peripheral: V3Peripheral?
    private var receiving: Task<Void, Never>?
    private var waiting: Waiting?
    private var asked = 0
    /// An accepted transfer is being fetched. Leaving now would drop what the user just accepted.
    private var fetching = 0
    private var canNotify = false
    private var permissionAsker: CBCentralManager?
    /// Whether `settle` wants the radio off the air for now, and whether it is.
    private var radioOff = false { didSet { syncLan() } }
    private var radioLive = false { didSet { syncLan() } }
    /// The receiver whose local-network listener follows `syncLan()`.
    private var lanReceiver: V3Receiver?

    /// Senders on the same Wi-Fi come over TCP (`SPEC.md` §4.1), but only while the home
    /// screen is in front: iOS suspends a listener in the background, and INFO must not name a
    /// port nobody answers on. In the background the phone is reached over Bluetooth as before.
    private func syncLan() {
        if inFront && radioLive && !radioOff {
            lanReceiver?.startLan()
        } else {
            lanReceiver?.stopLan()
        }
    }
    /// Radio changes one at a time, in order: a stop never lands inside a start.
    private var radioChain: Task<Void, Never>?

    private override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(Self.categories)
    }

    // MARK: - Running or not

    /// Starts or stops receiving to match the mode. Call whenever an input of it changes.
    func sync() {
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            canNotify = settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
            settle()
        }
    }

    private func currentMode() -> ReceiveMode {
        if benchReceives { return .off }
        return receiveMode(
            background: ReceivePrefs.background,
            inFront: inFront,
            permitted: CBManager.authorization == .allowedAlways,
            canNotify: canNotify
        )
    }

    /// Runs while the mode says so, and stops the moment it does not.
    private func settle() {
        let next = currentMode()
        mode = next
        // A prompt on screen is a message its sender was told arrived. It keeps its minute,
        // and ask() comes back here when it is answered. Meanwhile the phone is not found
        // and takes no message, since nothing would ask about it.
        switch radioStep(on: next == .on, busy: waiting != nil || fetching > 0, off: radioOff) {
        case .leave:
            return leave()
        case .quiet:
            radioOff = true
            return applyRadio()
        case .again:
            // Back in time for a prompt still up: the phone is found and takes messages again.
            radioOff = false
            applyRadio()
        case .run:
            break
        }
        if receiving == nil { receiving = Task { await receive() } }
    }

    /// Brings the radio to what `radioOff` says now, after any change still running, so
    /// changes made in quick succession end in the last one.
    private func applyRadio() {
        guard let p = peripheral else { return }
        let previous = radioChain
        radioChain = Task {
            await previous?.value
            guard peripheral === p else { return }
            let want = !radioOff
            guard want != radioLive else { return }
            if want {
                do {
                    try await p.start()
                    // Receiving ended or went quiet again while it started: undo it.
                    guard peripheral === p, !radioOff else {
                        p.stop()
                        return
                    }
                    radioLive = true
                    bluetoothOff = false
                } catch {
                    // Receiving ended or restarted meanwhile: this start is no longer its business.
                    guard peripheral === p else { return }
                    // Off the air, and the home screen says so, as Android's notification says
                    // Bluetooth is off for any failed start. A change of Bluetooth power starts
                    // receiving over; another failure waits for the next change of mode.
                    radioOff = true
                    bluetoothOff = true
                }
            } else {
                p.stop()
                radioLive = false
            }
        }
    }

    private func leave() {
        bluetoothOff = false
        radioOff = false
        radioLive = false
        receiving?.cancel()
        receiving = nil
        peripheral?.stop()
        peripheral = nil
        receiver = nil
        waiting?.answer.complete(.ignore)
    }

    /// Asks for what the mode lacks: Bluetooth first, then notifications. Refused before,
    /// only Settings can allow it.
    func allow() {
        switch CBManager.authorization {
        case .notDetermined:
            permissionAsker = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            Task {
                // The system dialog answers by changing the authorization. Look again shortly after.
                for _ in 0..<60 where CBManager.authorization == .notDetermined {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                permissionAsker = nil
                // One Allow asks for both, as Android asks for both in one request.
                if CBManager.authorization == .allowedAlways { await askToNotify(settingsIfRefused: false) }
                sync()
            }
            return
        case .denied, .restricted:
            openSettings()
            return
        default:
            break
        }
        Task {
            await askToNotify(settingsIfRefused: true)
            sync()
        }
    }

    /// The notification prompt, the first time. Decided before, only Settings can change it.
    private func askToNotify(settingsIfRefused: Bool) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        } else if settingsIfRefused {
            // Refused, or allowed with alerts off: either way only Settings changes it.
            openSettings()
        }
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private func receive() async {
        do {
            let identity = try ReceiverIdentity.loadOrCreate()
            // No pair store: nothing can receive, as with no identity.
            guard let pairs = V3Store.pairs else {
                receiver = nil
                return
            }
            // v3 (`SPEC.md`): NAME, INFO and its channel, and pairing with a code.
            let v3 = V3Receiver(pairs: pairs)
            lanReceiver?.stopLan()
            lanReceiver = v3
            let p = V3Peripheral(name: identity.name, channel: v3)
            v3.deliver = { [weak p] incoming in p?.deliver(incoming) ?? false }
            // Files over v3 (`SPEC.md` §8) are put to the user as any transfer.
            // Answered at once: too large when the phone has no room, busy when the prompts
            // are full.
            v3.deliverFiles = { [weak p] offer in
                if !Self.hasRoom(for: offer.plain) { return .tooLarge }
                return p?.deliver(.transfer(offer.transferOffer)) == true ? .queued : .busy
            }
            v3.events = { [weak self] event in
                Task { @MainActor in self?.onV3(event) }
            }
            // The power this peripheral last reported. Its first report is how it starts, not a
            // change: restarting on it would start a new peripheral, whose first report would
            // restart it again, without end.
            let power = PowerSeen()
            // Weak: the peripheral holds this closure, so a strong `p` here would keep every
            // peripheral alive after it stops.
            p.onBluetoothStateChange = { [weak self, weak p] state in
                // Bluetooth went off or came back: start over, as Android does on its broadcast.
                guard state == .poweredOn || state == .poweredOff else { return }
                Task { @MainActor in
                    guard let self, let p, self.peripheral === p else { return }
                    let before = power.state
                    power.state = state
                    guard let before, before != state else { return }
                    self.receiving?.cancel()
                    self.peripheral?.stop()
                    self.peripheral = nil
                    self.radioLive = false
                    self.receiver = nil
                    self.receiving = Task { await self.receive() }
                }
            }
            // Kept before it starts: with Bluetooth off the start fails, and it is this
            // peripheral's own power-on that starts receiving again, above.
            peripheral = p
            do {
                try await p.start()
            } catch {
                // Bluetooth is off or not allowed. Receiving starts again when it changes.
                receiver = nil
                // As Android: any start that fails is said as Bluetooth off. Not allowed is a
                // mode of its own, which the home screen says instead.
                bluetoothOff = true
                return
            }
            bluetoothOff = false
            guard !Task.isCancelled, peripheral === p else {
                p.stop()
                return
            }
            radioLive = true
            // What it should be now, not what an earlier peripheral was left at: a pause
            // asked for while it started, or one left by a start that failed.
            settle()
            guard !Task.isCancelled, peripheral === p else { return }
            // What senders name this phone by: the first 8 hex of INFO's `device_id`.
            receiver = (identity.name, String(pairs.deviceId.prefix(8)))
            for await incoming in p.messages {
                if Task.isCancelled { break }
                await ask(incoming)
                if currentMode() != .on { settle() }
            }
            // The messages ended on their own: start over, as settle() would on a fresh mode.
            if !Task.isCancelled, peripheral === p {
                p.stop()
                peripheral = nil
                receiving = nil
                radioLive = false
                receiver = nil
                settle()
            }
        } catch {
            // No identity: nothing can receive.
            receiver = nil
        }
    }

    // MARK: - Pairing

    private func onV3(_ event: V3Event) {
        let center = UNUserNotificationCenter.current()
        switch event {
        case let .pairCode(link, from, code, decline):
            let shown = quoted(from)
            pairCode = PairCode(link: link, from: shown, code: code)
            declinePairing = decline
            let content = UNMutableNotificationContent()
            content.title = words.text("v3_pair_title", shown)
            content.body = words.text("v3_pair_body", code, shown)
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.userInfo = ["pair": link]
            content.categoryIdentifier = "sidepass.pair"
            center.add(UNNotificationRequest(identifier: pairId, content: content, trigger: nil))
        case let .pairEnded(link, from, paired):
            guard pairCode?.link == link else { return }
            pairCode = nil
            declinePairing = nil
            center.removeDeliveredNotifications(withIdentifiers: [pairId])
            let shown = quoted(from)
            if paired {
                note(words.text("v3_paired_title", shown), words.text("v3_paired_body"))
            } else {
                note(words.text("v3_pair_failed_title", shown), words.text("v3_pair_failed_body"))
            }
        }
    }

    /// Cancel on the code: the other device hears "declined". Closing the code only hides it.
    func cancelPairing() {
        declinePairing?()
        declinePairing = nil
    }

    // MARK: - Asking

    /// The paired sender's name when [incoming] is v3 files from a pair the user turned
    /// auto-accept on for: only an offer that came over that pair's key names one.
    static func autoAccepted(_ incoming: Incoming) -> String? {
        guard case .transfer(let offer) = incoming, let id = offer.v3.senderId,
              let pair = V3Store.pairs?.get(id.hex), pair.autoFiles
        else { return nil }
        return pair.name
    }

    /// One arrival at a time. No answer in a minute is Ignore.
    private func ask(_ incoming: Incoming) async {
        // A v3 offer not handed to a fetch lets its CoC go (`SPEC.md` §8.6).
        var fetches = false
        defer {
            if !fetches, case .transfer(let offer) = incoming { offer.v3.coc?.close() }
        }
        // A v3 offer that waited behind other prompts until its sender stopped serving it has
        // nothing left to fetch.
        if case .transfer(let offer) = incoming, offer.v3.expired {
            fputs("bledrop: v3 files offer from \(offer.v3.from) waited too long; not shown\n", stderr)
            return
        }
        let arrival = arrival(incoming)
        let prompt = presentPrompt(words, arrival)
        if case .transfer = arrival, !prompt.canAccept {
            note(prompt.title, prompt.lines.joined(separator: "\n"))
            return
        }
        let tap: Tap
        if prompt.canAccept, let from = Self.autoAccepted(incoming) {
            // Auto-accept (SPEC.md §8.5): no prompt, as a tap on Accept. Saved says so.
            fputs("bledrop: auto-accept files from \(from)\n", stderr)
            tap = .copy
        } else {
            asked += 1
            let wait = Waiting(id: asked, arrival: arrival, prompt: prompt)
            waiting = wait
            post(prompt, id: wait.id, arrival: arrival)
            #if DEBUG
            // Benches: `-accept_transfers` accepts every transfer it can, as a tap on Accept.
            if prompt.canAccept, ProcessInfo.processInfo.arguments.contains("-accept_transfers") {
                wait.answer.complete(.copy)
            }
            #endif
            let timeout = Task {
                try? await Task.sleep(nanoseconds: askFor)
                wait.answer.complete(.ignore)
            }
            tap = await wait.answer.wait()
            timeout.cancel()
            waiting = nil
            if opened == prompt { opened = nil }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [askId])
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [askId])
        }
        switch tap {
        case .ignore:
            return
        case .open:
            switch arrival {
            case .link(_, let url, _):
                if let link = URL(string: url) { await UIApplication.shared.open(link) }
            case .trustedLink(_, let url, _, _):
                if let link = URL(string: url) { await UIApplication.shared.open(link) }
            default:
                break
            }
            return
        case .copy:
            break
        }
        let from = quoted(arrival.from)
        switch incoming {
        case .transfer(let offer):
            guard case .transfer(let t) = arrival else { return }
            // On its own, so a fetch that takes minutes does not hold up the next arrival's prompt.
            fetching += 1
            fetches = true
            // Goes on for as long as iOS allows once the app leaves the screen. When iOS takes
            // that time back, the fetch stops and says why, instead of iOS stopping the app
            // with nothing said and a half-written file left behind.
            let time = BackgroundTime()
            let job = Task {
                await accept(offer, t, from: from, time: time)
                time.end()
                fetching -= 1
                settle()
            }
            time.id = UIApplication.shared.beginBackgroundTask(withName: "sidepass-receive") {
                MainActor.assumeIsolated {
                    time.expired = true
                    job.cancel()
                    time.end()
                }
            }
        case .secret(let meta):
            copy(meta.message.payload.body, secret: true)
            note(words.text("copied_secret"), words.text("from_sender", from))
        case .classical(let message):
            copy(message.payload.body, secret: false)
            note(words.text("copied"), words.text("from_sender", from))
        case .link(let link):
            // A link never pins, whatever its key.
            copy(link.message.payload.body, secret: false)
            note(words.text("copied"), words.text("from_sender", from))
        }
    }

    /// A secret goes on this phone's clipboard only, so Universal Clipboard does not hand it on.
    private func copy(_ text: String, secret: Bool) {
        if secret {
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
        } else {
            UIPasteboard.general.string = text
        }
    }

    /// Accept on a v3 files offer: fetch, check, then save.
    private func accept(
        _ offer: TransferOffer, _ arrival: Arrival.Transfer, from: String, time: BackgroundTime
    ) async {
        // However it ends, the offer's CoC is let go (`SPEC.md` §8.6).
        defer { offer.v3.coc?.close() }
        switch arrival.source {
        case .localNetwork, .bluetooth: break
        case .unusable: return
        }
        fetchProgress = (from, 0, 0)
        note(words.text("receiving_from", from), words.text("keep_radios_on"), lasts: false)
        defer { fetchProgress = nil }
        do {
            let v3 = offer.v3
            if v3.expired {
                note(words.text("transfer_failed"), words.text("offer_expired", from))
                return
            }
            let names = (offer.items ?? []).map { reducedName($0.name) }
            if names.isEmpty || names.contains(where: { $0 == nil }) || Set(names).count != names.count {
                note(words.text("transfer_refused"), words.text("unsafe_name", from))
                return
            }
            let sink = try FolderSink(names: names.compactMap { $0 })
            var shownAt = Date.distantPast
            let progress: (UInt64, UInt64) -> Void = { done, total in
                let now = Date()
                guard now.timeIntervalSince(shownAt) >= 0.5 else { return }
                shownAt = now
                Task { @MainActor in self.fetchProgress = (from, done, total) }
            }
            try await acceptV3Files(v3, sink: sink, progress: progress)
            let count = names.count
            let inPhotos = await PhotoSaver.moveMedia(sink.published)
            let files = words.text("ios_files_folder")
            let place: String
            switch PhotoSaver.place(inPhotos: inPhotos, of: count) {
            case .files: place = files
            case .photos: place = words.text("ios_photos")
            case .both: place = words.text("ios_photos_and", files)
            }
            note(words.count("saved_files", count, count), words.text("saved_in", place, from))
        } catch {
            let why = time.expired ? words.text("ios_stopped_in_background") : words.text("transfer_failed_body")
            note(words.text("transfer_failed"), why)
        }
    }

    private func arrival(_ incoming: Incoming) -> Arrival {
        let message = incoming.message
        let body = message.payload.body
        switch incoming {
        case .transfer(let offer):
            let url = offer.at.first(where: { $0.via == "http" && ($0.url?.isEmpty == false) })?.url
            let source: Arrival.Transfer.Source
            switch url.map({ classifyBulkHTTPURL($0) }) {
            case .localConfirm: source = .localNetwork(url!)
            default: source = offer.v3.coc != nil ? .bluetooth : .unusable
            }
            return .transfer(Arrival.Transfer(
                from: message.from,
                items: offer.items.map { Arrival.Transfer.Item(name: $0.name, size: $0.size) },
                source: source,
                // An offer that came ANON carries no key.
                senderKey: offer.senderId.isEmpty ? nil : Self.shownId(offer.senderId)
            ))
        case .secret(let meta):
            return .secret(
                from: message.from,
                length: body.unicodeScalars.count,
                // A v3 secret from a device that is not paired carries no key.
                senderKey: meta.senderId.isEmpty ? nil : Self.shownId(meta.senderId)
            )
        case .link(let link):
            // Paired text arrives here too: only a link payload becomes a link.
            if case .url = message.payload, opensInBrowser(body), let authority = urlAuthority(body) {
                return .trustedLink(
                    from: message.from, url: body, authority: authority, senderKey: Self.shownId(link.senderId)
                )
            }
            return unsigned(message, paired: true)
        case .classical(let message):
            return unsigned(message)
        }
    }

    /// How a paired sender is shown: the first 8 hex of its `device_id`, as its own panel shows it.
    nonisolated static func shownId(_ deviceId: Data) -> String {
        deviceId.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether this phone has room for `bytes` more, with 64 MiB to spare.
    nonisolated static func hasRoom(for bytes: UInt64) -> Bool {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        else { return true }
        return Int64(clamping: bytes) <= free - 64 << 20
    }

    private func unsigned(_ message: Message, paired: Bool = false) -> Arrival {
        let body = message.payload.body
        if case .url = message.payload, opensInBrowser(body), let authority = urlAuthority(body) {
            return .link(from: message.from, url: body, authority: authority)
        }
        return .text(from: message.from, body: body, paired: paired)
    }

    /// Only a web link opens. Anything else that parses as a URL is text to copy.
    func opensInBrowser(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    /// The answer from the prompt the home screen shows after its notification was tapped.
    func answerOpened(_ tap: Tap) {
        opened = nil
        waiting?.answer.complete(tap)
    }

    // MARK: - Notifications

    private static let categories: Set<UNNotificationCategory> = {
        let words = BundleWords.user
        let ignore = UNNotificationAction(identifier: "ignore", title: words.text("ignore"))
        let copy = UNNotificationAction(identifier: "copy", title: words.text("copy"))
        let open = UNNotificationAction(identifier: "open", title: words.text("open"), options: .foreground)
        // A fetch is long, and iOS gives an app in the background only seconds.
        let accept = UNNotificationAction(identifier: "copy", title: words.text("accept"), options: .foreground)
        return [
            UNNotificationCategory(identifier: "sidepass.copy", actions: [ignore, copy], intentIdentifiers: [], options: .customDismissAction),
            UNNotificationCategory(identifier: "sidepass.link", actions: [ignore, copy, open], intentIdentifiers: [], options: .customDismissAction),
            UNNotificationCategory(identifier: "sidepass.accept", actions: [ignore, accept], intentIdentifiers: [], options: .customDismissAction),
            // No dismiss action: swiping the code away only hides it, as on the other platforms.
            UNNotificationCategory(
                identifier: "sidepass.pair",
                actions: [UNNotificationAction(identifier: "cancel", title: words.text("cancel"), options: .destructive)],
                intentIdentifiers: []
            ),
        ]
    }()

    private func post(_ prompt: Prompt, id: Int, arrival: Arrival) {
        let content = UNMutableNotificationContent()
        content.title = prompt.title
        content.body = prompt.lines.joined(separator: "\n")
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["ask": id]
        content.categoryIdentifier = prompt.canAccept ? "sidepass.accept" : prompt.canOpen ? "sidepass.link" : "sidepass.copy"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: askId, content: content, trigger: nil))
    }

    /// The outcome of an answer. It replaces the last one, and goes away after a minute.
    private func note(_ title: String, _ text: String, lasts: Bool = true) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.threadIdentifier = "incoming"
        let center = UNUserNotificationCenter.current()
        center.add(UNNotificationRequest(identifier: noteId, content: content, trigger: nil))
        guard lasts else { return }
        Task {
            try? await Task.sleep(nanoseconds: noteFor)
            let delivered = await center.deliveredNotifications()
            if delivered.contains(where: { $0.request.identifier == noteId && $0.request.content.title == title }) {
                center.removeDeliveredNotifications(withIdentifiers: [noteId])
            }
        }
    }

    // The completion-handler forms, not the async ones: iOS runs an async delegate's completion
    // on whatever thread the method ends on, and UIKit stops the app when that is not the main
    // thread. A tap on a notification with the phone locked did exactly that.

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = response.notification.request.content.userInfo["ask"] as? Int
        let pairing = response.notification.request.content.userInfo["pair"] as? Int
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                defer { completionHandler() }
                if let pairing {
                    if action == "cancel", self.pairCode?.link == pairing { self.cancelPairing() }
                    return
                }
                guard let id, let wait = self.waiting, wait.id == id else { return }
                switch action {
                case "copy": wait.answer.complete(.copy)
                case "open": wait.answer.complete(.open)
                case UNNotificationDefaultActionIdentifier:
                    // The notification itself was tapped: ask again in the app, with the same buttons.
                    self.opened = wait.prompt
                default: wait.answer.complete(.ignore)
                }
            }
        }
    }
}

private let askId = "sidepass.ask"
private let noteId = "sidepass.note"
private let pairId = "sidepass.pair"
private let askFor: UInt64 = 60_000_000_000
private let noteFor: UInt64 = 60_000_000_000

/// The time iOS gives a fetch after the app leaves the screen. Ended once, by the fetch or by
/// iOS taking it back.
@MainActor
final class BackgroundTime {
    var id: UIBackgroundTaskIdentifier = .invalid
    var expired = false

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Files on their way in, into the app's own folder, which the Files app shows as On My
/// iPhone › Sidepass. Each file is written under a hidden temporary name and given its own name
/// only once the whole transfer has checked out, as Android publishes pending downloads.
final class FolderSink: FileSink {
    private let names: [String]
    private let folder: URL
    private var staged: [URL] = []
    /// Where each file was saved, once `publish()` showed them all.
    private(set) var published: [URL] = []

    /// Hidden files a fetch left when the app was stopped mid-way. At launch none is running.
    static func removeStale() {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in found where url.lastPathComponent.hasPrefix(".incoming-") && url.pathExtension == "part" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    init(names: [String]) throws {
        self.names = names
        folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func open(index: Int, item: TransferItem) throws -> TransferFileOutput {
        let temp = folder.appendingPathComponent(".incoming-\(random(8).hex).part")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw ProtocolError.invalidEnvelope }
        staged.append(temp)
        return try FileHandle(forWritingTo: temp)
    }

    /// All the files show, or none: a move that fails takes back the ones before it, so
    /// "Nothing was saved" stays true.
    func publish() throws {
        var shown: [(from: URL, to: URL)] = []
        do {
            for (i, file) in staged.enumerated() {
                var target = folder.appendingPathComponent(names[i])
                var n = 1
                while FileManager.default.fileExists(atPath: target.path) {
                    target = folder.appendingPathComponent(numbered(names[i], n))
                    n += 1
                }
                try FileManager.default.moveItem(at: file, to: target)
                shown.append((file, target))
            }
        } catch {
            // Back under the hidden names, where discard() finds them.
            for (from, to) in shown.reversed() where (try? FileManager.default.moveItem(at: to, to: from)) == nil {
                try? FileManager.default.removeItem(at: to)
            }
            throw error
        }
        staged.removeAll()
        published = shown.map(\.to)
    }

    /// "photo (1).jpg", the way Android's Downloads names a second file of the same name.
    private func numbered(_ name: String, _ n: Int) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\(name) (\(n))" }
        return "\(name[..<dot]) (\(n))\(name[dot...])"
    }

    func discard() {
        staged.forEach { try? FileManager.default.removeItem(at: $0) }
        staged.removeAll()
    }
}

/// One peripheral's last reported Bluetooth power, read and written on the main actor.
@MainActor
private final class PowerSeen {
    var state: CBManagerState?
}
