import SwiftUI
import UIKit
import UserNotifications
import BledropShare
import CoreBluetooth

/// What one share carries, as Android's share intent does.
struct ShareRequest {
    /// The shared or typed text, as handed over.
    var text: String?
    /// Opens as a secret whatever it looks like, and is not taken for files (Android `EXTRA_SECRET`).
    var secret = false
    /// The app it came from marked it concealed, as a password manager does.
    var sensitive = false
    /// The user unlocked it before an edit: it stays plain text, not guessed a secret again
    /// (Android `EXTRA_SECRET` set to false).
    var unlocked = false
    var files: [URL] = []
    /// Files were shared, but at least one could not be read: the share is refused as
    /// unreadable, as Android refuses a file it cannot open, and is not taken for text.
    var unreadable = false
    /// The names the files had where they came from, when their URLs no longer say.
    var fileNames: [String?]?
    /// With no text, the sheet opens on its field, to type what to send (Android `EXTRA_TYPE`).
    var type = false

    var textIsBlank: Bool { (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// What this request shares. Text opens as the sheet's guess of what it is. Concealed text
    /// opens as a secret, and one the secret envelope refuses is refused and not sent as text.
    func shared() -> Shared {
        if !secret, unreadable { return .files(PickedFiles(urls: [], problem: .unreadable)) }
        if !secret, !files.isEmpty { return .files(PickedFiles(urls: files, names: fileNames)) }
        if secret { return .secret(text) }
        if unlocked { return .text(text) }
        return Shared.text(text, flaggedSensitive: sensitive)
    }
}

/// The share target: a system sheet over whatever is behind it that shows one `ShareSession`.
/// The app presents it over its home, and the Share Extension over the app that shared.
///
/// It is the system's own sheet (`UISheetPresentationController`), as tall as what it shows,
/// with Android's sheet's rules for leaving it:
/// - A tap above it, a swipe down, or VoiceOver's escape closes the share, as a tap on
///   Android's scrim does. While the field is up, a tap above it or a swipe does nothing: what
///   was typed is too easy to throw away. VoiceOver's escape then drops the edit, as Android's
///   Back does.
/// - On a screen that closes at a tap (Sent), a tap anywhere on it closes it.
///
/// The Share Extension cannot show it so: the system always puts an extension in a full-height
/// card of its own, whatever it asks for. There this controller fills that card (`inCard`), its
/// content at the top, and the card's own swipe ends the extension.
@MainActor
final class SheetController: UIViewController, UISheetPresentationControllerDelegate {
    /// Called once, when the sheet should go away.
    var onFinished: (() -> Void)?
    /// Opens Settings for a fix. Nil in the extension, which cannot leave for another app.
    var openSettings: (() -> Void)?

    /// In the app, an offer goes on being served after the sheet closes and the outcome is a
    /// notification. The extension ends with its sheet, so it stays up until the end.
    private let servesAfterClose: Bool
    private var request: ShareRequest
    private let model = SheetModel()
    private let words: Words = BundleWords.user
    private var session: ShareSession?
    private var lastState: ShareUiState?
    private var headerKind: Screen.Header.Kind?
    private var finished = false
    /// The sheet has closed, or is closing, for good.
    var isFinished: Bool { finished }
    /// Settings or a permission prompt is up, so leaving the foreground is not leaving.
    private var fixing = false
    private let tapCatcher = UIControl()
    private var host: UIHostingController<SheetView>!
    /// A debug build's still picture of one screen, with no share behind it.
    private let demo: Bool
    /// Filling the Share Extension's system card, not presented as a sheet of its own.
    private let inCard: Bool
    private static let fit = UISheetPresentationController.Detent.Identifier("fit")

    /// The one share in progress in this process.
    private static weak var live: ShareSession?

    /// Long enough to read where to accept.
    private static let offeredLinger: UInt64 = 3_000_000_000

    init(request: ShareRequest, servesAfterClose: Bool, inCard: Bool = false) {
        self.request = request
        self.servesAfterClose = servesAfterClose
        self.demo = false
        self.inCard = inCard
        super.init(nibName: nil, bundle: nil)
        if !inCard { setUpSheet() }
    }

    #if DEBUG
    /// One screen as `-demo` shows it: `model` drawn in the real sheet, and no share run.
    init(demo model: SheetModel) {
        self.request = ShareRequest()
        self.servesAfterClose = true
        self.demo = true
        self.inCard = false
        super.init(nibName: nil, bundle: nil)
        self.model.screen = model.screen
        self.model.editor = model.editor
        self.model.edits = model.edits
        setUpSheet()
    }
    #endif

    private func setUpSheet() {
        modalPresentationStyle = .pageSheet
        guard let sheet = sheetPresentationController else { return }
        // As tall as what it shows: the height the content asks for, up to the top of the screen.
        sheet.detents = [.custom(identifier: Self.fit) { [weak self] context in
            guard let self else { return nil }
            return min(self.fitHeight(), context.maximumDetentValue)
        }]
        sheet.selectedDetentIdentifier = Self.fit
        sheet.preferredCornerRadius = 28
        // Android's sheet has no handle: it is not dragged to a size, only away.
        sheet.prefersGrabberVisible = false
        sheet.prefersEdgeAttachedInCompactHeight = true
        sheet.delegate = self
    }

    /// The content's height at the sheet's width, the safe area below it not counted.
    private func fitHeight() -> CGFloat {
        guard isViewLoaded else { return 300 }
        let width = view.bounds.width > 0 ? view.bounds.width : (view.window?.bounds.width ?? UIScreen.main.bounds.width)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// The content changed size: the sheet follows, animated.
    override func preferredContentSizeDidChange(forChildContentContainer container: UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        guard let sheet = sheetPresentationController, presentingViewController != nil else { return }
        sheet.animateChanges { sheet.invalidateDetents() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Palette.surface)

        host = UIHostingController(rootView: SheetView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        // The sheet sizes itself to this: a new screen's height reaches it as a content size.
        // In the card, the content takes its own height at the card's top.
        host.sizingOptions = inCard ? .intrinsicContentSize : .preferredContentSize
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)

        tapCatcher.translatesAutoresizingMaskIntoConstraints = false
        tapCatcher.isHidden = true
        tapCatcher.accessibilityElementsHidden = true
        tapCatcher.addTarget(self, action: #selector(tappedToClose), for: .touchUpInside)
        view.addSubview(tapCatcher)

        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Not required: should the keyboard take more than the sheet gave up for it, the
            // content keeps its height and its top goes under the sheet's edge, not its buttons.
            {
                let top = host.view.topAnchor.constraint(equalTo: inCard ? view.safeAreaLayoutGuide.topAnchor : view.topAnchor)
                top.priority = .defaultHigh
                return top
            }(),
            // Above the keyboard when it is up, else above the home indicator.
            inCard
                ? host.view.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor)
                : host.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            tapCatcher.topAnchor.constraint(equalTo: view.topAnchor),
            tapCatcher.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tapCatcher.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tapCatcher.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        if demo { return }

        model.tapped = { [weak self] in self?.tapped($0) }
        model.choose = { [weak self] in self?.session?.choose($0) }
        model.lock = { [weak self] in self?.session?.sendAsSecret($0) }
        model.edit = { [weak self] in self?.edit() }
        model.cancelEdit = { [weak self] in self?.cancelEdit() }
        model.sendEdited = { [weak self] in self?.sendEdited($0) }
        model.enterCode = { [weak self] in self?.session?.enterCode($0) }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(left), name: .NSExtensionHostDidEnterBackground, object: nil)
        center.addObserver(self, selector: #selector(back), name: UIApplication.didBecomeActiveNotification, object: nil)
        begin(request)
    }

    /// A share that arrives while this sheet is up. The newer share wins.
    func replace(with request: ShareRequest) {
        let old = self.request.files
        self.request = request
        begin(request)
        removeProvided(old.filter { !request.files.contains($0) })
    }

    /// Starts the share `request` carries and shows it. A session still running closes. A
    /// write it has in flight still finishes.
    private func begin(_ request: ShareRequest) {
        if request.type, request.textIsBlank, request.files.isEmpty {
            leaveSession()
            fixing = false
            showEditor("", secret: false)
            return
        }
        showEditor(nil)
        // Sent closes itself, which would cut VoiceOver off mid-sentence. For it, Sent waits for Done.
        let reader = UIAccessibility.isVoiceOverRunning
        var timings = ShareTimings()
        if reader { timings.sentLinger = .infinity }
        let shared = request.shared()
        let session = ShareSession(
            radio: radio(),
            lastPc: PrefsLastPc(),
            shared: shared,
            from: senderName(),
            timings: timings
        )
        // Before the close: the older run() can return inside it, and must see it was replaced.
        self.session = session
        Self.live?.close()
        Self.live = session
        fixing = false
        headerKind = nil
        lastState = nil
        session.onChange = { [weak self, weak session] state, card in
            guard let self, let session, self.session === session else { return }
            self.show(state, card, reader: reader)
        }
        show(session.state, session.card, reader: reader)
        // A file send reports in a notification, so ask for those before there is one to show.
        if case .files(let files) = shared, files.problem == nil, servesAfterClose {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        Task {
            await session.run()
            trace("run ended, current=\(self.session === session)")
            guard self.session === session else { return }
            finish()
        }
    }

    /// Drops the share on screen without finishing the sheet. A write it has in flight still finishes.
    private func leaveSession() {
        let old = session
        session = nil
        old?.close()
        if Self.live === old { Self.live = nil }
    }

    private func show(_ state: ShareUiState, _ card: ShareCard, reader: Bool) {
        trace("state \(state)")
        #if DEBUG && !APP_EXTENSION
        // Benches (`-share_send`): Send, once the last PC is picked and looking is done.
        if case .pick(_, let chosen, let stillLooking) = state, chosen != nil, !stillLooking,
           !benchSent, ProcessInfo.processInfo.arguments.contains("-share_send")
        {
            benchSent = true
            DispatchQueue.main.async { [weak self] in self?.session?.send() }
        }
        #endif
        var screen = presentSheet(words, state, card: card, reader: reader)
        if !servesAfterClose, case .offered(let pc) = state {
            screen.footnote = words.text("ios_keep_open", shownName(words, pc.name))
            screen.secondary = Screen.Button(label: words.text("cancel"), tap: .close)
            if let note = SendCenter.shared.note, note.permille != nil { screen.footnote = note.text }
        }
        let changed = lastState != state
        if let kind = screen.header?.kind {
            if let before = headerKind, before != kind { model.flips += 1 }
            headerKind = kind
        }
        if changed, let haptic = screen.haptic { feel(haptic) }
        if changed, reader {
            if let title = screen.title {
                UIAccessibility.post(notification: .announcement, argument: screen.spoken ?? title)
            } else if let spoken = screen.spoken {
                UIAccessibility.post(notification: .screenChanged, argument: spoken)
            }
        }
        model.screen = screen
        model.edits = canEdit(state, preview: card.preview)
        holdCard()
        tapCatcher.isHidden = !screen.tapCloses
        if case .offered = state, !isOffered(lastState) {
            leaveToNotification()
            // One follower per offer: it redraws through show(), which must not start another.
            if !servesAfterClose { followProgress() }
        }
        lastState = state
    }

    private func isOffered(_ state: ShareUiState?) -> Bool {
        if case .offered = state { return true }
        return false
    }

    /// Once the files are offered, the notification carries the rest, as a browser's download
    /// does. The sheet steps aside after a moment to read it. With notifications blocked it
    /// stays, since it is then the only place the outcome can show.
    private func leaveToNotification() {
        guard servesAfterClose, let session else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            try? await Task.sleep(nanoseconds: Self.offeredLinger)
            if self.session === session, isOffered(session.state) { session.close() }
        }
    }

    /// In the extension the sheet is the only place the progress can show.
    private func followProgress() {
        guard let session else { return }
        Task {
            while self.session === session, isOffered(session.state) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if self.session === session, isOffered(session.state) { show(session.state, session.card, reader: false) }
            }
        }
    }

    // MARK: - The field

    /// A tap on the header: the share stops and its text opens in the field. A secret opens as dots.
    private func edit() {
        guard let session else { return }
        // Read at the tap: the cancel window may have run out since the header was drawn.
        guard canEdit(session.state, preview: session.card.preview) else { return }
        var secret = false
        if case .secret = session.card.preview { secret = true }
        // Kept on the share itself: Cancel starts it again, and it comes back as the lock left it,
        // a secret or, once unlocked, plain text (not guessed a secret again).
        request.secret = secret
        request.unlocked = !secret
        leaveSession()
        showEditor(request.text ?? "", secret: secret)
    }

    /// `text` in the field with the keyboard up, or with nil the field put away and emptied.
    private func showEditor(_ text: String?, secret: Bool = false) {
        tapCatcher.isHidden = true
        defer { holdCard() }
        guard let text else {
            model.editor = nil
            return
        }
        model.editor = SheetModel.Editor(text: text, secret: secret, opensEmpty: text.isEmpty)
    }

    /// The extension's card has the system's swipe, which this controller cannot see. It is held
    /// while the field is up, as the app's sheet is, and while files are offered: the extension
    /// cannot serve them once it is gone, and Cancel says so and stops them.
    private func holdCard() {
        guard inCard else { return }
        var offered = false
        if let session, isOffered(session.state) { offered = true }
        parent?.isModalInPresentation = model.editor != nil || offered
    }

    /// The edit is dropped and the share goes on as it was. With nothing shared yet, the sheet closes.
    private func cancelEdit() {
        if request.textIsBlank { finish() } else { begin(request) }
    }

    /// What is in the field becomes the share. What was a secret stays one, and the rest is guessed again.
    private func sendEdited(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        feel(.tap)
        let secret = (model.editor?.secret ?? false) || request.secret
        // New text: a secret stays one, and anything else is guessed again, whatever the app
        // that shared the old text flagged.
        let old = request.files
        request = ShareRequest(text: text, secret: secret)
        begin(request)
        removeProvided(old)
    }

    // MARK: - Taps

    private func tapped(_ tap: Screen.Tap) {
        guard let session else { return }
        switch tap {
        case .send: session.send()
        case .changePc: session.changePc()
        case .enterCode: break
        case .retry: session.retry()
        case .close:
            // The extension's Offered screen says Cancel and means it: the files stop being
            // served (the extension cannot serve them after it closes anyway), and the sealed
            // copy goes. In the app, Close leaves the serve running, as on Android.
            if !servesAfterClose, isOffered(session.state) { SendCenter.shared.cancel() }
            session.close()
        case .fix:
            guard case .blocked(let problem) = session.state else { return session.retry() }
            switch problem {
            case .permissionMissing:
                askForBluetooth { [weak session] in session?.retry() }
            case .permissionRefused, .bluetoothOff, .locationOff:
                if let openSettings {
                    fixing = true
                    openSettings()
                } else {
                    session.retry()
                }
            }
        }
    }

    /// The system's Bluetooth prompt, which a central manager raises as it is made. The
    /// answer changes the authorization; `then` runs once it has, or after half a minute.
    private var asker: CBCentralManager?
    private func askForBluetooth(then: @escaping () -> Void) {
        asker = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        Task { [weak self] in
            for _ in 0..<60 where CBManager.authorization == .notDetermined {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            self?.asker = nil
            await self?.bleRadio?.ready()
            then()
        }
    }

    @objc private func tappedToClose() {
        if model.editor != nil { return }
        session?.close()
    }

    // MARK: - Leaving the sheet

    /// A tap above the sheet or a swipe down: the share closes, unless the field is up.
    func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
        model.editor == nil && !demo
    }

    /// The system took the sheet away: the share closes with it, as a tap on Android's scrim does.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !finished else { return }
        finished = true
        leaveSession()
        removeProvided(request.files)
        trace("dismissed by the user")
        onFinished?()
    }

    /// VoiceOver's escape, as Android's Back: the edit is dropped, or else the share closes.
    override func accessibilityPerformEscape() -> Bool {
        if demo { return false }
        if model.editor != nil { cancelEdit() } else if let session { session.close() } else { finish() }
        return true
    }

    /// The user went to another app. What is typed may be a secret, so it does not wait in a
    /// sheet nobody is looking at.
    @objc private func left() {
        if fixing { return }
        if model.editor != nil { finish() } else { session?.close() }
    }

    @objc private func back() {
        guard fixing else { return }
        fixing = false
        session?.retry()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        leaveSession()
        removeProvided(request.files)
        view.endEditing(true)
        // In the extension's card nothing is dismissed here: a dismiss would pass up to the
        // extension itself, which would leave the screen without ending its request, and the
        // sharing app's share sheet would stay up. Ending the request closes both.
        guard !inCard, presentingViewController != nil else {
            trace("finished")
            onFinished?()
            return
        }
        // UIKit drops a dismiss asked for while the sheet is still coming up or being dragged:
        // it waits for that to end.
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in self.dismissFinished() }
        } else {
            dismissFinished()
        }
    }

    private func dismissFinished() {
        guard presentingViewController != nil, !isBeingDismissed else {
            trace("finished")
            onFinished?()
            return
        }
        dismiss(animated: true) {
            trace("finished")
            self.onFinished?()
        }
    }

    private func senderName() -> String { UIDevice.current.name }

    private func radio() -> any Radio {
        #if DEBUG && !APP_EXTENSION
        if FakeRadio.requested { return FakeRadio() }
        #endif
        let made = BleRadio(from: senderName())
        bleRadio = made
        return made
    }

    /// The radio of the share on screen, to learn its power state after Allow.
    private weak var bleRadio: BleRadio?
    #if DEBUG && !APP_EXTENSION
    private var benchSent = false
    #endif
}

/// Debug builds write what the sheet does to stderr, beside the Bluetooth lines.
func trace(_ line: @autoclosure () -> String) {
    #if DEBUG
    fputs("sidepass: +\(Int(Date().timeIntervalSince(traceStart) * 1000)) \(line())\n", stderr)
    #endif
}

/// When the process began tracing: `trace` lines carry milliseconds since then.
private let traceStart = Date()
