import Foundation

/// What builds before v3 kept on this phone and v3 reads no more: in the Keychain, the sender's
/// ML-DSA key, the receiver's P-256 and ML-KEM keys and the v1/v2 pins; in Application Support,
/// the key and pins files of the oldest builds; in the shared defaults, the P-256 key each PC
/// answered with and the PCs told to pair again. Deleted at launch, so nothing from then is
/// left behind, no private key above all.
enum OldKeys {
    static let accounts = ["mldsa", "recv-p256", "recv-mlkem", "pins"]
    static let files = ["mldsa.key", "pins.json"]
    static let defaultsKeys = ["known_pcs_v1", "pair_again_told"]

    /// Where the oldest builds kept their files.
    static var legacyDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("bledrop-secret-test", isDirectory: true)
    }

    /// Only these accounts, names and keys; one that is not there is no error.
    static func drop(in dir: URL = legacyDir, defaults: UserDefaults = SharedDefaults.defaults) {
        for account in accounts { KeychainStore.delete(account: account) }
        for name in files {
            let url = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
        }
        for key in defaultsKeys { defaults.removeObject(forKey: key) }
        // The folder held nothing else.
        if (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: dir)
        }
    }
}
