import CryptoKit
import Foundation

/// Where one file of a transfer is written while it arrives. `FileHandle` already fits.
public protocol TransferFileOutput: AnyObject {
    func write(contentsOf data: Data) throws
    func close() throws
}

extension FileHandle: TransferFileOutput {}

/// Where the files of a transfer go while they arrive. What is written is not yet known to
/// be what the sender sealed: nothing may show under its own name before `publish`.
public protocol FileSink: AnyObject {
    /// Opens the place item `index` is written to. Called once per item, in order.
    func open(index: Int, item: TransferItem) throws -> TransferFileOutput

    /// Every check passed: give the files their names.
    func publish() throws

    /// A check failed or the fetch broke: remove everything written. May follow a failed `publish`.
    func discard()
}

/// A fetch that had no answer in time, or whose body stood still too long.
public struct TransferTimeout: Error, Equatable {}

/// One GET of a files body of `total` bytes, with no redirects, cookies or cache, handed to
/// `receive` as it arrives; `receive` discards `sink` itself on failure. The timeouts limit
/// reaching the sender and the body standing still, not the whole fetch.
func fetchBody(
    url urlString: String,
    total: UInt64,
    sink: FileSink,
    connectTimeout: TimeInterval = 15,
    stallTimeout: TimeInterval = 30,
    receive: (ByteChunks<URLSession.AsyncBytes>) async throws -> Void
) async throws {
    guard let url = URL(string: urlString) else {
        sink.discard()
        throw ProtocolError.invalidEnvelope
    }
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpMaximumConnectionsPerHost = 1
    config.urlCache = nil
    // No limit on the whole fetch: the watchdog below limits only reaching the sender and
    // the body standing still. URLSession's own idle limit is set as well, as a backstop.
    config.timeoutIntervalForRequest = stallTimeout
    config.timeoutIntervalForResource = .greatestFiniteMagnitude
    // TN3179: the first local network use may fail before the user answers the Local
    // Network prompt; waiting lets it go through after Allow, within the connect limit.
    config.waitsForConnectivity = true
    let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    // The request's own timeout (60 seconds unless set) wins over the session's.
    request.timeoutInterval = stallTimeout

    // URLSession has no connect limit, and its idle limit did not fire on a body that
    // stopped mid-way, so both are kept here: no sign of life within the limit cancels it all.
    let watchdog = Watchdog(limit: connectTimeout)
    let timer = Task {
        while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 250_000_000)
            if watchdog.expired() {
                session.invalidateAndCancel()
                return
            }
        }
    }
    defer { timer.cancel() }

    do {
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            // Nothing was opened yet, but the promise is the same: a failure leaves nothing behind.
            sink.discard()
            throw error
        }
        guard watchdog.alive(limit: stallTimeout) else {
            sink.discard()
            throw TransferTimeout()
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            sink.discard()
            throw ProtocolError.invalidEnvelope
        }
        let length = http.expectedContentLength
        if length >= 0, UInt64(length) != total {
            sink.discard()
            throw ProtocolError.badLength
        }
        // `receive` discards the sink itself.
        try await receive(ByteChunks(base: bytes, onBytes: { _ = watchdog.alive() }))
    } catch {
        if watchdog.fired { throw TransferTimeout() }
        if (error as? URLError)?.code == .timedOut { throw TransferTimeout() }
        throw error
    }
}

/// Notes the last sign of life from the sender, and says when it has been quiet too long.
final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var last = DispatchTime.now().uptimeNanoseconds
    private var limit: UInt64
    private var didFire = false

    init(limit: TimeInterval) { self.limit = UInt64(limit * 1_000_000_000) }

    var fired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didFire
    }

    /// Something arrived. False when too late: the watchdog has already fired.
    func alive(limit: TimeInterval? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if didFire { return false }
        last = DispatchTime.now().uptimeNanoseconds
        if let limit { self.limit = UInt64(limit * 1_000_000_000) }
        return true
    }

    /// True once, when the quiet has lasted past the limit.
    func expired() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if didFire || DispatchTime.now().uptimeNanoseconds - last <= limit { return false }
        didFire = true
        return true
    }
}

/// SPEC.md §8.7: the location is fetched where it says, never where a redirect points.
/// Refusing the redirect hands back the 3xx answer itself, which is then refused as not 200.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// A byte sequence gathered into pieces, so the body is handled a piece at a time rather
/// than a byte at a time. Pulling from it is what pulls from the network, so nothing piles up.
/// `onBytes` is called every 4 KiB that arrive, so a slow but moving body counts as moving.
struct ByteChunks<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    typealias Element = Data
    let base: Base
    var size = 64 * 1024
    var onBytes: () -> Void = {}

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator
        let size: Int
        let onBytes: () -> Void
        var buffer: [UInt8] = []

        mutating func next() async throws -> Data? {
            buffer.removeAll(keepingCapacity: true)
            buffer.reserveCapacity(size)
            while buffer.count < size, let byte = try await base.next() {
                buffer.append(byte)
                if buffer.count & 4095 == 0 { onBytes() }
            }
            return buffer.isEmpty ? nil : Data(buffer)
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), size: size, onBytes: onBytes)
    }
}

/// Cuts the opened plaintext into the offer's files, checking each one's hash, if it has one, as it ends.
final class FileSplitter {
    private let items: [TransferItem]
    private let sink: FileSink
    private var index = -1
    private var out: TransferFileOutput?
    private var written: UInt64 = 0
    private var digest = SHA256()

    init(items: [TransferItem], sink: FileSink) {
        self.items = items
        self.sink = sink
    }

    /// Every item was opened and ended.
    var complete: Bool { out == nil && index + 1 == items.count }

    /// Ends the item in hand if it is complete, and starts the next. An empty file is both at once.
    func settle() throws {
        while true {
            if out == nil {
                if index + 1 == items.count { return }
                index += 1
                out = try sink.open(index: index, item: items[index])
                written = 0
                digest = SHA256()
            }
            if written < items[index].size { return }
            let done = out!
            out = nil
            try done.close()
            if let expected = items[index].sha256 {
                guard Data(digest.finalize()) == expected else { throw ProtocolError.invalidEnvelope }
            }
        }
    }

    func write(_ plain: Data) throws {
        var at = plain.startIndex
        while at < plain.endIndex {
            try settle()
            guard let to = out else { throw ProtocolError.badLength }
            let take = Int(min(UInt64(plain.endIndex - at), items[index].size - written))
            let piece = plain[at..<(at + take)]
            try to.write(contentsOf: piece)
            if items[index].sha256 != nil { digest.update(data: piece) }
            written += UInt64(take)
            at += take
        }
    }

    /// Closes the item in hand, if any, ignoring failure: the sink is about to be discarded.
    func abandon() {
        try? out?.close()
        out = nil
    }
}

/// A `FileSink` into one folder, with the rules `writeTransferFiles` has: each name must be
/// one plain path component, a symbolic link is never written through, each file arrives in a
/// hidden `.bledrop-tmp-*` file opened exclusively, and only `publish` gives the files their
/// names. A name already in the folder is never replaced: the new file takes the next free
/// one, as Finder does. The files written are in `written` once published.
public final class DirectorySink: FileSink {
    /// The prefix of the hidden files a transfer arrives in.
    public static let stagingPrefix = ".bledrop-tmp-"

    private let directory: URL
    private let names: [String]
    private var staged: [URL] = []
    public private(set) var written: [URL] = []

    /// Throws `ProtocolError.invalidEnvelope` when an item's name is not a safe file name, or
    /// when two items share a name as the Mac's disks compare names (case and Unicode
    /// composition ignored): the second would take the first one's place.
    public init(directory: URL, items: [TransferItem]) throws {
        guard !items.isEmpty else { throw ProtocolError.invalidEnvelope }
        let names = items.map(\.name)
        for name in names {
            guard !name.isEmpty, (name as NSString).lastPathComponent == name,
                  !name.contains("/"), !name.contains("\\"), !name.contains("\0"), !name.contains("..")
            else { throw ProtocolError.invalidEnvelope }
        }
        let keys = names.map { $0.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil) }
        guard Set(keys).count == names.count else { throw ProtocolError.invalidEnvelope }
        self.directory = directory
        self.names = names
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Removes what transfers that never ended left in `directory`: the app was quit or
    /// stopped mid-way. Only when no transfer into it is running.
    public static func removeStale(in directory: URL) {
        let found = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in found where url.lastPathComponent.hasPrefix(stagingPrefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func nonce() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    public func open(index: Int, item: TransferItem) throws -> TransferFileOutput {
        let url = directory.appendingPathComponent(Self.stagingPrefix + Self.nonce(), isDirectory: false)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProtocolError.invalidEnvelope }
        staged.append(url)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// All the files get their names or none do. What is already in the folder, a file or a
    /// link, is never touched: "notes.txt" arrives as "notes 2.txt", then "notes 3.txt".
    public func publish() throws {
        guard staged.count == names.count else { throw ProtocolError.invalidEnvelope }
        var placed: [URL] = []
        do {
            for (tmp, name) in zip(staged, names) {
                placed.append(try place(tmp, as: name))
            }
        } catch {
            for url in placed { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        staged.removeAll()
        written = placed
    }

    /// Moves `tmp` to `name`, or to the first free "name 2", "name 3"… The rename itself
    /// refuses a taken name, so nothing created in between is replaced either.
    /// A number is always added, never counted on from one the name has: "Taxes 2024.pdf"
    /// taken becomes "Taxes 2024 2.pdf", not a name that says another year, and no file of the
    /// same transfer can be given another one's name.
    private func place(_ tmp: URL, as name: String) throws -> URL {
        let first = directory.appendingPathComponent(name, isDirectory: false)
        if renamex_np(tmp.path, first.path, UInt32(RENAME_EXCL)) == 0 { return first }
        guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for n in 2...9999 {
            let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            let final = directory.appendingPathComponent(candidate, isDirectory: false)
            if renamex_np(tmp.path, final.path, UInt32(RENAME_EXCL)) == 0 { return final }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        // Every name taken is the disk's problem, not the sender's.
        throw POSIXError(.EEXIST)
    }


    /// Removes what is still staged. After a failed publish that is everything new.
    public func discard() {
        for url in staged { try? FileManager.default.removeItem(at: url) }
        staged.removeAll()
    }
}
