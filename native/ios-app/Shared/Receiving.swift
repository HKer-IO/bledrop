import BledropProtocol
import Foundation

/// The first gate that keeps this phone from receiving, in this order.
enum ReceiveMode: Equatable {
    case off, needsPermission, needsNotifications, on
}

/// Receiving is wanted while the home screen is in front or the background switch is on.
/// It never runs without a way to prompt: a sender would report as sent what nobody sees.
func receiveMode(background: Bool, inFront: Bool, permitted: Bool, canNotify: Bool) -> ReceiveMode {
    if !background && !inFront { return .off }
    if !permitted { return .needsPermission }
    if !canNotify { return .needsNotifications }
    return .on
}

/// What receiving does when what decides `ReceiveMode` changes, as Android's `radioStep`.
enum RadioStep: Equatable { case run, quiet, leave, again }

/// Receiving is `on` or not; a prompt or a fetch is `busy`; the radio was taken off the air
/// for one (`off`). Off and idle, receiving ends. Off but busy, the radio goes quiet while the
/// prompt keeps its minute, so no message is taken that nothing will ask about. On again
/// after that, the radio comes back.
func radioStep(on: Bool, busy: Bool, off: Bool) -> RadioStep {
    if !on && !busy { return .leave }
    if !on { return .quiet }
    if off { return .again }
    return .run
}

enum ReceivePanel: Equatable {
    /// `identity` is nil until this phone's key is known.
    case receiving(Identity?)
    case notReceiving(reason: String?, fix: String?)

    /// `spoken` has the key letter by letter, because a screen reader would say the hex as a word.
    struct Identity: Equatable {
        let shown: String
        let spoken: String
    }
}

/// `bluetoothOff`: receiving is on but Bluetooth is not. Android says so in its receiving
/// notification; iOS has none, so the home screen says it.
func presentReceive(
    _ words: Words, _ mode: ReceiveMode, name: String?, key: String?, bluetoothOff: Bool = false
) -> ReceivePanel {
    switch mode {
    case .on:
        if bluetoothOff { return .notReceiving(reason: words.text("receive_bluetooth_off"), fix: nil) }
        guard let name, let key else { return .receiving(nil) }
        return .receiving(ReceivePanel.Identity(
            shown: words.text("receive_identity", name, key),
            spoken: words.text("receive_identity", name, spelled(key))
        ))
    case .off:
        return .notReceiving(reason: nil, fix: nil)
    case .needsPermission:
        // iOS asks for Bluetooth, where Android asks for Nearby devices.
        return .notReceiving(reason: words.text("ios_receive_needs_permission"), fix: words.text("allow"))
    case .needsNotifications:
        return .notReceiving(reason: words.text("receive_needs_notifications"), fix: words.text("allow"))
    }
}

/// Hex said a character at a time, so a screen reader does not read it as a word.
func spelled(_ hex: String) -> String { hex.map(String.init).joined(separator: " ") }

/// What arrived, as far as the prompt needs to know.
enum Arrival: Equatable {
    /// `paired`: from a paired sender, whose text the prompt titles as such.
    case text(from: String, body: String, paired: Bool = false)
    case link(from: String, url: String, authority: String)
    /// A link from a PAIRED sender (`SPEC.md` §7.2). Any other link is a `link` or `text`.
    case trustedLink(from: String, url: String, authority: String, senderKey: String)
    /// No sender key: a secret from a device that is not paired. Nothing vouches for it.
    case secret(from: String, length: Int, senderKey: String?)
    /// An offer to fetch files or a secret. Nothing is fetched before the user accepts.
    case transfer(Transfer)

    var from: String {
        switch self {
        case .text(let from, _, _), .link(let from, _, _), .trustedLink(let from, _, _, _), .secret(let from, _, _):
            return from
        case .transfer(let t): return t.from
        }
    }

    struct Transfer: Equatable {
        var from: String
        var items: [Item]
        var source: Source
        /// Nil for files from a device that is not paired: nothing vouches for the sender.
        var senderKey: String?

        struct Item: Equatable {
            let name: String
            let size: UInt64
        }

        /// Where the bulk would come from. Only a fetch this phone can make safely can be accepted.
        enum Source: Equatable {
            case localNetwork(String)
            /// A v3 offer with no URL this phone can fetch, but its own CoC (`SPEC.md` §8.6).
            case bluetooth
            /// No HTTP location, or one this phone refuses, such as a loopback address.
            case unusable
        }
    }
}

/// Every word and button of one incoming prompt. Ignore is always offered and is what no answer means.
struct Prompt: Equatable {
    let title: String
    let lines: [String]
    let canCopy: Bool
    let canOpen: Bool
    /// A transfer the user may accept: accepting fetches it.
    var canAccept = false
    /// The link opens only because its sender is trusted (`SPEC.md` §7.2): only the Open
    /// button opens it, never a tap on the notification.
    var openExplicit = false
}

let previewChars = 240

/// A sender's name as every string that names a sender takes it: what it sent, made visible, in quotation marks.
func quoted(_ from: String) -> String { "\"\(visible(from))\"" }

func presentPrompt(_ words: Words, _ arrival: Arrival) -> Prompt {
    let from = quoted(arrival.from)
    switch arrival {
    case .text(_, let body, let paired):
        return Prompt(title: words.text(paired ? "prompt_text_title_trusted" : "prompt_text_title", from), lines: preview(words, body), canCopy: true, canOpen: false)
    case .link(_, let url, let authority):
        return Prompt(
            title: words.text("prompt_link_title", from),
            lines: [visible(authority)] + preview(words, url),
            canCopy: true,
            // Open only where the standard allowlist lets it (`SPEC.md` §7.2).
            canOpen: isOpenableURL(url)
        )
    case .trustedLink(_, let url, let authority, let senderKey):
        // Trust adds why a link differs, and may add Open where the trusted allowlist lets
        // it; it never takes away the Open an unsigned link gets (`SPEC.md` §7.2).
        let reach = trustedOpen(url)
        let relaxed = reach != nil && !isOpenableURL(url)
        var lines = [visible(authority)]
        if relaxed, let reach {
            if reach.plainHTTP { lines.append(words.text("link_not_encrypted")) }
            if reach.local { lines.append(words.text("link_local_network")) }
        }
        lines.append(words.text("sender_key", senderKey))
        return Prompt(
            title: words.text("prompt_link_title_trusted", from),
            lines: lines + preview(words, url),
            canCopy: true,
            canOpen: isOpenableURL(url) || relaxed,
            openExplicit: relaxed
        )
    case .secret(_, let length, let senderKey):
        var lines = [words.count("prompt_secret_hidden", length, length)]
        guard let senderKey else {
            return Prompt(
                title: words.text("prompt_secret_title_unverified", from),
                lines: lines,
                canCopy: true,
                canOpen: false
            )
        }
        lines.append(words.text("sender_key", senderKey))
        return Prompt(
            title: words.text("prompt_secret_title_trusted", from),
            lines: lines,
            canCopy: true,
            canOpen: false
        )
    case .transfer(let t):
        let title = t.senderKey == nil ? "prompt_files_title_unverified" : "prompt_files_title_trusted"
        let count = t.items.count
        var lines = [words.count("files_count_size", count, count, bytes(t.items.reduce(0) { $0 + $1.size }))]
        lines += t.items.map { words.text("file_with_size", visible($0.name), bytes($0.size)) }
        switch t.source {
        case .localNetwork: lines.append(words.text("fetch_local"))
        case .bluetooth: lines.append(words.text("fetch_bluetooth"))
        case .unusable: lines.append(words.text("fetch_unusable"))
        }
        if let key = t.senderKey { lines.append(words.text("sender_key", key)) }
        let canAccept: Bool
        switch t.source {
        case .localNetwork, .bluetooth: canAccept = true
        case .unusable: canAccept = false
        }
        return Prompt(title: words.text(title, from), lines: lines, canCopy: false, canOpen: false, canAccept: canAccept)
    }
}

private func preview(_ words: Words, _ body: String) -> [String] {
    let scalars = body.unicodeScalars
    let count = scalars.count
    if count <= previewChars { return [visible(body)] }
    var cut = String.UnicodeScalarView()
    cut.append(contentsOf: scalars.prefix(previewChars))
    let lines = body.utf16.filter { $0 == 0x0A }.count + 1
    return [visible(String(cut)) + "…", words.count("cut_short", lines, count, lines)]
}

/// Characters that reorder or hide text are shown as their code point, so a preview cannot lie.
func visible(_ text: String) -> String {
    var out = ""
    for c in text.unicodeScalars {
        let v = c.value
        let hidden = (0x200B...0x200F).contains(v) || (0x202A...0x202E).contains(v)
            || (0x2066...0x2069).contains(v) || v == 0xFEFF
        if hidden {
            out += String(format: "[U+%04X]", v)
        } else {
            out.unicodeScalars.append(c)
        }
    }
    return out
}

/// Written the way the phone's region writes numbers, as Android's `"%.1f".format` is: "3,2 MB"
/// on a German phone.
func bytes<T: BinaryInteger>(_ size: T, locale: Locale = .current) -> String {
    let size = Int64(size)
    if size < 1024 { return "\(size) B" }
    if size < 1024 * 1024 { return String(format: "%.1f KB", locale: locale, Double(size) / 1024) }
    if size < 1024 * 1024 * 1024 { return String(format: "%.1f MB", locale: locale, Double(size) / (1024 * 1024)) }
    return String(format: "%.2f GB", locale: locale, Double(size) / (1024 * 1024 * 1024))
}

/// A sender's file name as one safe path component, or nil to refuse the whole transfer.
/// A name that tries to leave the folder is refused, never repaired: repairing it would save
/// a file under a name the prompt did not show.
func reducedName(_ name: String) -> String? {
    if name.isEmpty || name == "." || name.contains("..") { return nil }
    if name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) {
        return nil
    }
    if visible(name) != name { return nil }
    return name
}
