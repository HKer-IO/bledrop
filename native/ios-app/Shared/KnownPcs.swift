import Foundation

/// PCs this phone has read over GATT, by the CoreBluetooth identifier of the device that
/// advertised them: the `device_id` INFO gave and the name. A paired one is then sent to with
/// no GATT at all (`DirectLink`), and found when iOS hears it under another identifier.
///
/// Why: against stock BlueZ the PC stops answering GATT about a second into each connection
/// (its battery plugin asks the iPhone to pair, the PC refuses, and bluetoothd hangs up two
/// seconds later).
final class KnownPcs {
    struct Entry: Codable, Equatable {
        /// INFO's `device_id`, as hex.
        var deviceId: String
        var name: String
        var seen: Date
    }

    static let shared = KnownPcs()

    private let defaults: UserDefaults
    private let storeKey = "known_pcs_v3"
    /// Enough for every PC one phone meets; the oldest go first.
    private let limit = 32
    private let lock = NSLock()

    init(defaults: UserDefaults = SharedDefaults.defaults) {
        self.defaults = defaults
    }

    func entry(for id: UUID) -> Entry? {
        lock.withLock { load()[id.uuidString] }
    }

    func remember(_ id: UUID, deviceId: String, name: String) {
        lock.withLock {
            var all = load()
            all[id.uuidString] = Entry(deviceId: deviceId, name: name, seen: Date())
            if all.count > limit {
                for old in all.sorted(by: { $0.value.seen < $1.value.seen }).prefix(all.count - limit) {
                    all[old.key] = nil
                }
            }
            save(all)
        }
    }

    private func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: storeKey),
              let all = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return all
    }

    private func save(_ all: [String: Entry]) {
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: storeKey) }
    }
}
