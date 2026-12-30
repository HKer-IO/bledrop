import AppKit
import BledropProtocol

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var lock: ReceiveLock?
    private var want: WantReceive!
    private var prompter: NotificationPrompter!
    private var receive: ReceiveController!
    private var send: SendController!
    private var status: StatusItemController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        setlinebuf(stderr)
        NSApp.setActivationPolicy(.accessory)

        let lock = ReceiveLock()
        do {
            try lock.acquire()
            self.lock = lock
        } catch {
            let alert = NSAlert()
            alert.messageText = "Sidepass is already running"
            alert.informativeText = error.localizedDescription
            _ = alert.runOnPointerScreen()
            NSApp.terminate(nil)
            return
        }

        let identity: Identity
        do {
            identity = try IdentityStore.loadOrCreate()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't load Sidepass's keys"
            alert.informativeText = error.localizedDescription
            _ = alert.runOnPointerScreen()
            NSApp.terminate(nil)
            return
        }

        want = WantReceive()
        prompter = NotificationPrompter()
        prompter.configure()
        receive = ReceiveController(identity: identity, want: want, prompter: prompter)
        prompter.onAuthorizationChange = { [weak self] ok in
            guard let self else { return }
            self.want.setCanPrompt(ok)
            Task {
                await self.receive.reconcile()
                self.status.refresh()
            }
        }
        send = SendController(receive: receive, prompter: prompter)
        status = StatusItemController(receive: receive, want: want, send: send)

        Task { await self.bootstrap() }
    }

    private func bootstrap() async {
        let firstRun = !UserDefaults.standard.bool(forKey: "didFirstRun")
        if firstRun {
            showFirstRun()
            UserDefaults.standard.set(true, forKey: "didFirstRun")
        }
        let canPrompt = await prompter.preparePrompting()
        want.setCanPrompt(canPrompt)
        fputs("bledrop: bootstrap canPrompt=\(canPrompt) key=\(receive.fingerprint)\n", stderr)
        await receive.reconcile()
        status.refresh()
    }

    private func showFirstRun() {
        let alert = NSAlert()
        alert.messageText = "Receive from your phone?"
        alert.informativeText =
            "Phones nearby can send links, text, secrets, and files to this Mac. Each one arrives as a notification."
        let inApps = Bundle.main.bundlePath.hasPrefix("/Applications")
        let loginBox = NSButton(
            checkboxWithTitle: inApps ? "Start at login" : "Start at login (move Sidepass to Applications first)",
            target: nil,
            action: nil
        )
        loginBox.state = .off
        loginBox.isEnabled = inApps
        alert.accessoryView = loginBox
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Not Now")
        if alert.runOnPointerScreen() == .alertFirstButtonReturn {
            want.switchOn = true
        }
        if loginBox.state == .on {
            status.setStartAtLogin(true)
        }
    }
}
