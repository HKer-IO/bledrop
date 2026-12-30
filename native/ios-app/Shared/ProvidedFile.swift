import Foundation
import UniformTypeIdentifiers

/// A copy of one shared or picked item this app owns, under the name it had (`IMG_1234.HEIC`,
/// not a temporary file's), or nil when it cannot be read. The giver may take its own copy
/// back once this returns.
///
/// The original's own file type is preferred: a Live Photo is sent as its photo, not as the
/// photo-and-movie package, and a document package only when there is nothing else.
func copyProvided(_ provider: NSItemProvider) async -> URL? {
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let type = types.first { $0.conforms(to: .data) && !$0.conforms(to: .package) }
        ?? types.first { $0.conforms(to: .package) }
        ?? .data
    return await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
        _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
            guard let url else { return cont.resume(returning: nil) }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("provided-\(UUID().uuidString)", isDirectory: true)
            let ext = url.pathExtension
            let name = provider.suggestedName.map { name in
                ext.isEmpty || name.lowercased().hasSuffix("." + ext.lowercased()) ? name : "\(name).\(ext)"
            } ?? url.lastPathComponent
            // One path component: a suggested "Report 1/2" would name a folder that is not there.
            var safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            if safe.isEmpty || safe == "." || safe == ".." { safe = url.lastPathComponent }
            let copy = folder.appendingPathComponent(safe)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: copy)
                cont.resume(returning: copy)
            } catch {
                cont.resume(returning: nil)
            }
        }
    }
}

/// The folder a copy made by `copyProvided` sits in, or nil for any other file, such as one
/// picked in Files, which belongs to the user and is never removed here.
private func providedFolder(_ url: URL) -> URL? {
    let folder = url.deletingLastPathComponent()
    let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
    guard folder.lastPathComponent.hasPrefix("provided-"),
          folder.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath() == tmp
    else { return nil }
    return folder
}

/// Removing copies waits for any seal still reading them. A closed sheet stops its seal only
/// at the seal's next piece, and a copy gone before then would end it as unreadable, not cancelled.
enum ProvidedCopies {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var readers = 0
    private nonisolated(unsafe) static var doomed: Set<URL> = []

    /// Runs `body`, which reads shared files, holding off any removal until it returns.
    static func reading<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock { readers += 1 }
        defer { remove([]) { readers -= 1 } }
        return try body()
    }

    /// Removes `folders` now, or once the last reader is done.
    static func remove(_ folders: Set<URL>, _ change: () -> Void = {}) {
        let now: Set<URL> = lock.withLock {
            change()
            doomed.formUnion(folders)
            guard readers == 0 else { return [] }
            defer { doomed.removeAll() }
            return doomed
        }
        for folder in now { try? FileManager.default.removeItem(at: folder) }
    }
}

/// The copies `copyProvided` made for these files, once nothing can read them again: the sheet
/// has closed, or a newer share took its place. A file offered and still served is the sealed
/// copy, not these, so serving goes on.
func removeProvided(_ urls: [URL]) {
    ProvidedCopies.remove(Set(urls.compactMap(providedFolder)))
}

/// Copies left by a run that ended before it could remove them (the app or the extension was
/// closed or stopped). Called before a new share makes copies, so none is still needed.
func removeAllProvided() {
    let tmp = FileManager.default.temporaryDirectory
    let found = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
    ProvidedCopies.remove(Set(found.filter {
        $0.lastPathComponent.hasPrefix("provided-") || $0.lastPathComponent.hasPrefix("picked-")
    }))
}
