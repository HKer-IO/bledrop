import Foundation
import BledropV3

/// v3's records on this phone (`SPEC.md`): the pairs and this phone's `device_id`
/// in the app group, so the share extension sends over the pairs the app made, and where each
/// paired receiver was last reached in the group's defaults.
enum V3Store {
    /// Nil when the profile has no app group: v3 then stays off, as a pair the extension
    /// cannot see would send the same share two ways.
    static let pairs: V3Pairs? = {
        V3Known.defaults = SharedDefaults.defaults
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedDefaults.appGroup)
        else { return nil }
        // The pair keys stay on this phone: out of device and iCloud backups, as a
        // ThisDeviceOnly Keychain item would be. A restored phone pairs again.
        var dir = group.appendingPathComponent("v3", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var noBackup = URLResourceValues()
        noBackup.isExcludedFromBackup = true
        try? dir.setResourceValues(noBackup)
        return V3Pairs(dir: dir)
    }()
}
