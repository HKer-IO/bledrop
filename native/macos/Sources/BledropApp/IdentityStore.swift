import BledropProtocol
import Foundation

enum IdentityStore {
    static var configDirectory: URL {
        let base: URL
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        }
        return base.appendingPathComponent("bledrop", isDirectory: true)
    }

    static var lockURL: URL { configDirectory.appendingPathComponent("receive.lock") }

    /// AirDrop-style: always the system computer name (System Settings → General → About / Sharing).
    static func systemName() -> String {
        if let name = Host.current().localizedName, !name.isEmpty { return name }
        let host = ProcessInfo.processInfo.hostName
        if let short = host.split(separator: ".").first, !short.isEmpty { return String(short) }
        return "Mac"
    }

    /// What builds before v3 kept here: the keys, and the pins its sender wrote. v3 reads none
    /// of them on a Mac (the pair-again notice that read the pins is gone).
    static let oldFiles = ["key.pem", "mlkem.key", "mldsa.key", "pins.json"]

    /// Deletes `oldFiles` from `dir`, so no private key is left unused on disk. Only those
    /// names; one that is not there is no error.
    static func dropOldFiles(in dir: URL) {
        for name in oldFiles {
            let url = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                fputs("bledrop: removed \(url.path), from before v3\n", stderr)
            } catch {
                fputs("bledrop: could not remove \(url.path): \(error)\n", stderr)
            }
        }
    }

    static func loadOrCreate() throws -> Identity {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        dropOldFiles(in: configDirectory)
        UserDefaults.standard.removeObject(forKey: "receiverName")
        return Identity(name: systemName())
    }
}

/// Exclusive `flock` on `receive.lock` so CLI and app cannot both advertise.
final class ReceiveLock {
    private var fd: Int32 = -1

    func acquire() throws {
        try FileManager.default.createDirectory(
            at: IdentityStore.configDirectory,
            withIntermediateDirectories: true
        )
        let path = IdentityStore.lockURL.path
        fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "open receive.lock failed",
            ])
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            fd = -1
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "Quit the other copy, or stop bledrop receive in Terminal, then open Sidepass again.",
            ])
        }
    }

    deinit {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}
