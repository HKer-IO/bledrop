import AppKit
import ServiceManagement

/// The menu's first row: the one state most worth knowing now, most urgent first.
enum Headline {
    case sending(String)
    case incoming(String)
    case paused
    case receiving(as: String)
    case off
    case locked
    case notificationsOff
    case fault(ReceiveFault)
    case starting

    var title: String {
        switch self {
        case .sending(let activity): activity
        case .incoming(let summary): summary
        case .paused: "Paused"
        case .receiving(let name): "Receiving as \(name)"
        case .off: "Receive is off"
        case .locked: "Screen locked"
        case .notificationsOff: "Notifications are off"
        case .fault(let fault): fault.text
        case .starting: "Starting…"
        }
    }
}

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private let menu = NSMenu()
    private let receive: ReceiveController
    private let want: WantReceive
    private let send: SendController
    /// Option was held as the menu opened.
    private var showKey = false
    /// SMAppService's answer, read when the menu opens.
    private var loginOn = false

    init(receive: ReceiveController, want: WantReceive, send: SendController) {
        self.receive = receive
        self.want = want
        self.send = send
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.button?.image = Self.statusImage()
            ?? NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)
        menu.delegate = self
        item.menu = menu
        receive.onStatusChange = { [weak self] in self?.refresh() }
        receive.prompter.onPendingChange = { [weak self] in self?.refresh() }
        send.onChange = { [weak self] in self?.refresh() }
        readLoginItem()
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        showKey = NSEvent.modifierFlags.contains(.option)
        readLoginItem()
        if !want.canPrompt { receive.prompter.startAuthPoll() }
        refresh()
    }

    private var headline: Headline {
        if let activity = send.activity { return .sending(activity) }
        if let incoming = receive.prompter.pendingSummary { return .incoming(incoming) }
        if receive.prompter.isPaused { return .paused }
        if receive.isAdvertising { return .receiving(as: receive.receiverName) }
        if !want.switchOn { return .off }
        if want.sessionLocked { return .locked }
        if !want.canPrompt { return .notificationsOff }
        if let fault = receive.fault { return .fault(fault) }
        return .starting
    }

    private func action(for headline: Headline) -> NSMenuItem? {
        switch headline {
        case .sending: row("Cancel", #selector(cancelSend(_:)))
        case .paused: row("Resume Receiving", #selector(resumePaused(_:)))
        case .notificationsOff: row("Turn On Notifications…", #selector(openNotificationSettings(_:)))
        case .fault(.bluetoothDenied): row("Open Bluetooth Settings…", #selector(openBluetoothSettings(_:)))
        default: nil
        }
    }

    /// Redraws the status item and refills the one menu in place, so an open menu stays live.
    func refresh() {
        let headline = headline
        if let button = item.button {
            button.toolTip = "\(headline.title)\nKey \(receive.fingerprint)"
            button.appearsDisabled = !receive.isAdvertising && !send.isBusy
            let n = receive.prompter.pendingCount
            // Icon-only is easy to miss when banners are suppressed by Focus.
            button.title = n == 0 ? "" : n == 1 ? "!" : "\(n)"
            button.imagePosition = n == 0 ? .imageOnly : .imageLeading
        }
        // A square item holds the icon alone: with the count beside it, both were clipped.
        item.length = receive.prompter.pendingCount == 0 ? NSStatusItem.squareLength : NSStatusItem.variableLength

        menu.removeAllItems()
        menu.addItem(header(headline.title))
        if let action = action(for: headline) { menu.addItem(action) }
        if showKey {
            let key = header("Key \(receive.fingerprint)")
            key.attributedTitle = NSAttributedString(
                string: key.title,
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)]
            )
            menu.addItem(key)
        }

        let xfers = receive.transfers.summaries
        if !xfers.isEmpty {
            menu.addItem(.separator())
            for line in xfers { menu.addItem(header(line)) }
        }

        let pending = receive.prompter.pendingList
        if !pending.isEmpty {
            menu.addItem(.separator())
            for p in pending {
                if p.canOpen {
                    menu.addItem(row("Open: \(p.title)", #selector(openPending(_:)), p.id))
                }
                if p.isTransfer {
                    menu.addItem(row("Accept: \(p.title)", #selector(acceptPending(_:)), p.id))
                } else {
                    menu.addItem(row(p.canOpen ? "Copy link" : "Copy: \(p.title)", #selector(copyPending(_:)), p.id))
                }
            }
        }

        menu.addItem(.separator())
        let recv = row("Receive from Phones", #selector(toggleReceive(_:)))
        recv.state = want.switchOn ? .on : .off
        menu.addItem(recv)
        let login = row("Start at Login", #selector(toggleLogin(_:)))
        login.state = loginOn ? .on : .off
        menu.addItem(login)
        let idle = !send.isBusy
        // One item, which follows a password manager's mark; with ⌥ held, as a secret whatever
        // the mark says.
        menu.addItem(row("Send Clipboard…", idle ? #selector(sendClipboard(_:)) : nil))
        let asSecret = row("Send Clipboard as Secret…", idle ? #selector(sendClipboardAsSecret(_:)) : nil)
        asSecret.keyEquivalentModifierMask = .option
        asSecret.isAlternate = true
        menu.addItem(asSecret)
        menu.addItem(row("Send Files…", idle ? #selector(sendFiles(_:)) : nil))
        let paired = NSMenuItem(title: "Paired Devices", action: nil, keyEquivalent: "")
        let list = NSMenu()
        for p in send.pairings {
            // Each device: whether its files are saved without asking, and Remove.
            let device = NSMenuItem(title: p.name, action: nil, keyEquivalent: "")
            let options = NSMenu()
            let auto = row("Accept Files Automatically", #selector(toggleAutoFiles(_:)), p.id)
            auto.state = p.autoFiles ? .on : .off
            auto.toolTip = "Files from \(p.name) are saved to Downloads without asking. Links and secrets still ask."
            options.addItem(auto)
            options.addItem(.separator())
            options.addItem(row("Remove \(p.name)…", #selector(unpair(_:)), p.id))
            device.submenu = options
            list.addItem(device)
        }
        if !send.pairings.isEmpty { list.addItem(.separator()) }
        list.addItem(row("Pair with a Device…", idle ? #selector(pairWithDevice(_:)) : nil))
        paired.submenu = list
        menu.addItem(paired)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Sidepass", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func row(_ title: String, _ action: Selector?, _ id: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = id
        return item
    }

    /// Template mark for the menu bar (follows light/dark appearance).
    private static func statusImage() -> NSImage? {
        // Prefer @2x asset; scale to menu-bar point size.
        let name = Bundle.main.url(forResource: "StatusItem@2x", withExtension: "png")
            ?? Bundle.main.url(forResource: "StatusItem", withExtension: "png")
        guard let url = name, let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }

    /// The system is the truth: the user may flip it in System Settings › Login Items. The
    /// `startAtLogin` default mirrors it for status.txt.
    private func readLoginItem() {
        loginOn = SMAppService.mainApp.status == .enabled
        UserDefaults.standard.set(loginOn, forKey: "startAtLogin")
    }

    func setStartAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        if !on {
            try? service.unregister()
        } else if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else if !Bundle.main.bundlePath.hasPrefix("/Applications") {
            receive.prompter.tell("Move Sidepass to Applications", "macOS starts apps at login only from Applications.")
        } else {
            do {
                try service.register()
            } catch {
                fputs("bledrop: login item register failed: \(error)\n", stderr)
                receive.prompter.tell("Couldn't turn on Start at Login", error.localizedDescription)
            }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
        readLoginItem()
        refresh()
    }

    @objc private func openPending(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        receive.prompter.resolveFromMenu(id: id, action: .open)
    }

    @objc private func copyPending(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        receive.prompter.resolveFromMenu(id: id, action: .copy)
    }

    @objc private func acceptPending(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        receive.prompter.resolveFromMenu(id: id, action: .accept)
    }

    @objc private func toggleReceive(_ sender: NSMenuItem) {
        want.switchOn.toggle()
        refresh()
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        setStartAtLogin(!loginOn)
    }

    @objc private func sendClipboardAsSecret(_ sender: NSMenuItem) {
        send.sendClipboardAsSecret()
    }

    @objc private func sendClipboard(_ sender: NSMenuItem) {
        send.sendClipboard()
    }

    @objc private func toggleAutoFiles(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        send.setAutoFiles(id, sender.state != .on)
    }

    @objc private func unpair(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        send.unpair(id)
    }

    @objc private func pairWithDevice(_ sender: NSMenuItem) {
        send.pairWithDevice()
    }

    @objc private func sendFiles(_ sender: NSMenuItem) {
        send.sendFiles()
    }

    @objc private func cancelSend(_ sender: NSMenuItem) {
        send.cancel()
    }

    @objc private func resumePaused(_ sender: NSMenuItem) {
        receive.prompter.resume()
        Task { await receive.reconcile() }
        refresh()
    }

    @objc private func openNotificationSettings(_ sender: NSMenuItem) {
        receive.prompter.openNotificationSettings()
    }

    @objc private func openBluetoothSettings(_ sender: NSMenuItem) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }
}
