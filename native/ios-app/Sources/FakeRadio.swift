#if DEBUG
import Foundation
import BledropShare

/// Debug builds run a whole share with no Bluetooth when launched with `-fakeRadio`: one PC is
/// heard, opens, and takes whatever is sent. The UI tests drive the sheet end to end with it.
final class FakeRadio: Radio {
    static var requested: Bool { ProcessInfo.processInfo.arguments.contains("-fakeRadio") }
    /// With `-fakeRadioSlow` a send takes 30 s, so a test can act while the sheet says Sending.
    private static let write: UInt64 = ProcessInfo.processInfo.arguments.contains("-fakeRadioSlow") ? 30_000_000_000 : 200_000_000

    func problem() -> RadioProblem? { nil }

    func scan() -> AsyncThrowingStream<any Sighting, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(FakeSighting())
            // Scanning goes on, as a real one does, until the session stops it.
        }
    }

    private final class FakeSighting: Sighting {
        let id = "fake"
        let rssi = -50

        func open() async throws -> any PcLink {
            try await Task.sleep(nanoseconds: 100_000_000)
            return FakeLink()
        }
    }

    private final class FakeLink: PcLink {
        let pc = Pc(name: "Studio", key: PcKey.parseHex("68f53e51da51e02cac2fcf149f90d086")!)

        func send(_ text: ShareText) async throws { try await Task.sleep(nanoseconds: FakeRadio.write) }
        func secret(_ secret: ShareSecret) async throws { try await Task.sleep(nanoseconds: FakeRadio.write) }
        func offerV3(_ files: FileOffer, from: String) async throws -> Bool {
            try await Task.sleep(nanoseconds: FakeRadio.write)
            return true
        }
        func pairAndSend(_ secret: ShareSecret, askCode: @escaping @Sendable () async -> String?) async throws -> Bool {
            guard await askCode() != nil else { throw CancellationError() }
            try await Task.sleep(nanoseconds: FakeRadio.write)
            return true
        }
        func close() {}
        var speaksV3: Bool { true }
        /// With `-fakeRadioUnpaired` a secret asks for the PC's pairing code first.
        var paired: Bool { !ProcessInfo.processInfo.arguments.contains("-fakeRadioUnpaired") }
        var takesUnpaired: Bool { true }
        var takesPairing: Bool { true }
    }
}
#endif
