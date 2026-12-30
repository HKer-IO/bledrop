import BledropProtocol
import Foundation

public enum RadioProblem: Equatable, Sendable {
    case bluetoothOff

    /// The app can still ask for the permission.
    case permissionMissing

    /// The system no longer shows the permission dialog. Only the app's settings page can allow it.
    case permissionRefused

    /// Android 11 and older report no scan results while Location is off. Kept so every platform
    /// names the same problems; iOS never reports it.
    case locationOff
}

public struct RadioError: Error, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public init(message: String) {
        self.message = message
    }
}

/// The PC answered with `now`, not the key the sheet showed. Nothing was written to it.
public struct KeyChangedError: Error, Equatable {
    public let now: PcKey

    public init(now: PcKey) {
        self.now = now
    }
}

/// The write went out and its answer never came: the PC may have it. Never sent again, so the
/// PC's user is never asked twice about one share. Android's `MaybeSentException`.
/// A paired PC answered a v3 files offer with no room for them (`tooLarge`), or busy with
/// others. Nothing will be fetched; offering again at once would be refused again.
public struct PcRefusedError: Error, Equatable {
    public let tooLarge: Bool

    public init(tooLarge: Bool) {
        self.tooLarge = tooLarge
    }
}

public struct MaybeSentError: Error, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// What the share sheet needs from Bluetooth. No CoreBluetooth type crosses it.
///
/// ShareSession calls every member from the main actor.
public protocol Radio: AnyObject {
    /// Why the radio cannot be used right now, or nil. Cheap. Asked at the start of each lap.
    func problem() -> RadioProblem?

    /// Nearby receivers as they are heard. Each call starts a new scan, and scanning stops when
    /// the consumer stops iterating or its task is cancelled (`onTermination`). A scan that dies
    /// finishes the stream with a `RadioError`.
    func scan() -> AsyncThrowingStream<any Sighting, Error>
}

/// One advertisement source. Tells you nothing about who it is until opened.
public protocol Sighting: AnyObject {
    /// Stable for the scan and opaque. Only for de-duplication.
    var id: String { get }
    var rssi: Int { get }

    /// Connects and reads the key and the name. Throws `RadioError`. Must give up when its task
    /// is cancelled: the session cancels an open that used up its time.
    func open() async throws -> any PcLink
}

/// An open connection to a PC whose GATT NAME and INFO have been read (`SPEC.md` §3).
/// Everything goes over v3: PAIRED when this phone is paired with `pc`, ANON otherwise.
public protocol PcLink: AnyObject {
    var pc: Pc { get }

    /// The PC serves v3's INFO. One that does not needs a newer Sidepass: nothing goes to it.
    var speaksV3: Bool { get }

    /// This phone is paired with `pc`: everything goes PAIRED.
    var paired: Bool { get }

    /// INFO's UNPAIRED: an unpaired phone's link, text or files go ANON.
    var takesUnpaired: Bool { get }

    /// INFO's PAIRING: the PC takes a pairing now, so an unpaired secret can go with one.
    var takesPairing: Bool { get }

    /// Sends a link or text over v3. Returning means the PC queued it. Throws `RadioError`
    /// when nothing went out, `MaybeSentError` when it may have. After a failure, send again on
    /// a new link.
    func send(_ text: ShareText) async throws

    /// Sends `secret` PAIRED. Only for a paired PC; an unpaired one gets `pairAndSend`.
    func secret(_ secret: ShareSecret) async throws

    /// Pairs with the PC and sends `secret` with the pairing (`SPEC.md` §6), as a
    /// secret never goes ANON (§5.4). `askCode` gets the code the PC shows, or nil when the
    /// user cancels. True once paired and sent.
    func pairAndSend(_ secret: ShareSecret, askCode: @escaping @Sendable () async -> String?) async throws -> Bool

    /// Offers `files`, served for v3 (`SPEC.md` §8). True once the PC queued it;
    /// false, with nothing offered, when it answered `unsupported`.
    func offerV3(_ files: FileOffer, from: String) async throws -> Bool

    /// Disconnects. Idempotent.
    func close()
}

/// Why shared files cannot be offered. Retrying the Bluetooth part cannot help.
public enum FileProblem: Error, Equatable, Sendable {
    /// Nothing was shared, or none of it has content.
    case empty

    /// The phone has no room to prepare the sealed copy it serves.
    case noSpace

    /// More files than one offer lists.
    case tooMany

    /// The sharing app took the files back, or they could not be read.
    case unreadable

    /// The PC fetches over the local network, and this phone is on none.
    case noWifi

    /// The user cancelled while the files were being prepared.
    case cancelled
}

public struct FilesError: Error, Equatable {
    public let problem: FileProblem

    public init(problem: FileProblem) {
        self.problem = problem
    }

    public init(_ problem: FileProblem) {
        self.problem = problem
    }
}

/// Files as the sharing app handed them over, before anything is read. `names` and `bytes`
/// are for the card at the top of the sheet. `problem` is what is already known to stop them.
public protocol SharedFiles: AnyObject {
    var names: [String] { get }
    var bytes: Int64 { get }
    var problem: FileProblem? { get }

    /// Starts serving the files for a v3 offer: held open, sealed as they are fetched once the
    /// offer's key arms them. Throws `FilesError`: `tooMany` for more than one offer holds, or
    /// names too long for one.
    func offerV3() async throws -> FileOffer
}

/// Files being served, and everything the setup message says about them. `offeredTo`
/// tells whoever serves which PC was told about them. `fetched` waits until that PC has taken
/// the whole of it (true) or the serving gave up (false). `close` stops serving. A sheet that
/// goes away after the offer does not close it: serving goes on without the sheet.
///
/// `served` is awaited in the session's own task. When that task is cancelled it should return
/// promptly (with any value): the session then sees the cancellation and does not read it.
public final class FileOffer {
    public let items: [TransferItem]
    public let at: [TransferLocation]
    private let served: () async -> Bool
    private let stop: () -> Void
    private let told: (String) -> Void
    /// Gives the server the bulk key the session made.
    public let arm: ((Data) -> Void)?
    /// For a v3 offer that names its CoC (`SPEC.md` §8.6): the body's pieces for a
    /// FETCH there, or nil when the one serve is taken; then how it ended (true: all of it).
    public let coc: (claim: () -> (() throws -> Data?)?, ended: (Bool) -> Void)?

    public init(
        items: [TransferItem],
        at: [TransferLocation],
        served: @escaping () async -> Bool,
        stop: @escaping () -> Void,
        told: @escaping (String) -> Void,
        arm: ((Data) -> Void)? = nil,
        coc: (claim: () -> (() throws -> Data?)?, ended: (Bool) -> Void)? = nil
    ) {
        self.arm = arm
        self.coc = coc
        self.items = items
        self.at = at
        self.served = served
        self.stop = stop
        self.told = told
    }

    public func fetched() async -> Bool {
        await served()
    }

    public func offeredTo(_ pc: Pc) {
        told(pc.name)
    }

    public func close() {
        stop()
    }
}

public enum ShareTextProblem: Error, Equatable, Sendable {
    case empty
    case tooLong
    case forbiddenCharacter
}

/// Text the wire accepts, with the sender name it will carry. The only constructor is
/// `parse`, so a `PcLink` cannot be handed anything `encrypt` would refuse.
public final class ShareText {
    public let body: String
    public let from: String

    /// The link `body` is, as the wire carries it, or nil for text.
    public var link: String? {
        if case .url(let url) = payload(for: body) { return url }
        return nil
    }

    private init(body: String, from: String) {
        self.body = body
        self.from = from
    }

    public static func parse(_ shared: String?, from: String) -> Result<ShareText, ShareTextProblem> {
        let body = sharedBody(shared)
        if body.isEmpty { return .failure(.empty) }
        let sender = senderName(from)
        do {
            try checkSealable(Message(from: sender, payload: payload(for: body)))
            return .success(ShareText(body: body, from: sender))
        } catch ProtocolError.forbiddenCharacter {
            return .failure(.forbiddenCharacter)
        } catch ProtocolError.badLength, ProtocolError.tooLarge {
            return .failure(.tooLong)
        } catch {
            // payload(for:) makes a URL payload only of what isURL accepts, and the sender
            // name has lost what the wire forbids, so nothing else can be thrown.
            preconditionFailure("unexpected refusal: \(error)")
        }
    }
}

/// A secret the version 0x02 envelope accepts, with the sender name it will carry. The only
/// constructor is `parse`. It is a different type from `ShareText` so that `PcLink.send`, the
/// classical path, cannot be handed one. The body is sent as it was copied, untrimmed, as the
/// desk apps send theirs.
public final class ShareSecret {
    public let body: String
    public let from: String

    private init(body: String, from: String) {
        self.body = body
        self.from = from
    }

    public static func parse(_ shared: String?, from: String) -> Result<ShareSecret, ShareTextProblem> {
        let body = shared ?? ""
        if body.isEmpty { return .failure(.empty) }
        let sender = senderName(from)
        do {
            try checkSecretFields(from: sender, secret: body)
            return .success(ShareSecret(body: body, from: sender))
        } catch ProtocolError.forbiddenCharacter {
            return .failure(.forbiddenCharacter)
        } catch ProtocolError.badLength {
            return .failure(.tooLong)
        } catch {
            preconditionFailure("unexpected refusal: \(error)")
        }
    }
}

/// A secret's length as the card shows it: code points, never the text.
func secretChars(_ shared: String?) -> Int {
    shared?.unicodeScalars.count ?? 0
}

/// A PC's name as the sheet may show it. The name is whatever the other device sent, so
/// anything that could reorder, hide or break a line is gone before it becomes a `Pc`. Format
/// characters go too: a zero-width one would let a copy of the last PC's name compare unequal
/// to it while looking the same.
public func pcName(_ raw: String) -> String {
    var kept = String.UnicodeScalarView()
    for c in raw.unicodeScalars {
        if isWhitespace(c) {
            kept.append(" ")
        } else if forbiddenInFrom(c) || c.properties.generalCategory == .format {
            continue
        } else {
            kept.append(c)
        }
    }
    let words = String(kept).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    let cut = String(String.UnicodeScalarView(words.unicodeScalars.prefix(nameMax)))
    let name = trimmed(cut)
    return name.isEmpty ? unnamedPc : name
}

/// What `pcName` calls a PC that sent no name the sheet may show. An app may word it for its user where it shows it.
public let unnamedPc = "Unnamed PC"

/// Shared text as it is sent and shown: without the white space around it.
func sharedBody(_ shared: String?) -> String {
    shared.map(trimmed) ?? ""
}

/// The sender name the wire will carry: what it forbids is dropped, and nothing left is "Phone".
public func senderName(_ from: String) -> String {
    let kept = String(String.UnicodeScalarView(from.unicodeScalars.filter { !forbiddenInFrom($0) }))
    let name = trimmed(kept)
    return name.isEmpty ? "Phone" : name
}

/// White space as the Android app counts it (Kotlin's `Char.isWhitespace`), so both apps trim
/// and split the same text the same way: the separators, and the ASCII controls tab through
/// carriage return and 0x1C to 0x1F. Not U+0085, which Foundation's sets include.
func isWhitespace(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0x09...0x0D, 0x1C...0x1F: return true
    default: break
    }
    switch c.properties.generalCategory {
    case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
    default: return false
    }
}

/// `s` without white space at either end, by `isWhitespace`.
func trimmed(_ s: String) -> String {
    let scalars = s.unicodeScalars
    guard let start = scalars.firstIndex(where: { !isWhitespace($0) }),
          let end = scalars.lastIndex(where: { !isWhitespace($0) })
    else { return "" }
    return String(scalars[start...end])
}
