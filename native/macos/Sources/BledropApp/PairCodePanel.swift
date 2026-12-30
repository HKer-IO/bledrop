import AppKit

/// The code of a pairing request (`SPEC.md` §6), in a window that stays in front until
/// the pairing ends. A notification alone could go unseen: a Focus holds it back, and a banner
/// leaves after a few seconds while the code is still needed.
@MainActor
final class PairCodePanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private var cancel: (() -> Void)?
    private var closed = false

    init(from: String, code: String, cancel: @escaping () -> Void) {
        self.cancel = cancel
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 200),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "Pair with \(from)"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self

        let title = NSTextField(wrappingLabelWithString: "Type this code on \(from):")
        title.font = .systemFont(ofSize: 13)
        let digits = NSTextField(labelWithString: code)
        digits.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)
        digits.isSelectable = true
        digits.setAccessibilityLabel("Pairing code \(code.filter(\.isNumber).map(String.init).joined(separator: " "))")
        let note = NSTextField(wrappingLabelWithString: "Pair only with a device you have in front of you.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let button = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        button.keyEquivalent = "\u{1b}"

        let stack = NSStackView(views: [title, digits, note, button])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = NSView()
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
            title.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            note.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
        ])
        panel.setContentSize(stack.fittingSize)
    }

    /// In front, on the screen under the pointer, without taking the keyboard from the app in
    /// use: what is being typed there is not lost, and its Escape does not decline the pairing.
    func show() {
        let pointer = NSEvent.mouseLocation
        if let area = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.midY - panel.frame.height / 2))
        }
        panel.orderFrontRegardless()
    }

    /// The pairing ended: close without cancelling it.
    func close() {
        cancel = nil
        guard !closed else { return }
        closed = true
        panel.close()
    }

    @objc private func cancelPressed() {
        guard !closed else { return }
        closed = true
        panel.close()
    }

    /// Cancel, the close button or Escape: the receiver declines the pairing.
    func windowWillClose(_ notification: Notification) {
        closed = true
        let cancel = self.cancel
        self.cancel = nil
        cancel?()
    }
}
