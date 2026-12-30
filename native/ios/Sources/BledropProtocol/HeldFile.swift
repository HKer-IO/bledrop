import Darwin
import Foundation

/// A file offered without a hash no longer has the size it was offered at.
public struct FileChangedSize: Error, Equatable {
    public init() {}
}

/// A file held open while it is offered. It is read by position, so two fetches of one offer
/// share no cursor and each starts at the beginning.
public protocol HeldFile: AnyObject {
    /// The size it was offered at.
    var size: UInt64 { get }

    /// Reads up to `into.count` bytes at `position`. The count, or 0 at the end of the file.
    func read(at position: UInt64, into: UnsafeMutableRawBufferPointer) throws -> Int
}

/// A plain file held open by its descriptor. Once open it stays readable when its name goes
/// away, as a shared copy's does when the sheet that made it closes. After `close`, a read
/// throws.
public final class OpenFile: HeldFile, @unchecked Sendable {
    public let size: UInt64
    private let lock = NSLock()
    private var fd: Int32

    /// Throws for anything that is not a plain file: only one of those tells its size up front.
    public init(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: url]) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= 0 else {
            Darwin.close(fd)
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
        }
        self.fd = fd
        size = UInt64(st.st_size)
    }

    public func read(at position: UInt64, into: UnsafeMutableRawBufferPointer) throws -> Int {
        // Held across the read, so a close never lets the number go to another file mid-read.
        try lock.withLock {
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            while true {
                let n = pread(fd, into.baseAddress, into.count, off_t(position))
                if n >= 0 { return n }
                if errno != EINTR { throw CocoaError(.fileReadUnknown) }
            }
        }
    }

    /// Idempotent.
    public func close() {
        lock.withLock {
            if fd >= 0 { Darwin.close(fd) }
            fd = -1
        }
    }

    deinit {
        close()
    }
}
