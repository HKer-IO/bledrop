import CoreBluetooth
import Foundation
import SwiftUI
import BledropBLE
import BledropProtocol
import BledropShare
import BledropV3

/// Pairing from this phone (`SPEC.md` §6), as Android's `Pairing`: the paired devices,
/// and pairing with a receiver nearby, whose code the user types here.
@MainActor
final class PairingModel: ObservableObject {
    enum Step: Equatable {
        case idle
        case looking
        case noneFound
        /// Receivers nearby that take v3: (peripheral, name).
        case choose([Found])
        /// The receiver shows a code; this phone waits for it to be typed.
        case typing(name: String)
        case pairing(name: String)
        /// `dropped`: the link went away while the code was typed. BlueZ cuts an iPhone's link a
        /// few seconds in, so with a Linux PC the pairing has to start on the PC.
        case done(name: String, paired: Bool, dropped: Bool = false)
    }

    struct Found: Equatable, Identifiable {
        let peripheral: CBPeripheral
        let name: String
        var id: UUID { peripheral.identifier }
    }

    @Published private(set) var pairs: [V3Pair] = []
    @Published private(set) var step: Step = .idle

    private let central = BledropCentral()
    private var job: Task<Void, Never>?
    /// The code the user typed, for the pairing thread that waits on it; nil is Cancel.
    private var typed: CheckedContinuation<String?, Never>?

    init() {
        reload()
    }

    func reload() {
        pairs = V3Store.pairs?.all() ?? []
    }

    /// Files from [pair] saved with no prompt, or asked about again (SPEC.md §8.5).
    func setAutoFiles(_ pair: V3Pair, _ on: Bool) {
        try? V3Store.pairs?.setAutoFiles(pair.deviceId, on)
        reload()
    }

    func remove(_ pair: V3Pair) {
        try? V3Store.pairs?.remove(pair.deviceId)
        V3Known.forget(pair.deviceId)
        reload()
    }

    /// Scans for 4 s, keeps the receivers that serve INFO, and lets the user pick.
    func lookNearby() {
        job?.cancel()
        step = .looking
        job = Task {
            let found = (try? await nearbyPairable()) ?? []
            if Task.isCancelled { return }
            step = found.isEmpty ? .noneFound : .choose(found)
        }
    }

    func pair(with found: Found) {
        job?.cancel()
        step = .pairing(name: found.name)
        job = Task {
            var paired = false
            var dropped = false
            do {
                try await pairNow(found)
                paired = true
            } catch is CancellationError {
                step = .idle
                return
            } catch let error as V3Error where error.description == "cancelled" {
                step = .idle
                return
            } catch {
                if let v3 = error as? V3Error {
                    dropped = v3.description == V3Error.channelClosed || v3.description.hasPrefix("write:")
                }
                trace("pairing with \(found.name) failed: \(error)")
                sendLog.notice("pairing with \(found.name, privacy: .private) failed: \(String(describing: error), privacy: .public)")
            }
            reload()
            step = .done(name: found.name, paired: paired, dropped: dropped)
        }
    }

    /// The code as typed; nil cancels the pairing.
    func answer(_ code: String?) {
        let waiting = typed
        typed = nil
        if let name = { if case .typing(let n) = step { return n } else { return nil } }() {
            step = code == nil ? .idle : .pairing(name: name)
        }
        waiting?.resume(returning: code)
    }

    func dismiss() {
        job?.cancel()
        answer(nil)
        step = .idle
    }

    /// Receivers seen in 4 s, strongest first, that serve INFO. At most four are asked.
    private func nearbyPairable() async throws -> [Found] {
        var seen: [UUID: DiscoveredReceiver] = [:]
        let stream = try await central.scan()
        let scan = Task {
            for await r in stream { seen[r.peripheral.identifier] = r }
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        scan.cancel()
        var out: [Found] = []
        for r in seen.values.sorted(by: { $0.rssi > $1.rssi }).prefix(4) {
            if Task.isCancelled { break }
            do {
                let link = try await central.connect(r.peripheral)
                defer { central.disconnect(link) }
                guard link.has(V3GATT.info) else { continue }
                let name = pcName(String(decoding: try await link.read(GATT.name), as: UTF8.self))
                out.append(Found(peripheral: r.peripheral, name: name))
            } catch {
                sendLog.notice("pair probe failed: \(String(describing: error), privacy: .public)")
            }
        }
        return out
    }

    private func pairNow(_ found: Found) async throws {
        guard let pairs = V3Store.pairs else { throw V3Error("no app group") }
        let t0 = Date()
        let link = try await central.connect(found.peripheral)
        defer { central.disconnect(link) }
        guard link.has(V3GATT.info), let info = try? V3Info(try await link.read(V3GATT.info)) else {
            throw V3Error("\(found.name) doesn't take v3 yet")
        }
        // On the receiver's network, over TCP with this read's token (SPEC.md §4.1):
        // no link for a stock BlueZ to cut while the code is typed. A TCP channel that fails
        // before the code is asked for gives way to the CoC.
        // A stock BlueZ cuts this link a few seconds in, while the code is typed: the pairing
        // then goes on over a new one (SPEC.md §6.1), over TCP first.
        let reopener = V3Reopener(central: central, peripheral: found.peripheral, psm: info.psm, info: info)
        defer { reopener.close() }
        let (from, myId, name) = (UIDevice.current.name, pairs.deviceId, found.name)
        let channels: [() throws -> V3Channel] = [
            {
                guard let lan = V3Channel.overLan(info, token: true) else { throw V3Error("not on its network") }
                sendLog.notice("pairing over \(lan.carrier, privacy: .public)")
                return lan
            },
            { try blockingAwait(timeout: 10) { V3Channel(try await link.openChannel(psm: info.psm)) } },
        ]
        let psk = try await offMain {
            try V3Sender.pair(firstOf: channels, info: info, from: from, myId: myId, reopen: reopener.open) { self.waitForCode(name) }
        }
        try pairs.put(V3Pair(deviceId: info.deviceId, name: found.name, psk: psk, created: UInt64(Date().timeIntervalSince1970)))
        V3Known.remember(info.deviceId, peripheral: found.peripheral.identifier, info: info.raw, fingerprint: String(info.deviceId.prefix(8)))
        sendLog.notice("bledrop timing kind=v3-pair total_ms=\(msSince(t0), privacy: .public) outcome=paired")
    }

    /// Called on the pairing thread, which it blocks until the user types or cancels.
    nonisolated private func waitForCode(_ name: String) -> String? {
        let done = DispatchSemaphore(value: 0)
        let box = CodeBox()
        Task { @MainActor in
            let code = await withCheckedContinuation { cont in
                self.typed?.resume(returning: nil)
                self.typed = cont
                self.step = .typing(name: name)
            }
            box.code = code
            done.signal()
        }
        // As the receiver's own wait: a code nobody types in 2 minutes is Cancel.
        guard done.wait(timeout: .now() + 120) == .success else {
            Task { @MainActor in self.answer(nil) }
            return nil
        }
        return box.code
    }
}

private final class CodeBox: @unchecked Sendable {
    var code: String?
}

/// The paired devices, and Pair a device.
struct PairsView: View {
    @StateObject private var model = PairingModel()
    @State private var removing: V3Pair?
    @State private var code = ""
    private let words: Words = BundleWords.user

    var body: some View {
        List {
            Section {
                if model.pairs.isEmpty {
                    Text(words.text("pairs_none"))
                        .foregroundColor(Palette.inkSoft)
                }
                ForEach(model.pairs, id: \.deviceId) { pair in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pair.name)
                        Toggle(isOn: Binding(get: { pair.autoFiles }, set: { model.setAutoFiles(pair, $0) })) {
                            Text(words.text("pair_auto_files"))
                                .font(.subheadline)
                                .foregroundColor(Palette.inkSoft)
                        }
                    }
                    .swipeActions {
                        Button(words.text("pair_remove"), role: .destructive) { removing = pair }
                    }
                    .contextMenu {
                        Button(words.text("pair_remove"), role: .destructive) { removing = pair }
                    }
                }
            } footer: {
                if !model.pairs.isEmpty { Text(words.text("pair_auto_files_note")) }
            }
            Section {
                Button(words.text("pair_device")) { model.lookNearby() }
                    .disabled(model.step != .idle && !isDone)
            }
            if model.step == .looking {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(words.text("pair_looking"))
                    }
                    Button(words.text("cancel"), role: .cancel) { model.dismiss() }
                }
            }
            if case .choose(let found) = model.step {
                Section(words.text("pair_choose")) {
                    ForEach(found) { f in
                        Button(f.name) { model.pair(with: f) }
                    }
                    Button(words.text("cancel"), role: .cancel) { model.dismiss() }
                }
            }
            if case .pairing(let name) = model.step {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(verbatim: name)
                    }
                }
            }
        }
        .navigationTitle(words.text("pairs_title"))
        .onAppear { model.reload() }
        .alert(
            removing.map { words.text("pair_remove_title", quoted($0.name)) } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { pair in
            Button(words.text("pair_remove"), role: .destructive) { model.remove(pair) }
            Button(words.text("cancel"), role: .cancel) {}
        } message: { _ in
            Text(words.text("pair_remove_body"))
        }
        .alert(
            typingName.map { words.text("pair_type_title", quoted($0)) } ?? "",
            // Only the buttons answer: SwiftUI may set this to false before Pair's action runs.
            isPresented: Binding(get: { typingName != nil }, set: { _ in })
        ) {
            TextField("000 000", text: $code)
                .keyboardType(.numberPad)
            Button(words.text("pair_action")) {
                model.answer(code)
                code = ""
            }
            Button(words.text("cancel"), role: .cancel) {
                model.answer(nil)
                code = ""
            }
        } message: {
            Text(words.text("pair_type_body"))
        }
        .alert(
            doneTitle,
            isPresented: Binding(get: { isDone }, set: { if !$0 { model.dismiss() } })
        ) {
            Button(words.text("done")) { model.dismiss() }
        } message: {
            if case .done(let name, let paired, let dropped) = model.step {
                Text(
                    paired ? words.text("v3_paired_body")
                        : dropped ? words.text("ios_pair_dropped_body", quoted(name)) : words.text("v3_pair_failed_body")
                )
            }
        }
        .alert(
            words.text("pair_none_found"),
            isPresented: Binding(get: { model.step == .noneFound }, set: { if !$0 { model.dismiss() } })
        ) {
            Button(words.text("close")) { model.dismiss() }
        }
    }

    private var typingName: String? {
        if case .typing(let name) = model.step { return name }
        return nil
    }

    private var isDone: Bool {
        if case .done = model.step { return true }
        return false
    }

    private var doneTitle: String {
        guard case .done(let name, let paired, _) = model.step else { return "" }
        return words.text(paired ? "v3_paired_title" : "v3_pair_failed_title", quoted(name))
    }
}

#if DEBUG
/// `-pair_with <name prefix>`: Pair a device, run by the model the screen uses, for benches.
/// The code is read from Documents/bench_code.txt, put there while the receiver shows it.
@MainActor
enum PairBench {
    private static var model: PairingModel?

    static func run(_ prefix: String) {
        let model = PairingModel()
        self.model = model
        let codeFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bench_code.txt")
        try? FileManager.default.removeItem(at: codeFile)
        Task {
            model.lookNearby()
            while model.step == .looking { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard case .choose(let found) = model.step, let pick = found.first(where: { $0.name.hasPrefix(prefix) }) else {
                fputs("pair_with: no \(prefix) among \(model.step)\n", stderr)
                return
            }
            fputs("pair_with: pairing with \(pick.name)\n", stderr)
            model.pair(with: pick)
            while true {
                try? await Task.sleep(nanoseconds: 200_000_000)
                switch model.step {
                case .typing:
                    if let code = try? String(contentsOf: codeFile, encoding: .utf8) {
                        try? FileManager.default.removeItem(at: codeFile)
                        fputs("pair_with: code typed\n", stderr)
                        model.answer(code.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                case .done(let name, let paired, _):
                    fputs("pair_with: \(name) \(paired ? "paired" : "not paired")\n", stderr)
                    return
                case .idle:
                    fputs("pair_with: ended\n", stderr)
                    return
                default:
                    break
                }
            }
        }
    }
}
#endif
