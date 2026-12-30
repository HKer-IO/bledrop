import Foundation

/// Shared SPEC section 9 prompt fields. Locked to `vectors/prompt-v1.json`.
public struct PromptView: Equatable, Sendable {
    public let title: String
    public let site: String?
    public let preview: String
    public let truncated: Bool
    public let chars: Int
    public let lines: Int
    public let open: Bool
    /// The link opens only because its sender is trusted (`SPEC.md` §7.2): Open takes an
    /// explicit control, and a click on the prompt body copies it instead (§7).
    public let openExplicit: Bool
    public let bodyLines: [String]

    public var body: String { bodyLines.joined(separator: "\n") }

    /// Append warning lines (e.g. SPEC §8.7 local/public network confirm).
    public func appendingBodyLines(_ extra: [String]) -> PromptView {
        PromptView(
            title: title,
            site: site,
            preview: preview,
            truncated: truncated,
            chars: chars,
            lines: lines,
            open: open,
            openExplicit: openExplicit,
            bodyLines: bodyLines + extra
        )
    }
}

public enum PromptModel {
    public static let previewChars = 300
    public static let siteOpenMax = 64
    public static let timeoutSeconds = 60

    private static let markScalars: Set<UInt32> = [
        0x061C, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2060, 0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF,
    ]

    public static func formatFingerprint(_ fingerprint: String) -> String {
        fingerprint.lowercased()
    }

    public static func make(
        _ message: Message,
        senderKeyFingerprint: String? = nil
    ) -> PromptView {
        let body = message.payload.body
        let isLink: Bool
        let isSecret: Bool
        let isTransfer: Bool
        switch message.payload {
        case .url:
            isLink = true
            isSecret = false
            isTransfer = false
        case .secret:
            isLink = false
            isSecret = true
            isTransfer = false
        case .transfer:
            isLink = false
            isSecret = false
            isTransfer = true
        case .text:
            isLink = false
            isSecret = false
            isTransfer = false
        }
        let sender = message.from.isEmpty ? "an unnamed device" : "\"\(message.from)\""
        let what = isLink ? "Link" : (isSecret ? "Secret" : (isTransfer ? "Transfer" : "Text"))
        let title: String
        let trustLike = isSecret || isTransfer
        // A receiver passes a fingerprint, the pair's id, only for a PAIRED sender (`SPEC.md` §7.2).
        let trustedLink = isLink && senderKeyFingerprint != nil
        // A receiver passes a fingerprint only for a paired sender, whatever it sent.
        if senderKeyFingerprint != nil {
            title = "\(what) from \(sender) (paired)"
        } else {
            title = "\(what) from \(sender) (not paired)"
        }
        let site = isLink ? urlAuthority(body) : nil
        let chars = body.unicodeScalars.count
        // A secret is never shown: a notification stays on screen and in Notification Center.
        let (preview, truncated) = isSecret ? (hidden(chars), false) : markPreview(body)
        let lines = body.isEmpty ? 0 : body.split(separator: "\n", omittingEmptySubsequences: false).count
        let openable = isLink && site.map { $0.count <= siteOpenMax } == true && isOpenableURL(body)
        let reach = trustedLink && !openable ? trustedOpen(body) : nil
        let openExplicit = reach != nil
        let canOpen = openable || openExplicit
        var bodyLines: [String] = []
        if let site {
            bodyLines.append(site)
            if !canOpen {
                if site.count > siteOpenMax {
                    bodyLines.append("Site name too long to show.")
                } else {
                    bodyLines.append("Can't open here. Copy instead.")
                }
            }
        }
        if let reach {
            if reach.plainHTTP { bodyLines.append("Not encrypted (http).") }
            if reach.local { bodyLines.append("On your local network.") }
        }
        if trustedLink, let sk = senderKeyFingerprint {
            bodyLines.append("Sender key \(formatFingerprint(sk))")
        }
        if trustLike, let sk = senderKeyFingerprint {
            bodyLines.append("Sender key \(formatFingerprint(sk))")
        }
        bodyLines.append(preview)
        if truncated && !isLink {
            bodyLines.append("(\(chars) characters, \(lines) lines)")
        }
        return PromptView(
            title: title,
            site: site,
            preview: preview,
            truncated: truncated,
            chars: chars,
            lines: lines,
            open: canOpen,
            openExplicit: openExplicit,
            bodyLines: bodyLines
        )
    }

    /// What stands in for a secret's text: its length, and nothing of it.
    public static func hidden(_ chars: Int) -> String {
        chars == 1 ? "1 character, hidden" : "\(chars) characters, hidden"
    }

    private static func markPreview(_ text: String) -> (String, Bool) {
        let scalars = Array(text.unicodeScalars)
        let truncated = scalars.count > previewChars
        let slice = truncated ? Array(scalars.prefix(previewChars)) : scalars
        var out = ""
        for s in slice {
            if markScalars.contains(s.value) {
                out += String(format: "[U+%04X]", s.value)
            } else {
                out.append(Character(s))
            }
        }
        if truncated { out += "…" }
        return (out, truncated)
    }
}
