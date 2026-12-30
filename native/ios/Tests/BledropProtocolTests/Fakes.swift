import Foundation
import XCTest
@testable import BledropProtocol

/// A file sink that keeps files in memory, and a body that arrives a few bytes at a time.
enum Fakes {
    final class Memory: TransferFileOutput {
        var data = Data()
        var closed = false
        func write(contentsOf data: Data) throws { self.data.append(data) }
        func close() throws { closed = true }
    }

    final class Sink: FileSink {
        var staged: [(String, Memory)] = []
        var published = 0
        var discarded = 0

        func open(index: Int, item: TransferItem) throws -> TransferFileOutput {
            XCTAssertEqual(index, staged.count)
            let m = Memory()
            staged.append((item.name, m))
            return m
        }

        func publish() throws { published += 1 }
        func discard() { discarded += 1 }
    }

    /// A body handed out at most `piece` bytes at a time, as a socket does.
    struct Dribble: AsyncSequence {
        typealias Element = Data
        let bytes: Data
        let piece: Int

        struct AsyncIterator: AsyncIteratorProtocol {
            let bytes: Data
            let piece: Int
            var at = 0

            mutating func next() async throws -> Data? {
                guard at < bytes.count else { return nil }
                let n = Swift.min(piece, bytes.count - at)
                defer { at += n }
                return bytes.subdata(in: at..<(at + n))
            }
        }

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(bytes: bytes, piece: piece) }
    }
}

/// Bytes from a seed (SplitMix64), the same on every run.
struct SeededBytes {
    private var state: UInt64

    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func data(_ count: Int) -> Data {
        var out = [UInt8](repeating: 0, count: count)
        for i in 0..<count { out[i] = UInt8(truncatingIfNeeded: next()) }
        return Data(out)
    }
}
