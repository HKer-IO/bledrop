#if DEBUG
import SwiftUI
import BledropShare

/// Debug builds can show any sheet state with no Bluetooth, as Android's `sidepass_demo`
/// extra does: launch with `-demo <state>`.
///
///     looking countdown secret_guess pick pick_first many different_key sending sent none
///     bt_off no_permission no_permission_settings failed key_changed too_long needs_update
///     pair_first pairing_off files_offered files_not_fetched files_refused files_no_room files_busy editor
@MainActor
enum Demo {
    /// The demo sheet is up: a second appearance of the home does not stack another.
    @MainActor static var shown = false
    static var requested: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let at = args.firstIndex(of: "-demo"), at + 1 < args.count else { return nil }
        return args[at + 1]
    }

    private static func key(_ seed: UInt8) -> PcKey {
        PcKey.parse(Data((0..<16).map { UInt8($0) &* 11 &+ seed &* 37 }))!
    }

    static func model(_ name: String) -> SheetModel {
        let studio = Pc(name: "Studio", key: key(1))
        let akyl = Pc(name: "akyl", key: key(2))
        let other = Pc(name: "Studio", key: key(3))
        let link = ShareCard(preview: .link(host: "example.org", url: "https://example.org/a/b"), flips: true)
        let secret = ShareCard(preview: .secret(chars: 14), flips: true)
        let files = ShareCard(preview: .files(names: ["IMG_2041.HEIC", "notes.txt"], bytes: 3_400_000))
        let state: ShareUiState
        var card = link
        switch name {
        case "countdown": state = .countdown(pc: studio, window: 60, restarts: 0)
        case "secret_guess": state = .countdown(pc: studio, window: 60, restarts: 0); card = secret
        case "pick": state = .pick(rows: [PcRow(pc: studio, mark: .lastUsed, bars: 3), PcRow(pc: akyl, mark: nil, bars: 2)], chosen: studio.key, stillLooking: true)
        case "pick_first": state = .pick(rows: [PcRow(pc: akyl, mark: nil, bars: 3)], chosen: nil, stillLooking: false)
        case "many": state = .pick(rows: (0..<7).map { PcRow(pc: Pc(name: "PC \($0)", key: key(UInt8(10 + $0))), mark: nil, bars: 1 + $0 % 3) }, chosen: nil, stillLooking: false)
        case "different_key": state = .pick(rows: [PcRow(pc: other, mark: .differentKey, bars: 3), PcRow(pc: akyl, mark: nil, bars: 1)], chosen: nil, stillLooking: false)
        case "sending": state = .sending(studio)
        case "sent": state = .sent(studio)
        case "none": state = .noPcNearby
        case "bt_off": state = .blocked(.bluetoothOff)
        case "no_permission": state = .blocked(.permissionMissing)
        case "no_permission_settings": state = .blocked(.permissionRefused)
        case "failed": state = .failed(.couldNotSend(studio))
        case "key_changed": state = .failed(.keyChanged(chosen: studio, now: other.key))
        case "too_long": state = .failed(.unsendable(.tooLong)); card = ShareCard(preview: .text("A very long text…"))
        case "needs_update": state = .failed(.needsUpdate(studio))
        case "pair_first": state = .failed(.pairFirst(studio))
        case "pairing_off": state = .failed(.pairingOff(studio)); card = secret
        case "files_offered": state = .offered(studio); card = files
        case "files_not_fetched": state = .failed(.notFetched(studio)); card = files
        case "files_refused": state = .failed(.cannotOffer(.noWifi)); card = files
        case "files_no_room": state = .failed(.refused(studio, tooLarge: true)); card = files
        case "files_busy": state = .failed(.refused(studio, tooLarge: false)); card = files
        default: state = .looking
        }
        let model = SheetModel()
        model.screen = presentSheet(BundleWords.user, state, card: card)
        model.edits = canEdit(state, preview: card.preview)
        if name == "editor" { model.editor = SheetModel.Editor(text: "", secret: false, opensEmpty: true) }
        return model
    }
}

/// The sheet over the home screen, as it is shown for real.
struct DemoView: View {
    let name: String

    var body: some View {
        HomeView().onAppear {
            guard !Demo.shown else { return }
            Demo.shown = true
            // After the home is on screen: a controller cannot present before it has a window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                SheetPresenter.topController()?.present(SheetController(demo: Demo.model(name)), animated: false)
            }
        }
    }
}
/// Debug builds can open the real share sheet on a file of that many MB, as if it were shared
/// from Files: launch with `-share_files <MB>`. The sheet then sends as it would, to the last PC
/// after its countdown, and the `send` log says how. `-share_to <device_id hex>` makes that PC the
/// last one first, so the countdown picks it.
enum ShareBench {
    /// Nil without `-share_to`; `.some(nil)` when its device_id does not parse.
    private static var to: PcKey?? {
        let args = ProcessInfo.processInfo.arguments
        guard let at = args.firstIndex(of: "-share_to") else { return nil }
        return .some(at + 1 < args.count ? PcKey.parseHex(args[at + 1]) : nil)
    }

    static var megabytes: Int? {
        let args = ProcessInfo.processInfo.arguments
        guard let at = args.firstIndex(of: "-share_files"), at + 1 < args.count else { return nil }
        return Int(args[at + 1])
    }

    @MainActor private static var started = false

    /// The value after `name` in the launch arguments.
    private static func arg(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let at = args.firstIndex(of: name), at + 1 < args.count else { return nil }
        return args[at + 1]
    }

    /// `-share_to`'s PC made the last one. False when its device_id does not parse.
    @MainActor private static func setLast() -> Bool {
        guard let to else { return true }
        // A mistyped device_id must not send to whatever PC was last.
        guard let to else {
            sendLog.error("share bench: -share_to is not a device_id in hex; nothing shared")
            return false
        }
        let last = PrefsLastPc()
        // The PC keeps the name it was saved under; a new one is named after its device_id.
        let saved = last.load()
        let name = saved?.key == to ? saved?.name : nil
        last.save(Pc(name: name ?? "PC \(to.fingerprint)", key: to))
        return true
    }

    @MainActor static func startIfAsked() {
        guard !started else { return }
        // `-share_text <text>` (and `-share_secret`): the sheet on that text, as Paste opens it.
        if let text = arg("-share_text") {
            started = true
            guard setLast() else { return }
            let secret = ProcessInfo.processInfo.arguments.contains("-share_secret")
            sendLog.notice("share_text: sharing \(secret ? "a secret" : "text", privacy: .public)")
            SheetPresenter.present(ShareRequest(text: text, secret: secret))
            return
        }
        // `-pair_with <name prefix>`: pairs as Pair a device does, with the code read from
        // Documents/bench_code.txt once it is put there (`devicectl device copy to`).
        if let prefix = arg("-pair_with") {
            started = true
            PairBench.run(prefix)
            return
        }
        guard let mb = megabytes, mb > 0 else { return }
        started = true
        guard setLast() else { return }
        Task.detached(priority: .userInitiated) {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("provided-\(UUID().uuidString)", isDirectory: true)
            let file = folder.appendingPathComponent("bench-\(mb)MB.bin")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: file.path, contents: nil)
                let out = try FileHandle(forWritingTo: file)
                let piece = Data((0..<(1 << 20)).map { _ in UInt8.random(in: 0...255) })
                for _ in 0..<mb { try out.write(contentsOf: piece) }
                try out.close()
            } catch {
                sendLog.error("share_files: could not make the file: \(String(describing: error), privacy: .public)")
                return
            }
            sendLog.notice("share_files: sharing \(file.lastPathComponent, privacy: .public)")
            await MainActor.run { SheetPresenter.present(ShareRequest(files: [file])) }
        }
    }
}
#endif
