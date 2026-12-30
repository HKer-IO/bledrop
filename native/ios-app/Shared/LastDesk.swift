import Foundation
import BledropShare

/// Defaults both bundles read. The App Group `group.org.bledrop.nearlink` lets the app and
/// its Share Extension share one last PC; a build whose profile lacks the group falls back to
/// the bundle's own defaults, so a share still works, only remembered per bundle.
enum SharedDefaults {
    static let appGroup = "group.org.bledrop.nearlink"

    static let defaults: UserDefaults = {
        if let shared = UserDefaults(suiteName: appGroup) {
            shared.set(true, forKey: "nearlink_app_group_probe")
            if shared.bool(forKey: "nearlink_app_group_probe") { return shared }
        }
        return .standard
    }()
}

/// The last PC, by its full key and its name, as Android's `PrefsLastPc`.
final class PrefsLastPc: LastPc {
    private let defaults: UserDefaults
    private let keyKey = "last_pc_key"
    private let nameKey = "last_pc_name"

    init(defaults: UserDefaults = SharedDefaults.defaults) {
        self.defaults = defaults
    }

    func load() -> LastTarget? {
        guard let hex = defaults.string(forKey: keyKey), let key = PcKey.parseHex(hex) else { return nil }
        return LastTarget(key: key, name: defaults.string(forKey: nameKey))
    }

    func save(_ pc: Pc) {
        defaults.set(pc.key.hex, forKey: keyKey)
        defaults.set(pc.name, forKey: nameKey)
    }
}
