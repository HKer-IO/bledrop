import AppKit
import Foundation

/// SPEC section 2: advertise only while a user can answer a prompt.
@MainActor
final class WantReceive {
    var switchOn: Bool {
        didSet { UserDefaults.standard.set(switchOn, forKey: Self.switchKey); notify() }
    }

    private(set) var sessionLocked = false
    /// True when notifications are allowed or the alert fallback can prompt.
    private(set) var canPrompt = false
    private var observers: [NSObjectProtocol] = []
    var onChange: (() -> Void)?

    static let switchKey = "receiveEnabled"

    var value: Bool {
        switchOn && !sessionLocked && canPrompt
    }

    init() {
        if UserDefaults.standard.object(forKey: Self.switchKey) != nil {
            switchOn = UserDefaults.standard.bool(forKey: Self.switchKey)
        } else if UserDefaults.standard.bool(forKey: "didFirstRun") {
            // Upgrade: previous default was on when the key was never written.
            switchOn = true
        } else {
            // First install: SPEC §10 / docs/desktop.md opt-in.
            switchOn = false
        }
        let center = DistributedNotificationCenter.default()
        observers = [
            center.addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.sessionLocked = true
                    self?.notify()
                }
            },
            center.addObserver(
                forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.sessionLocked = false
                    self?.notify()
                }
            },
        ]
    }

    func setCanPrompt(_ allowed: Bool) {
        canPrompt = allowed
        notify()
    }

    private func notify() { onChange?() }

    deinit {
        let center = DistributedNotificationCenter.default()
        for o in observers { center.removeObserver(o) }
    }
}
