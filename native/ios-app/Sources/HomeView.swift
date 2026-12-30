import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What the app opens on: send files or what was copied, and see whether this phone is
/// receiving. The send itself is the share sheet, so a send from here looks and behaves like
/// a share from any other app.
struct HomeView: View {
    @ObservedObject private var receive = ReceiveCenter.shared
    @ObservedObject private var sending = SendCenter.shared
    @State private var notice: String?
    @State private var pickingFiles = false
    @State private var background = ReceivePrefs.background
    @State private var pairCodeHidden = false
    @Environment(\.scenePhase) private var phase
    private let words: Words = BundleWords.user

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: "Sidepass")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(Palette.ink)
                        .accessibilityAddTraits(.isHeader)

                    HStack(spacing: 10) {
                        Tile(title: words.text("home_files"), icon: "doc.fill", spoken: words.text("home_send_files")) { pickingFiles = true }
                        Tile(title: words.text("home_photos"), icon: "photo.fill", spoken: words.text("home_send_photos")) { pickPhotos() }
                        Tile(
                            title: words.text("home_paste"),
                            icon: "doc.on.clipboard.fill",
                            spoken: words.text("ios_home_paste_spoken"),
                            hint: words.text("ios_home_paste_hint"),
                            hold: typeInstead
                        ) { pasteTapped() }
                    }
                    .padding(.top, 24)

                    if let notice {
                        Text(notice)
                            .font(.system(size: 14))
                            .foregroundColor(Palette.warn)
                            .padding(.top, 10)
                            .accessibilityAddTraits(.updatesFrequently)
                    }

                    progress

                    receiveCard.padding(.top, 24)
                    receiveFootnote.padding(.top, 8)

                    if V3Store.pairs != nil {
                        NavigationLink {
                            PairsView()
                        } label: {
                            HStack {
                                Text(words.text("pairs_title"))
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(Palette.ink)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(Palette.inkSoft)
                            }
                            .frame(minHeight: 48)
                        }
                        .padding(.top, 12)
                    }

                    Spacer(minLength: 24)

                    Text(words.text("home_share_note"))
                        .font(.system(size: 13))
                        .foregroundColor(Palette.inkSoft)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 24)
                .padding(.top, 40)
                .padding(.bottom, 16)
                .frame(minHeight: UIScreen.main.bounds.height - 80, alignment: .top)
            }
            .background(Palette.page.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            // A device pairing with this phone: the code to type there. Closing only hides it.
            .alert(
                receive.pairCode.map { words.text("v3_pair_title", $0.from) } ?? "",
                isPresented: Binding(get: { receive.pairCode != nil && !pairCodeHidden }, set: { if !$0 { pairCodeHidden = true } }),
                presenting: receive.pairCode
            ) { _ in
                Button(words.text("cancel"), role: .destructive) { receive.cancelPairing() }
                Button(words.text("close"), role: .cancel) {}
            } message: { pair in
                Text(words.text("v3_pair_body", pair.code, pair.from))
            }
            .onChange(of: receive.pairCode) { _ in pairCodeHidden = false }
        }
        .onAppear {
            receive.inFront = phase != .background
            #if DEBUG
            ShareBench.startIfAsked()
            #endif
        }
        // This phone receives while this screen is in front, and after that only if the switch
        // says so. Inactive is still in front, as Android stops only in onStop: Control Center,
        // the app switcher or a system alert over the app leave receiving on.
        .onChange(of: phase) { now in
            receive.inFront = now != .background
            if now == .active { background = ReceivePrefs.background }
        }
        .onOpenURL { url in openShareURL(url) }
        // Android's polite live regions: the notice, and the reason receiving stopped.
        .onChange(of: notice) { text in
            if let text { UIAccessibility.post(notification: .announcement, argument: text) }
        }
        .onChange(of: cantReceiveReason) { reason in
            if let reason { UIAccessibility.post(notification: .announcement, argument: reason) }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { sendFiles(urls, names: nil) }
        }
        .alert(
            receive.opened?.title ?? "",
            isPresented: Binding(get: { receive.opened != nil }, set: { if !$0 { receive.opened = nil } }),
            presenting: receive.opened
        ) { prompt in
            Button(words.text("ignore"), role: .cancel) { receive.answerOpened(.ignore) }
            if prompt.canAccept { Button(words.text("accept")) { receive.answerOpened(.copy) } }
            if prompt.canCopy { Button(words.text("copy")) { receive.answerOpened(.copy) } }
            if prompt.canOpen { Button(words.text("open")) { receive.answerOpened(.open) } }
        } message: { prompt in
            Text(prompt.lines.joined(separator: "\n"))
        }
    }

    // MARK: - Receiving

    private var cantReceiveReason: String? {
        if case .notReceiving(let reason, _) = panel { return reason }
        return nil
    }

    private var panel: ReceivePanel {
        presentReceive(
            words, receive.mode, name: receive.receiver?.name, key: receive.receiver?.key, bluetoothOff: receive.bluetoothOff
        )
    }

    private var receiveCard: some View {
        VStack(spacing: 0) {
            if case .notReceiving(_, let fix) = panel {
                HStack(spacing: 12) {
                    Circle().fill(Palette.warn).frame(width: 9, height: 9).accessibilityHidden(true)
                    Text(words.text("home_cant_receive"))
                        .font(.system(size: 16))
                        .foregroundColor(Palette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                        .accessibilityAddTraits(.isHeader)
                    if let fix {
                        Button(fix) { receive.allow() }
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Palette.blue)
                            .frame(minHeight: 48)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .frame(minHeight: 56)
                Palette.line.frame(height: 1)
            }
            Toggle(isOn: Binding(get: { background }, set: { keepReceiving($0) })) {
                Text(words.text("home_receive_background"))
                    .font(.system(size: 16))
                    .foregroundColor(Palette.ink)
            }
            .tint(Palette.ok)
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
        }
        .card()
    }

    @ViewBuilder private var receiveFootnote: some View {
        let identity: ReceivePanel.Identity? = { if case .receiving(let id) = panel { return id } else { return nil } }()
        let reason: String? = { if case .notReceiving(let reason, _) = panel { return reason } else { return nil } }()
        if let text = identity?.shown ?? reason {
            HStack(spacing: 3) {
                if identity != nil {
                    BreathingDot(breathing: phase == .active).padding(.leading, -5)
                }
                Text(text)
                    .font(.system(size: 13))
                    .foregroundColor(Palette.inkSoft)
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(identity?.spoken ?? text)
            }
            .padding(.horizontal, 16)
        }
    }

    private func keepReceiving(_ on: Bool) {
        background = on
        ReceivePrefs.background = on
        if on, receive.mode != .on { receive.allow() }
        receive.sync()
    }

    /// Android shows these in notifications, which on iOS cannot show progress.
    @ViewBuilder private var progress: some View {
        if let note = sending.note {
            ProgressCard(title: note.title, text: note.text, permille: note.permille, cancelLabel: words.text("cancel"), cancel: { sending.cancel() })
                .padding(.top, 16)
        }
        if let fetch = receive.fetchProgress {
            ProgressCard(
                title: words.text("receiving_from", fetch.from),
                text: fetch.total > 0 ? words.text("progress_of", bytes(fetch.done), bytes(fetch.total)) : words.text("keep_radios_on"),
                permille: fetch.total > 0 ? Int(fetch.done * 1000 / fetch.total) : nil,
                cancelLabel: "",
                cancel: nil
            )
            .padding(.top, 16)
        }
    }

    // MARK: - Sending

    /// The clipboard is read on this tap and at no other time: reading it shows the paste
    /// notice, and what is on it may be a secret.
    private func pasteTapped() {
        let board = UIPasteboard.general
        // Password managers mark what they copy as concealed.
        let sensitive = board.contains(pasteboardTypes: ["org.nspasteboard.ConcealedType"])
        switch paste(board.string, sensitive: sensitive) {
        case .copied(let text, let sensitive):
            notice = nil
            SheetPresenter.present(ShareRequest(text: text, sensitive: sensitive))
        case .empty:
            typeInstead()
        }
    }

    /// Nothing was copied, or Paste was held: the sheet opens on its field.
    private func typeInstead() {
        notice = nil
        SheetPresenter.present(ShareRequest(type: true))
    }

    /// What a picker returned. Backing out of the picker returns nothing, and then nothing happens.
    private func sendFiles(_ urls: [URL], names: [String?]?) {
        guard !urls.isEmpty else { return }
        notice = nil
        SheetPresenter.present(ShareRequest(files: urls, fileNames: names))
    }

    /// UIKit's picker, not SwiftUI's: only it tells the photo's own name, so the PC saves
    /// IMG_1234.HEIC and not a temporary file's name.
    private func pickPhotos() {
        PhotoPicking.shared.show { providers in
            Task { await sendPhotos(providers) }
        }
    }

    private func sendPhotos(_ providers: [NSItemProvider]) async {
        trace("photos: loading \(providers.count)")
        var urls: [URL] = []
        for provider in providers {
            if let url = await copyProvided(provider) {
                urls.append(url)
                trace("photos: loaded \(url.lastPathComponent)")
            } else {
                trace("photos: failed \(provider.registeredTypeIdentifiers)")
            }
        }
        guard !urls.isEmpty else {
            notice = words.text("ios_photos_unreadable")
            return
        }
        sendFiles(urls, names: nil)
    }

    /// `bledrop-share://send?text=…`, and `&secret=1` to open it as a secret, as Android's
    /// `EXTRA_SECRET`. Any app can open it; the PC's Accept prompt is the gate, as for any sender.
    private func openShareURL(_ url: URL) {
        guard url.scheme == "bledrop-share" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        let text = value("text")
        let secret = value("secret") == "1"
        SheetPresenter.present(ShareRequest(text: text, secret: secret, type: text?.isEmpty ?? true))
    }
}

/// A tile on the home screen. Pressed, it sinks a little and springs back.
///
/// A real `Button`, so a tap is never lost to the scroll view around it. Paste's hold is a
/// long press beside it; the release that ends a hold is not also a tap.
private struct Tile: View {
    let title: String
    let icon: String
    let spoken: String
    var hint: String?
    var hold: (() -> Void)?
    let tap: () -> Void
    @State private var held = false

    var body: some View {
        Button {
            if held {
                held = false
                return
            }
            feel(.tap)
            tap()
        } label: {
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundColor(Palette.blue)
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(Palette.blueTint))
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(Palette.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 96)
            .card(radius: 20)
            .contentShape(Rectangle())
        }
        // A new press forgets the last hold: the release that ended a hold may never come back
        // here, with the sheet put over the tile while the finger was still down.
        .buttonStyle(TilePress(pressed: { held = false }))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                guard let hold else { return }
                held = true
                feel(.tap)
                hold()
            },
            including: hold == nil ? .subviews : .all
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityHint(hint ?? "")
        .accessibilityAction { tap() }
        // Only Paste has a hold, as only Android's Paste has a long-click.
        .accessibilityActions {
            if let hold {
                Button(BundleWords.user.text("ios_type_instead"), action: hold)
            }
        }
    }
}

private struct ProgressCard: View {
    let title: String
    let text: String
    let permille: Int?
    let cancelLabel: String
    let cancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 15, weight: .medium)).foregroundColor(Palette.ink).lineLimit(2)
                    Text(text).font(.system(size: 13)).foregroundColor(Palette.inkSoft)
                }
                Spacer()
                if let cancel {
                    Button(cancelLabel, action: cancel)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(Palette.blue)
                        .frame(minHeight: 44)
                }
            }
            if let permille {
                ProgressView(value: Double(permille), total: 1000).tint(Palette.blue)
            } else {
                ProgressView().progressViewStyle(.linear).tint(Palette.blue)
            }
        }
        .padding(16)
        .card()
        .accessibilityElement(children: .combine)
    }
}

/// A photo or video as a file of its own, under the name it has in the library.
/// The system photo picker, shown from UIKit. Up to 50 photos and videos, as Android's picker.
@MainActor
final class PhotoPicking: NSObject, PHPickerViewControllerDelegate {
    static let shared = PhotoPicking()
    private var picked: (([NSItemProvider]) -> Void)?

    func show(_ picked: @escaping ([NSItemProvider]) -> Void) {
        guard let top = SheetPresenter.topController() else { return }
        var config = PHPickerConfiguration()
        config.selectionLimit = 50
        config.filter = .any(of: [.images, .videos])
        // The original file, as Android sends it, not one converted for compatibility.
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        self.picked = picked
        top.present(picker, animated: true)
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        Task { @MainActor in
            picker.dismiss(animated: true)
            let done = self.picked
            self.picked = nil
            // Backing out of the picker returns nothing, and then nothing happens.
            if !results.isEmpty { done?(results.map(\.itemProvider)) }
        }
    }
}

/// Shows the share sheet over whatever is on screen. A share that arrives while one is up
/// replaces it, as on Android.
@MainActor
enum SheetPresenter {
    private static weak var current: SheetController?

    static func present(_ request: ShareRequest) {
        // Only a sheet still on screen takes the new share. One that finished may live on a
        // moment (a task still holds it), and a share handed to it would run unseen.
        if let current, !current.isFinished, current.presentingViewController != nil {
            current.replace(with: request)
            return
        }
        guard let top = topController() else {
            trace("present: no window")
            return
        }
        // A picker still closing cannot present, and UIKit drops the sheet without a word.
        // Wait for it to finish, then present over what is left.
        if top.isBeingDismissed || top.isBeingPresented || top.transitionCoordinator != nil {
            trace("present: waiting for \(type(of: top)) to settle")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { present(request) }
            return
        }
        trace("present: over \(type(of: top))")
        let sheet = SheetController(request: request, servesAfterClose: true)
        sheet.openSettings = { ReceiveCenter.shared.openSettings() }
        // The sheet takes itself away, or the user did.
        sheet.onFinished = { [weak sheet] in
            if current === sheet { current = nil }
        }
        current = sheet
        // Receiving goes on behind the sheet, as on Android: the home is still in front.
        top.present(sheet, animated: true)
    }

    static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        // A controller on its way out is not the top: the next one presents over its presenter.
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

private struct TilePress: ButtonStyle {
    let pressed: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { down in
                if down { pressed() }
            }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(
                configuration.isPressed ? .easeOut(duration: 0.08) : .spring(response: 0.18, dampingFraction: 0.5),
                value: configuration.isPressed
            )
    }
}
