import AppKit
import BledropProtocol
import UserNotifications

enum PromptAction: String {
    case ignore, copy, open, accept
}

@MainActor
final class NotificationPrompter: NSObject, UNUserNotificationCenterDelegate {
    static let categoryURL = "bledrop.url"
    /// A link that opens only because its sender is trusted (`SPEC.md` §9): Open is an action,
    /// and a click on the body copies it.
    static let categoryTrustedURL = "bledrop.url.trusted"
    static let categoryText = "bledrop.text"
    static let categoryTransfer = "bledrop.transfer"
    /// A v3 pairing code (`SPEC.md` §6): shown until the pairing ends; Cancel declines.
    nonisolated static let categoryPair = "bledrop.pair"
    private nonisolated static let cancelPair = "pair.cancel"

    struct PendingItem: Identifiable {
        let id: String
        let title: String
        let payload: String
        let canOpen: Bool
        let isTransfer: Bool
    }

    private var pending: [String: CheckedContinuation<(PromptAction, Bool), Never>] = [:]
    private var pendingItems: [String: PendingItem] = [:]
    private var ignoreTimes: [Date] = []
    private(set) var pausedUntil: Date?
    private var authPoll: Task<Void, Never>?
    private var pairCancels: [String: () -> Void] = [:]
    private var pairPanels: [String: PairCodePanel] = [:]

    var onAuthorizationChange: ((Bool) -> Void)?
    var onPauseChange: (() -> Void)?
    /// Fires when a prompt is posted or finished (menu bar “Incoming”).
    var onPendingChange: (() -> Void)?

    var isPaused: Bool {
        if let until = pausedUntil, until > Date() { return true }
        if pausedUntil != nil { pausedUntil = nil }
        return false
    }

    var pendingCount: Int { pending.count }

    var pendingList: [PendingItem] {
        pendingItems.values.sorted { $0.id < $1.id }
    }

    var pendingSummary: String? {
        let items = pendingList
        guard !items.isEmpty else { return nil }
        if items.count == 1 { return "Incoming: \(items[0].title)" }
        return "Incoming: \(items.count) messages"
    }

    /// Resolve a prompt from the menu bar when the system banner is hidden.
    func resolveFromMenu(id: String, action: PromptAction) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        finish(id, action, timedOut: false)
    }

    func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let ignore = UNNotificationAction(
            identifier: PromptAction.ignore.rawValue,
            title: "Ignore",
            options: []
        )
        let copy = UNNotificationAction(
            identifier: PromptAction.copy.rawValue,
            title: "Copy",
            options: []
        )
        let open = UNNotificationAction(
            identifier: PromptAction.open.rawValue,
            title: "Open",
            options: []
        )
        let accept = UNNotificationAction(
            identifier: PromptAction.accept.rawValue,
            title: "Accept",
            options: []
        )
        // Action order: preferred action first. Body tap (default) is Open for URL,
        // Copy for a trusted-only link, text and secret, Accept for transfer.
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.categoryURL,
                actions: [open, copy, ignore],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            UNNotificationCategory(
                identifier: Self.categoryTrustedURL,
                actions: [open, copy, ignore],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            UNNotificationCategory(
                identifier: Self.categoryText,
                actions: [copy, ignore],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            UNNotificationCategory(
                identifier: Self.categoryTransfer,
                actions: [accept, ignore],
                intentIdentifiers: [],
                options: [.customDismissAction]
            ),
            UNNotificationCategory(
                identifier: Self.categoryPair,
                actions: [UNNotificationAction(identifier: Self.cancelPair, title: "Cancel", options: [])],
                intentIdentifiers: [],
                // No dismiss action: clearing the notification leaves the code's window, and the
                // pairing, as they are.
                options: []
            ),
        ])
    }

    /// Asks for Notifications permission the first time. Never opens System Settings: a launch
    /// at login must not put up a window. Never uses an NSAlert for message prompts.
    func preparePrompting() async -> Bool {
        if await isAuthorized() {
            fputs("bledrop: notifications authorized\n", stderr)
            return true
        }

        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        fputs("bledrop: notification auth=\(settings.authorizationStatus.rawValue)\n", stderr)

        if settings.authorizationStatus == .notDetermined {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            do {
                let ok = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                fputs("bledrop: requestAuthorization → \(ok)\n", stderr)
            } catch {
                fputs("bledrop: notification auth error: \(error)\n", stderr)
            }
            NSApp.setActivationPolicy(.accessory)
            if await isAuthorized() { return true }
        }

        startAuthPoll()
        return false
    }

    /// The menu's Turn On Notifications…, the only way System Settings opens.
    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? "org.bledrop.Bledrop"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
        startAuthPoll()
    }

    /// With `secret`, Copy marks the text for clipboard managers as concealed and transient
    /// (nspasteboard.org): not shown, not kept in their history.
    func prompt(_ view: PromptView, payload: String, isTransfer: Bool = false, secret: Bool = false) async -> PromptAction {
        if isPaused { return .ignore }

        guard await isAuthorized() else {
            onAuthorizationChange?(false)
            startAuthPoll()
            return .ignore
        }

        let (action, timedOut) = await notificationPrompt(view, payload: payload, isTransfer: isTransfer)
        switch action {
        case .ignore:
            // Timeouts are not user ignores — don't auto-pause from them.
            if !timedOut { noteIgnore() }
        case .copy:
            Self.copy(payload, secret: secret)
        case .open:
            guard Self.mayOpen(view, payload), let url = URL(string: payload) else { break }
            NSWorkspace.shared.open(url)
        case .accept:
            // Transfer Accept: ReceiveController fetches after this returns.
            break
        }
        return action
    }

    /// The markers clipboard managers honour (nspasteboard.org): ConcealedType, shown masked or
    /// not at all; TransientType, not recorded. Other platforms mark a secret the same way:
    /// `wl-copy --sensitive`, Android's IS_SENSITIVE, iOS `.localOnly`.
    nonisolated static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    nonisolated static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Puts `text` on the clipboard; a secret with the concealed and transient markers.
    static func copy(_ text: String, secret: Bool, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if secret {
            pasteboard.setData(Data(), forType: concealed)
            pasteboard.setData(Data(), forType: transient)
        }
    }

    /// Whether Open may open `payload`, checked again when it is chosen: a link that opens only
    /// because its sender is trusted against the trusted-sender allowlist (`SPEC.md` §7.2),
    /// any other against the standard one.
    static func mayOpen(_ view: PromptView, _ payload: String) -> Bool {
        guard view.open else { return false }
        return view.openExplicit ? trustedOpen(payload) != nil : isOpenableURL(payload)
    }

    static func category(for view: PromptView, isTransfer: Bool) -> String {
        if isTransfer { return categoryTransfer }
        if view.open { return view.openExplicit ? categoryTrustedURL : categoryURL }
        return categoryText
    }

    /// What a click on the notification body does in `category`. Nonisolated: the response
    /// callback is.
    nonisolated static func bodyAction(_ category: String) -> PromptAction {
        switch category {
        case "bledrop.url": return .open
        case "bledrop.transfer": return .accept
        default: return .copy
        }
    }

    /// A click on the toast shows `reveal` in Finder.
    func tell(_ title: String, _ body: String = "", reveal files: [URL] = []) {
        let note = UNMutableNotificationContent()
        note.title = title
        note.body = body
        if !files.isEmpty { note.userInfo = [Self.revealKey: files.map(\.path)] }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: note, trigger: nil)
        )
    }

    private nonisolated static let revealKey = "reveal"

    /// A pairing code, up until `endPairCode(id)`. Cancel or dismissing it calls `cancel`.
    /// The code shows in a window in front until the pairing ends, and in a notification for a
    /// Mac nobody is looking at.
    func showPairCode(id: String, from: String, code: String, cancel: @escaping () -> Void) {
        // A window still open for this id would be left behind, and closing it later would
        // decline this pairing.
        pairPanels.removeValue(forKey: id)?.close()
        pairCancels[id] = { [weak self] in
            self?.endPairCode(id: id)
            cancel()
        }
        let panel = PairCodePanel(from: from, code: code) { [weak self] in
            self?.pairCancels.removeValue(forKey: id)?()
        }
        pairPanels[id] = panel
        panel.show()
        let note = UNMutableNotificationContent()
        note.title = "\(from) wants to pair"
        note.body = "Type \(code) on \(from). Pair only with a device you have in front of you."
        note.categoryIdentifier = Self.categoryPair
        // As a message's prompt: a Focus lets it through as a banner.
        note.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: note, trigger: nil)) { error in
            if let error { fputs("bledrop: pairing code notification failed: \(error)\n", stderr) }
        }
    }

    /// The pairing ended, or was cancelled here: the window and the notification go.
    func endPairCode(id: String) {
        pairCancels[id] = nil
        if let panel = pairPanels.removeValue(forKey: id) {
            panel.close()
            fputs("bledrop: pairing code \(id) closed\n", stderr)
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }

    /// Watches for Notifications being allowed, for two minutes from now.
    func startAuthPoll() {
        authPoll?.cancel()
        authPoll = Task { [weak self] in
            for _ in 0..<60 {
                guard let self, !Task.isCancelled else { return }
                if await self.isAuthorized() {
                    fputs("bledrop: notifications authorized (poll)\n", stderr)
                    self.onAuthorizationChange?(true)
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func isAuthorized() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    private func notificationPrompt(
        _ view: PromptView,
        payload: String,
        isTransfer: Bool
    ) async -> (PromptAction, timedOut: Bool) {
        let id = UUID().uuidString
        let content = notificationContent(for: view, isTransfer: isTransfer)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)

        return await withCheckedContinuation { (cont: CheckedContinuation<(PromptAction, Bool), Never>) in
            pending[id] = cont
            pendingItems[id] = PendingItem(
                id: id,
                title: view.title,
                payload: payload,
                canOpen: Self.mayOpen(view, payload),
                isTransfer: isTransfer
            )
            onPendingChange?()
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    fputs("bledrop: notification add failed: \(error)\n", stderr)
                    Task { @MainActor in self.finish(id, .ignore, timedOut: false) }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(PromptModel.timeoutSeconds) * 1_000_000_000)
                self.finish(id, .ignore, timedOut: true)
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
            }
        }
    }

    func pause(minutes: Int = 15) {
        pausedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        onPauseChange?()
    }

    func resume() {
        pausedUntil = nil
        ignoreTimes = []
        onPauseChange?()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let id = response.notification.request.identifier
        let category = response.notification.request.content.categoryIdentifier
        if category == Self.categoryPair {
            // Only Cancel declines; a click brings the window forward.
            let cancel = response.actionIdentifier == Self.cancelPair
            Task { @MainActor in
                if cancel {
                    self.pairCancels.removeValue(forKey: id)?()
                } else {
                    // A click on the notification brings the code's window forward.
                    self.pairPanels[id]?.show()
                }
                completionHandler()
            }
            return
        }
        let reveal = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? (response.notification.request.content.userInfo[Self.revealKey] as? [String])?.map { URL(fileURLWithPath: $0) }
            : nil
        let action: PromptAction
        switch response.actionIdentifier {
        case PromptAction.copy.rawValue:
            action = .copy
        case PromptAction.open.rawValue:
            action = .open
        case PromptAction.accept.rawValue:
            action = .accept
        case UNNotificationDismissActionIdentifier:
            action = .ignore
        case UNNotificationDefaultActionIdentifier:
            // Banner/body: Open for links, Accept for transfer, Copy for a trusted-only
            // link, text and secret.
            action = Self.bodyAction(category)
        default:
            action = .ignore
        }
        Task { @MainActor in
            if let reveal { NSWorkspace.shared.activateFileViewerSelecting(reveal) }
            self.finish(id, action, timedOut: false)
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    /// Map shared prompt fields into a compact banner (title / subtitle / body).
    private func notificationContent(
        for view: PromptView,
        isTransfer: Bool
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = view.title
        content.sound = .default
        content.categoryIdentifier = Self.category(for: view, isTransfer: isTransfer)
        // Break through Focus / Delivery Summaries when possible.
        content.interruptionLevel = .timeSensitive
        content.relevanceScore = 1

        if let site = view.site {
            content.subtitle = site
            let path = urlPath(preview: view.preview, site: site)
            if view.open {
                // A trusted link's lines (not encrypted, local network, sender key) before the path.
                content.body = (Self.linkLines(view) + [truncate(path, 160)]).joined(separator: "\n")
            } else {
                content.body = "Site name too long to show."
            }
        } else {
            // Advisory lines before preview (e.g. secret first-trust ML-DSA fingerprint).
            var lines: [String] = []
            for line in view.bodyLines {
                if line == view.preview { break }
                lines.append(line)
            }
            lines.append(truncate(view.preview, 200))
            if view.truncated {
                lines.append("\(view.chars) characters, \(view.lines) lines")
            }
            content.body = lines.joined(separator: "\n")
        }
        return content
    }

    /// The lines between a link's site and its preview.
    static func linkLines(_ view: PromptView) -> [String] {
        Array(view.bodyLines.dropFirst().prefix { $0 != view.preview })
    }

    /// Path + query + fragment for the subtitle/site line (avoid repeating the host).
    private func urlPath(preview: String, site: String) -> String {
        for scheme in ["https://", "http://"] {
            let prefix = scheme + site
            if preview.hasPrefix(prefix) {
                let rest = String(preview.dropFirst(prefix.count))
                return rest.isEmpty ? "/" : rest
            }
        }
        return preview
    }

    private func truncate(_ text: String, _ maxScalars: Int) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > maxScalars else { return text }
        return String(String.UnicodeScalarView(scalars.prefix(maxScalars - 1))) + "…"
    }

    private func finish(_ id: String, _ action: PromptAction, timedOut: Bool) {
        guard let cont = pending.removeValue(forKey: id) else { return }
        pendingItems.removeValue(forKey: id)
        onPendingChange?()
        cont.resume(returning: (action, timedOut))
    }

    private func noteIgnore() {
        let now = Date()
        ignoreTimes.append(now)
        ignoreTimes = ignoreTimes.filter { now.timeIntervalSince($0) <= 30 }
        if ignoreTimes.count >= 3 {
            pause(minutes: 15)
            let note = UNMutableNotificationContent()
            note.title = "Receiving paused"
            note.body = "Paused for 15 minutes after three ignored messages. Resume from the menu bar."
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "pause", content: note, trigger: nil)
            )
        }
    }
}
