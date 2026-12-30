import AppKit

extension NSWindow {
    /// Brings the app forward with this window centered on the screen under the pointer. Call
    /// before `runModal`, which otherwise centers it on the main screen, maybe another display,
    /// and an accessory app's window can open behind the app in front.
    func showOnPointerScreen() {
        NSApp.activate(ignoringOtherApps: true)
        let pointer = NSEvent.mouseLocation
        if let area = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame {
            setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2))
        }
        makeKeyAndOrderFront(nil)
    }
}

extension NSAlert {
    func runOnPointerScreen() -> NSApplication.ModalResponse {
        layout()
        window.showOnPointerScreen()
        return runModal()
    }
}
