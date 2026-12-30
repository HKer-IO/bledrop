import BledropProtocol
import CoreBluetooth
import CryptoKit
import Foundation
import os

private let sendLog = Logger(subsystem: "org.bledrop", category: "send")

/// The bledrop service and its NAME characteristic (`SPEC.md` §3). INFO is `V3GATT.info`.
public enum BledropCBUUID {
    public static let service = CBUUID(nsuuid: GATT.service)
    /// Read. Receiver display name, UTF-8, at most 20 bytes.
    public static let name = CBUUID(nsuuid: GATT.name)
}

public enum BLEError: Error, Equatable {
    /// Bluetooth is off, unsupported, or not authorized for this app.
    case unavailable(CBManagerState)
    /// No response within 30 seconds.
    case timeout
    /// The connection ended before the operation finished.
    case disconnected
    /// The peripheral lacks the bledrop service or one of its characteristics.
    case notBledrop
    /// Another operation on this link is still waiting for its response.
    case busy
    /// The receiver has no Bluetooth channel (`psm` 0, Windows): it is reached only over its
    /// local network, which this device is not on (`SPEC.md` §4.1).
    case noChannel
}

let responseTimeout: TimeInterval = 30
let idleTimeout: TimeInterval = 30

/// One CoreBluetooth operation in flight. The first of `finish`, the timeout, or `close`
/// resumes it. A timeout closes the slot, so a response that arrives late cannot finish
/// a later operation. Call everything except `wait` on `queue`.
final class Pending<T>: @unchecked Sendable {
    private enum State {
        case idle
        case waiting(id: Int, CheckedContinuation<T, Error>)
        case closed(Error)
    }

    private let queue: DispatchQueue
    private var state = State.idle
    private var lastID = 0

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Runs `start` on `queue`, then waits for `finish`. A nil `timeout` waits until `finish` or `close`.
    func wait(timeout: TimeInterval? = responseTimeout, _ start: @escaping () -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                switch state {
                case .closed(let error): return continuation.resume(throwing: error)
                case .waiting: return continuation.resume(throwing: BLEError.busy)
                case .idle: break
                }
                lastID += 1
                let id = lastID
                state = .waiting(id: id, continuation)
                if let timeout {
                    queue.asyncAfter(deadline: .now() + timeout) { [self] in
                        if case .waiting(id, _) = state { close(BLEError.timeout) }
                    }
                }
                start()
            }
        }
    }

    func finish(_ result: Result<T, Error>) {
        guard case .waiting(_, let continuation) = state else { return }
        state = .idle
        continuation.resume(with: result)
    }

    func close(_ error: Error) {
        if case .waiting(_, let continuation) = state {
            continuation.resume(throwing: error)
        }
        state = .closed(error)
    }
}

/// What a manager state means for an operation that needs Bluetooth on. Nil while the
/// state can still become `.poweredOn`.
func readiness(_ state: CBManagerState) -> Result<Void, Error>? {
    switch state {
    case .poweredOn: return .success(())
    case .unknown, .resetting: return nil
    default: return .failure(BLEError.unavailable(state))
    }
}

private func outcome(_ error: Error?) -> Result<Void, Error> {
    error.map { .failure($0) } ?? .success(())
}

/// One send's phases, for the `bledrop timing` line, compared across platforms in docs/platform-support.md. A phase
/// that did not happen stays -1. One that happened more than once, as on a reconnect, adds up.
final class SendTiming: @unchecked Sendable {
    /// The send this task times. `connect` adds to it, so every connection of a send counts.
    @TaskLocal static var current: SendTiming?

    enum Phase: String, CaseIterable { case connect, discover, kem, seal, write, ack }

    /// What was sent.
    var kind: String
    var carrier = "gatt"
    /// Always `none` since v3, which reads no receiver key; kept so the timing line keeps its fields.
    var kem = "none"
    private let started = CFAbsoluteTimeGetCurrent()
    private var phases: [Phase: Double] = [:]
    private let lock = NSLock()

    init(kind: String) {
        self.kind = kind
    }

    func add(_ phase: Phase, _ ms: Double) {
        lock.lock()
        defer { lock.unlock() }
        phases[phase, default: 0] += ms
    }

    static func add(_ phase: Phase, since start: CFAbsoluteTime) {
        current?.add(phase, (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    /// Runs `body`, its time added to `phase` of the send this task times.
    static func measure<T>(_ phase: Phase, _ body: () async throws -> T) async rethrows -> T {
        let start = CFAbsoluteTimeGetCurrent()
        defer { add(phase, since: start) }
        return try await body()
    }

    /// `measure` for sealing, which is not async.
    static func sealing<T>(_ body: () throws -> T) rethrows -> T {
        let start = CFAbsoluteTimeGetCurrent()
        defer { add(.seal, since: start) }
        return try body()
    }

    var line: String {
        lock.lock()
        defer { lock.unlock() }
        let shown = Phase.allCases.map { "\($0.rawValue)_ms=\(phases[$0].map { Int($0.rounded()) } ?? -1)" }
        let total = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
        return "bledrop timing kind=\(kind) carrier=\(carrier) kem=\(kem) \(shown.joined(separator: " ")) total_ms=\(total)"
    }

    /// Once, when the send is done: on stderr beside the other send lines, and in the unified
    /// log, where a share extension's lines can be read.
    func log() {
        let line = line
        fputs(line + "\n", stderr)
        sendLog.notice("\(line, privacy: .public)")
    }
}

public struct DiscoveredReceiver {
    public let peripheral: CBPeripheral
    /// The advertised name, at most 8 ASCII characters (SPEC section 2). NAME holds the full one.
    public let name: String?
    public let rssi: Int
}

/// Sender on `CBCentralManager`. The app needs `NSBluetoothAlwaysUsageDescription` in its `Info.plist`.
public final class BledropCentral: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let powered: Pending<Void>
    private lazy var manager = CBCentralManager(delegate: self, queue: queue)
    private var links: [UUID: CentralLink] = [:]
    private var scanning: (id: UUID, continuation: AsyncStream<DiscoveredReceiver>.Continuation)?
    public override init() {
        let queue = DispatchQueue(label: "org.bledrop.central")
        self.queue = queue
        powered = Pending(queue: queue)
        super.init()
    }

    /// Scans for receivers by service UUID, never by name. Each receiver appears once.
    /// Scanning stops when the caller stops iterating, or when Bluetooth turns off.
    public func scan() async throws -> AsyncStream<DiscoveredReceiver> {
        try await ready()
        let id = UUID()
        return AsyncStream { continuation in
            queue.async { [self] in
                scanning?.continuation.finish()
                scanning = (id, continuation)
                manager.scanForPeripherals(withServices: [BledropCBUUID.service])
            }
            continuation.onTermination = { [weak self] _ in
                self?.queue.async {
                    guard let self, self.scanning?.id == id else { return }
                    self.scanning = nil
                    self.manager.stopScan()
                }
            }
        }
    }

    /// Connects to a receiver and finds its six characteristics. Call `disconnect(_:)` when done.
    /// Reuses an already-connected link for the same peripheral when KEM needs match
    /// (keeps a classical probe open through the following send).
    /// With `discover` false the link finds no characteristics: it can open an L2CAP channel
    /// at once, and nothing else, until a later `connect` discovers on it. An open link older
    /// than `maxAge` is used only once it has lived `linkSurvives`; one cut before that is
    /// replaced by a new one.
    public func connect(
        _ peripheral: CBPeripheral, discover: Bool = true,
        maxAge: TimeInterval? = nil
    ) async throws -> CentralLink {
        try await ready()
        if let maxAge, let existing = links[peripheral.identifier], existing.isConnected, existing.age > maxAge {
            // Cancelling it does not help: iOS keeps the physical link up and hands it straight
            // back, as old as it was. Wait until the receiver cuts it, or until it is old
            // enough that this receiver evidently does not.
            fputs("bledrop: connect waits out a link \(String(format: "%.1f", existing.age)) s old\n", stderr)
            while existing.isConnected && existing.age < Self.linkSurvives {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            fputs("bledrop: connect: the old link \(existing.isConnected ? "survived" : "was cut")\n", stderr)
        }
        if let existing = links[peripheral.identifier],
           existing.isConnected,
           peripheral.state == .connected
        {
            fputs("bledrop: connect reuse peripheral=\(peripheral.identifier)\n", stderr)
            if discover && !existing.discovered {
                try await SendTiming.measure(.discover) { try await existing.discover() }
            }
            return existing
        }
        let link = CentralLink(peripheral: peripheral, queue: queue)
        do {
            try await SendTiming.measure(.connect) {
                _ = try await link.pending.wait { [self] in
                    links[peripheral.identifier] = link
                    manager.connect(peripheral)
                }
            }
            if discover {
                try await SendTiming.measure(.discover) { try await link.discover() }
            } else {
                link.attach()
            }
            return link
        } catch {
            disconnect(link)
            throw error
        }
    }

    /// BlueZ with its battery plugin cuts an iPhone's link about 3 s in. A link older than
    /// this was not cut, and will not be.
    static let linkSurvives: TimeInterval = 3.5

    /// A receiver this Mac or phone has connected to before, without scanning for it.
    public func known(_ identifier: UUID) async throws -> CBPeripheral? {
        try await ready()
        return queue.sync { manager.retrievePeripherals(withIdentifiers: [identifier]).first }
    }

    /// Drops whatever link this central holds to `peripheral`, if any.
    public func disconnect(peripheral: CBPeripheral) {
        queue.async { [self] in
            if let link = links[peripheral.identifier] { disconnect(link) }
        }
    }

    public func disconnect(_ link: CentralLink) {
        queue.async { [self] in
            let id = link.peripheral.identifier
            // Drop the map entry before cancel so a late didDisconnect cannot
            // close a newer connect() to the same peripheral (KEM resume race).
            if links[id] === link {
                links[id] = nil
            }
            link.isConnected = false
            link.pending.close(BLEError.disconnected)
            manager.cancelPeripheralConnection(link.peripheral)
        }
    }

    private func ready() async throws {
        _ = try await powered.wait(timeout: nil) { [self] in
            if let result = readiness(manager.state) { powered.finish(result) }
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if let result = readiness(central.state) { powered.finish(result) }
        guard central.state != .poweredOn else { return }
        scanning?.continuation.finish()
        for link in links.values {
            link.pending.close(BLEError.unavailable(central.state))
        }
        links = [:]
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        scanning?.continuation.yield(DiscoveredReceiver(peripheral: peripheral, name: name, rssi: RSSI.intValue))
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier] else { return }
        link.isConnected = true
        link.connectedAt = CFAbsoluteTimeGetCurrent()
        link.pending.finish(.success(Data()))
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        links.removeValue(forKey: peripheral.identifier)?.pending.close(error ?? BLEError.disconnected)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if let error {
            fputs("bledrop: didDisconnect \(peripheral.identifier) \(error)\n", stderr)
        } else {
            fputs("bledrop: didDisconnect \(peripheral.identifier)\n", stderr)
        }
        // disconnect() clears links[] before cancelPeripheralConnection, so a
        // late callback for an old session does not close a newer connect().
        guard let link = links[peripheral.identifier] else { return }
        links[peripheral.identifier] = nil
        link.isConnected = false
        link.pending.close(error ?? BLEError.disconnected)
    }
}

/// One connection to a receiver, as a `GattLink`. One operation
/// runs at a time, and each fails after 30 seconds with no response. After any timeout or
/// disconnect, every call fails, and a retry needs a new connection.
public final class CentralLink: NSObject, GattLink, CBPeripheralDelegate, @unchecked Sendable {
    public let peripheral: CBPeripheral
    let pending: Pending<Data>
    var isConnected = false
    /// When the link came up. Against BlueZ a link from an iPhone lasts about 3 s.
    var connectedAt = CFAbsoluteTimeGetCurrent()
    var age: TimeInterval { CFAbsoluteTimeGetCurrent() - connectedAt }
    private var characteristics: [UUID: CBCharacteristic] = [:]
    private var l2capChannel: CBL2CAPChannel?

    init(peripheral: CBPeripheral, queue: DispatchQueue) {
        self.peripheral = peripheral
        pending = Pending(queue: queue)
        super.init()
    }

    /// True once `discover` has found the characteristics. A link opened for L2CAP only has none.
    private(set) var discovered = false

    /// Takes the peripheral's callbacks without discovering anything: enough to open a CoC.
    func attach() {
        peripheral.delegate = self
    }

    func discover() async throws {
        peripheral.delegate = self
        // CBPeripheral often keeps the GATT DB across reconnects to the same id.
        // Reusing it avoids rediscovering 60+ KEM chars (which wedges BlueZ).
        if hydrateFromCachedServices() {
            fputs("bledrop: discover reused chars=\(characteristics.count)\n", stderr)
            discovered = true
            return
        }
        fputs("bledrop: discover services…\n", stderr)
        _ = try await pending.wait { [self] in
            peripheral.discoverServices([BledropCBUUID.service])
        }
        discovered = true
        fputs("bledrop: discover done chars=\(characteristics.count)\n", stderr)
    }

    private func hydrateFromCachedServices() -> Bool {
        characteristics.removeAll(keepingCapacity: true)
        guard let service = peripheral.services?.last(where: { $0.uuid == BledropCBUUID.service }),
              let chars = service.characteristics, !chars.isEmpty
        else { return false }
        for c in chars {
            if let uuid = UUID(uuidString: c.uuid.uuidString) { characteristics[uuid] = c }
        }
        return hasWhatIsNeeded
    }

    /// NAME: a v3 receiver serves NAME and INFO and nothing else (`SPEC.md` §3); one without
    /// INFO the caller tells apart as needing an update.
    private var hasWhatIsNeeded: Bool { characteristics[GATT.name] != nil }

    /// Whether discovery found `characteristic`.
    public func has(_ characteristic: UUID) -> Bool {
        characteristics[characteristic] != nil
    }

    /// Opens a CoC on `psm` and hands it over: the caller reads, writes and closes it.
    /// Needs no GATT discovery.
    public func openChannel(psm: UInt16) async throws -> CBL2CAPChannel {
        // No channel to open: the user must join the receiver's network, not wait on a PSM 0.
        if psm == 0 { throw BLEError.noChannel }
        _ = try await pending.wait { [self] in
            peripheral.openL2CAPChannel(CBL2CAPPSM(psm))
        }
        defer { l2capChannel = nil }
        guard let channel = l2capChannel else { throw BLEError.notBledrop }
        return channel
    }

    public func read(_ characteristic: UUID) async throws -> Data {
        try await pending.wait { [self] in
            guard let c = characteristics[characteristic] else { return pending.finish(.failure(BLEError.notBledrop)) }
            peripheral.readValue(for: c)
        }
    }

    public func write(_ characteristic: UUID, _ value: Data) async throws {
        _ = try await pending.wait { [self] in
            guard let c = characteristics[characteristic] else { return pending.finish(.failure(BLEError.notBledrop)) }
            peripheral.writeValue(value, for: c, type: .withResponse)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        // iOS leaves the service of an app that was killed in its GATT table, so a live receiver
        // can show the service more than once. Only the newest, listed last (highest handles),
        // still has an app behind it, as Android's `maxByOrNull { it.instanceId }`.
        guard let service = peripheral.services?.last(where: { $0.uuid == BledropCBUUID.service }) else {
            return pending.finish(.failure(error ?? BLEError.notBledrop))
        }
        peripheral.discoverCharacteristics([BledropCBUUID.name, CBUUID(nsuuid: V3GATT.info)], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if let uuid = UUID(uuidString: c.uuid.uuidString) { characteristics[uuid] = c }
        }
        let complete = hasWhatIsNeeded
        pending.finish(error.map { .failure($0) } ?? (complete ? .success(Data()) : .failure(BLEError.notBledrop)))
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        pending.finish(error.map { .failure($0) } ?? .success(characteristic.value ?? Data()))
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        pending.finish(error.map { .failure($0) } ?? .success(Data()))
    }

    public func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        if let error {
            pending.finish(.failure(error))
            return
        }
        guard let channel else {
            pending.finish(.failure(BLEError.notBledrop))
            return
        }
        l2capChannel = channel
        pending.finish(.success(Data()))
    }
}

/// v3's GATT characteristic (`SPEC.md` §3).
public enum V3GATT {
    public static let info = UUID(uuidString: "6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001")!
}

/// A second protocol beside v1/v2 (v3, `SPEC.md`): its own unencrypted L2CAP
/// channel, and a read-only characteristic that names it. The app implements it; the
/// peripheral publishes both and routes the channel's connections.
public protocol ExtraChannel: AnyObject {
    var characteristic: CBUUID { get }
    /// The characteristic's value once the channel is published on `psm`.
    func value(psm: UInt16) -> Data
    /// A sender opened the channel. Called on the peripheral's queue: serve elsewhere.
    func serve(_ channel: CBL2CAPChannel)
    /// The value for one read by `peer` (a central's identifier), from `base`, the value
    /// `value(psm:)` gave: v3 adds a per-read token when it listens on the local network.
    func read(_ base: Data, peer: String) -> Data
}

public extension ExtraChannel {
    func read(_ base: Data, peer: String) -> Data { base }
}

