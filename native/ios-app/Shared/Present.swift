import Foundation
import BledropShare

/// Every word and button of one sheet. The view only binds it.
struct Screen: Equatable {
    var header: Header?
    var title: String?
    /// What a screen reader hears where the words on screen do not say it: the title together
    /// with what only the drawing shows, or the name of a screen that has no title.
    var spoken: String?
    var keyLine: Key?
    var link: Link?
    var body: String?
    var facts: [Fact] = []
    var rows: [Row] = []
    var moreComing: String?
    var rowsNote: String?
    var secondary: Button?
    var primary: Button?
    var footnote: String?
    /// A field for the code a PC shows, to pair with it (`ShareUiState.code`).
    var code: CodeField?
    var haptic: Haptic?
    /// Nothing is left to do here, so a tap anywhere closes the sheet.
    var tapCloses = false

    /// `lock` is the switch between a secret and plain text, or nil when the share cannot change.
    struct Header: Equatable {
        enum Kind: Equatable { case link, text, files, secret }

        var kind: Kind
        var title: String
        var detail: String
        var lock: Lock?
    }

    struct Lock: Equatable {
        var on: Bool
        var spoken: String
    }

    enum Link: Equatable {
        case looking
        /// `restarts` differs when the window began again, so the ring is drawn from the start.
        case countdown(Face, window: TimeInterval, restarts: Int)
        case sending(Face)
        case waiting(Face)
        case sent(Face)
        /// Drawn in the warning colour, so the PC's own colour is not carried.
        case failed(initial: String)
    }

    /// `hue` is in degrees.
    struct Face: Equatable {
        var initial: String
        var hue: Int
    }

    /// A key as printed, and `spoken` letter by letter for a screen reader, which would say the hex as a word.
    struct Key: Equatable {
        var shown: String
        var spoken: String
    }

    struct Fact: Equatable {
        var label: String
        var value: String
    }

    struct Row: Equatable, Identifiable {
        var key: PcKey
        var face: Face
        var name: String
        var keyLine: String
        var warning: String?
        var chosen: Bool
        /// The whole row for a screen reader: name, key letter by letter, signal, mark.
        var spoken: String

        var id: PcKey { key }
    }

    struct CodeField: Equatable {
        var placeholder: String
        var spoken: String
    }

    struct Button: Equatable {
        var label: String
        var tap: Tap
        var enabled = true
    }

    enum Tap: Equatable { case send, changePc, retry, fix, close, enterCode }
}

enum Haptic: Equatable { case tap, confirm, reject }

/// With `reader` set, VoiceOver is on: Sent then keeps its Done button and waits for it,
/// because a sheet that closes itself would close mid-sentence.
func presentSheet(_ words: Words, _ state: ShareUiState, card: ShareCard, reader: Bool = false) -> Screen {
    let preview = card.preview
    let close = Screen.Button(label: words.text("close"), tap: .close)
    var screen: Screen
    switch state {
    case .looking:
        screen = Screen(title: words.text("looking_title"), secondary: Screen.Button(label: words.text("cancel"), tap: .close))
    case .countdown(let pc, let window, _):
        let name = shownName(words, pc.name)
        let seconds = max(Int(window), 1)
        screen = Screen(
            title: words.text("sending_to", name),
            spoken: words.count("countdown_spoken", seconds, name, seconds),
            keyLine: key(words, pc.key),
            secondary: Screen.Button(label: words.text("change_pc"), tap: .changePc),
            primary: Screen.Button(label: words.text("send_now"), tap: .send),
            footnote: words.text("asks_first", name)
        )
    case .pick(let rows, let chosen, let stillLooking):
        screen = Screen(
            spoken: words.text("choose_pc"),
            rows: rows.map { row in
                let fingerprint = row.pc.key.fingerprint
                let name = shownName(words, row.pc.name)
                let spoken: String
                switch row.mark {
                case .lastUsed: spoken = "row_spoken_last_used"
                case .differentKey: spoken = "row_spoken_different_key"
                case nil: spoken = "row_spoken"
                }
                return Screen.Row(
                    key: row.pc.key,
                    face: face(row.pc),
                    name: name,
                    keyLine: row.mark == .lastUsed ? words.text("key_last_used", fingerprint) : fingerprint,
                    warning: row.mark == .differentKey ? words.text("different_key") : nil,
                    chosen: row.pc.key == chosen,
                    spoken: words.text(spoken, name, key(words, row.pc.key).spoken, words.text(signal(row.bars)))
                )
            },
            moreComing: stillLooking ? words.text("looking_for_more") : nil,
            rowsNote: keysNeedChecking(rows) ? words.text("keys_note") : nil,
            primary: rows.first(where: { $0.pc.key == chosen }).map {
                Screen.Button(label: words.text("send_to", shownName(words, $0.pc.name)), tap: .send)
            } ?? Screen.Button(label: words.text("choose_pc"), tap: .send, enabled: false),
            footnote: words.text("pc_missing")
        )
    case .sending(let pc, let preparing):
        let name = shownName(words, pc.name)
        var body: String?
        if preparing, case .files = preview { body = words.text("preparing_body", name) }
        screen = Screen(title: words.text("sending_to", name), keyLine: key(words, pc.key), body: body, footnote: words.text("asks_first", name))
    case .code(let pc, let again):
        // A secret to a PC that takes secrets only from its pairs (Windows): pair, and the
        // secret goes with the pairing (SPEC.md §6).
        let name = shownName(words, pc.name)
        screen = Screen(
            title: words.text("pair_code_title", name),
            keyLine: key(words, pc.key),
            body: again ? words.text("pair_code_again") : words.text("pair_code_body", name),
            secondary: Screen.Button(label: words.text("cancel"), tap: .close),
            primary: Screen.Button(label: words.text("pair_code_confirm"), tap: .enterCode),
            code: Screen.CodeField(placeholder: "000 000", spoken: words.text("pair_code_field"))
        )
    case .offered(let pc):
        let name = shownName(words, pc.name)
        screen = Screen(
            title: words.text("accept_on", name),
            keyLine: key(words, pc.key),
            body: words.text("offered_body", name),
            secondary: close,
            footnote: words.text("offered_footnote")
        )
    case .sent(let pc):
        let name = shownName(words, pc.name)
        let body: String
        switch preview {
        case .files: body = words.text("fetched_them", name)
        case .link, .text, .secret: body = words.text("asks_first", name)
        }
        screen = Screen(
            title: words.text("sent_to", name),
            keyLine: key(words, pc.key),
            body: body,
            primary: reader ? Screen.Button(label: words.text("done"), tap: .close) : nil,
            haptic: .confirm,
            tapCloses: !reader
        )
    case .noPcNearby:
        screen = Screen(
            title: words.text("no_pc_title"),
            body: words.text("no_pc_body"),
            secondary: close,
            primary: Screen.Button(label: words.text("look_again"), tap: .retry)
        )
    case .blocked(let problem):
        // iOS has no switch for Bluetooth an app can flip, and asks for Bluetooth, not Nearby devices.
        switch problem {
        case .bluetoothOff:
            screen = Screen(
                title: words.text("bluetooth_off_title"),
                body: words.text("bluetooth_off_body"),
                secondary: close,
                primary: Screen.Button(label: words.text("ios_open_settings"), tap: .fix)
            )
        case .permissionMissing:
            screen = Screen(
                title: words.text("permission_title"),
                body: words.text("ios_permission_body"),
                secondary: close,
                primary: Screen.Button(label: words.text("allow"), tap: .fix)
            )
        case .permissionRefused:
            screen = Screen(
                title: words.text("permission_title"),
                body: words.text("ios_permission_refused_body"),
                secondary: close,
                primary: Screen.Button(label: words.text("ios_open_settings"), tap: .fix)
            )
        case .locationOff:
            screen = Screen(
                title: words.text("location_off_title"),
                body: words.text("ios_location_off_body"),
                secondary: close,
                primary: Screen.Button(label: words.text("ios_open_settings"), tap: .fix)
            )
        }
    case .failed(let why):
        var isSecret = false
        if case .secret = preview { isSecret = true }
        screen = failed(words, why, secret: isSecret)
        screen.haptic = .reject
    }
    screen.header = header(words, card)
    screen.link = link(state)
    return screen
}

private func link(_ state: ShareUiState) -> Screen.Link? {
    switch state {
    case .looking: return .looking
    case .countdown(let pc, let window, let restarts): return .countdown(face(pc), window: window, restarts: restarts)
    case .sending(let pc, _): return .sending(face(pc))
    case .code(let pc, _): return .waiting(face(pc))
    case .offered(let pc): return .waiting(face(pc))
    case .sent(let pc): return .sent(face(pc))
    case .failed(let why):
        let pc: Pc?
        switch why {
        case .notFetched(let p): pc = p
        case .couldNotSend(let p): pc = p
        case .keyChanged(let chosen, _): pc = chosen
        case .needsUpdate(let p), .pairFirst(let p), .pairingOff(let p): pc = p
        case .refused(let p, _): pc = p
        case .unsendable, .cannotOffer: pc = nil
        }
        return pc.map { .failed(initial: initial($0.name)) }
    case .pick, .noPcNearby, .blocked: return nil
    }
}

func face(_ pc: Pc) -> Screen.Face { Screen.Face(initial: initial(pc.name), hue: hue(pc.key.fingerprint)) }

/// The hue of a PC, in degrees, from the 8 hex of its key. The same key gives the same colour
/// wherever the PC is drawn, and a PC that shows a known name under another key looks different.
func hue(_ fingerprint: String) -> Int { (Int(fingerprint.prefix(4), radix: 16) ?? 0) % 360 }

private func initial(_ name: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.unicodeScalars.first else { return "" }
    return String(first).uppercased()
}

/// A PC that sent no name the sheet may show is called `unnamedPc` by the session, which
/// stores and compares that name. It is put into the user's language only where it is shown.
func shownName(_ words: Words, _ name: String) -> String { name == unnamedPc ? words.text("unnamed_pc") : name }

/// `secret`: what was shared is a secret, and a share refused as it is says so. Otherwise it is called text.
private func failed(_ words: Words, _ why: ShareUiState.Why, secret: Bool) -> Screen {
    let close = Screen.Button(label: words.text("close"), tap: .close)
    let tryAgain = Screen.Button(label: words.text("try_again"), tap: .retry)
    func notice(_ title: String, _ body: String) -> Screen {
        Screen(title: words.text(title), body: words.text(body), primary: close)
    }
    switch why {
    case .unsendable(let reason):
        switch reason {
        case .empty: return notice("nothing_to_send", secret ? "no_secret_shared" : "no_text_shared")
        case .tooLong: return notice("too_long_title", secret ? "secret_too_long" : "text_too_long")
        case .forbiddenCharacter: return notice(secret ? "cant_send_secret" : "cant_send_text", "control_characters")
        }
    case .cannotOffer(let problem):
        switch problem {
        case .empty: return notice("nothing_to_send", "no_files_shared")
        case .noSpace: return notice("no_space_title", "no_space_body")
        case .tooMany: return notice("too_many_title", "too_many_body")
        case .unreadable: return notice("unreadable_title", "unreadable_body")
        case .cancelled: return notice("cancelled_title", "nothing_was_sent")
        case .noWifi:
            return Screen(
                title: words.text("wifi_needed_title"),
                body: words.text("wifi_needed_body"),
                secondary: close,
                primary: tryAgain
            )
        }
    case .notFetched(let pc):
        return Screen(
            title: words.text("not_taken_title", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text("not_taken_body"),
            secondary: close,
            primary: tryAgain
        )
    case .refused(let pc, let tooLarge):
        return Screen(
            title: words.text(tooLarge ? "refused_room_title" : "refused_busy_title", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text(tooLarge ? "refused_room_body" : "refused_busy_body"),
            secondary: close,
            primary: tryAgain
        )
    case .couldNotSend(let pc):
        guard let pc else {
            return Screen(
                title: words.text("cant_look_title"),
                body: words.text("cant_look_body"),
                secondary: close,
                primary: tryAgain
            )
        }
        return Screen(
            title: words.text("couldnt_send_to", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text("dropped_body"),
            secondary: close,
            primary: tryAgain
        )
    case .keyChanged(let chosen, let now):
        return Screen(
            title: words.text("new_key_title", shownName(words, chosen.name)),
            body: words.text("new_key_body"),
            facts: [
                Screen.Fact(label: words.text("key_expected"), value: chosen.key.fingerprint),
                Screen.Fact(label: words.text("key_now"), value: now.fingerprint),
            ],
            secondary: close,
            primary: Screen.Button(label: words.text("look_again"), tap: .retry)
        )
    case .needsUpdate(let pc):
        // A PC with no v3, or one that takes no files (SPEC.md §8.1).
        return Screen(
            title: words.text("cant_send_to", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text("needs_update_body"),
            primary: close
        )
    case .pairFirst(let pc):
        return Screen(
            title: words.text("cant_send_to", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text("pair_first_body"),
            primary: close
        )
    case .pairingOff(let pc):
        return Screen(
            title: words.text("cant_send_to", shownName(words, pc.name)),
            keyLine: key(words, pc.key),
            body: words.text("pairing_off_body"),
            secondary: close,
            primary: tryAgain
        )
    }
}

/// Whether a tap on the header opens what is shared for editing. Never files, and never once
/// frames may be on the air: an edit then would send a second message beside the first.
func canEdit(_ state: ShareUiState, preview: SharePreview) -> Bool {
    if case .files = preview { return false }
    switch state {
    case .looking, .countdown, .pick, .noPcNearby, .blocked, .failed: return true
    case .sending, .code, .offered, .sent: return false
    }
}

private func header(_ words: Words, _ card: ShareCard) -> Screen.Header? {
    var secret = false
    if case .secret = card.preview { secret = true }
    let lock = card.flips ? Screen.Lock(on: secret, spoken: words.text(secret ? "lock_on" : "lock_off")) : nil
    guard var shown = header(words, card.preview) else { return nil }
    shown.lock = lock
    return shown
}

private func header(_ words: Words, _ preview: SharePreview) -> Screen.Header? {
    switch preview {
    case .link(let host, let url):
        return Screen.Header(kind: .link, title: host, detail: url)
    case .text(let text):
        return text.isEmpty ? nil : Screen.Header(kind: .text, title: words.text("header_text"), detail: text)
    case .files(let names, let total):
        guard !names.isEmpty else { return nil }
        let count = total > 0
            ? words.count("files_count_size", names.count, names.count, bytes(total))
            : words.count("files_count", names.count, names.count)
        return Screen.Header(
            kind: .files,
            title: names.count == 1 ? names[0] : count,
            detail: names.count == 1 ? count : names.joined(separator: ", ")
        )
    case .secret(let chars):
        guard chars > 0 else { return nil }
        return Screen.Header(kind: .secret, title: words.text("header_secret"), detail: words.count("secret_hidden", chars, chars))
    }
}

func key(_ words: Words, _ key: PcKey) -> Screen.Key {
    Screen.Key(shown: words.text("key_line", key.fingerprint), spoken: words.text("key_line", spelled(key.fingerprint)))
}

private func keysNeedChecking(_ rows: [PcRow]) -> Bool {
    rows.contains { $0.mark == .differentKey } || Set(rows.map(\.pc.name)).count < rows.count
}

/// The key of a signal of `bars`.
private func signal(_ bars: Int) -> String {
    switch bars {
    case 3: return "signal_strong"
    case 2: return "signal_fair"
    default: return "signal_weak"
    }
}
