import UIKit
import UniformTypeIdentifiers

/// System Share → Sidepass. Reads what the other app shared and shows the same sheet the app
/// shows, over the app that shared.
final class ShareViewController: UIViewController {
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(Palette.surface)
        // The extension ends with its sheet, so a send reports there and not in a notification.
        SendCenter.shared.reports = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await bootstrap() }
    }

    private func bootstrap() async {
        // iOS may keep the extension's process for the next share: copies an earlier one left.
        removeAllProvided()
        let request = await shared()
        let sheet = SheetController(request: request, servesAfterClose: false, inCard: true)
        sheet.onFinished = { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        // The system always shows a share extension in a card of its own, over the app that
        // shared. That card is the sheet here: the content goes in it, at its top.
        addChild(sheet)
        sheet.view.frame = view.bounds
        sheet.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(sheet.view)
        sheet.didMove(toParent: self)
    }

    /// What was shared. A share is text only when all of it is text or a web link, as Android
    /// takes text only from a `text/plain` share: a picture with a caption goes as the picture.
    private func shared() async -> ShareRequest {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        let files = providers.filter { !Self.isText($0) }
        if files.isEmpty {
            let text = await text(providers)
                ?? items.compactMap({ $0.attributedContentText?.string }).first(where: { !$0.isEmpty })
            return ShareRequest(text: text)
        }
        var urls: [URL] = []
        var unreadable = false
        for provider in files {
            if let url = await copyProvided(provider) { urls.append(url) } else { unreadable = true }
        }
        return ShareRequest(text: nil, files: urls, unreadable: unreadable)
    }

    /// Plain text or a web link, not a file that happens to hold text.
    private static func isText(_ provider: NSItemProvider) -> Bool {
        guard !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return false }
        return provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
    }

    private func text(_ providers: [NSItemProvider]) async -> String? {
        for provider in providers {
            // A file URL is a file, not a link to send.
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
               !url.isFileURL
            {
                return url.absoluteString
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            {
                let item = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
                if let text = item as? String { return text }
                if let data = item as? Data, let text = String(data: data, encoding: .utf8) { return text }
            }
        }
        return nil
    }
}
