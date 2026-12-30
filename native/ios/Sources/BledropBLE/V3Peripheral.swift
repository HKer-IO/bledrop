import BledropProtocol
import CoreBluetooth
import Foundation

/// A v3 receiver on `CBPeripheralManager` (`SPEC.md` §3): the service with NAME and
/// INFO, and v3's unencrypted LE L2CAP CoC, which `channel` serves. INFO is answered only once
/// the channel is published, so it never names a PSM nothing listens on. The app needs
/// `NSBluetoothAlwaysUsageDescription`. iOS stops advertising the service UUID to non-iOS
/// scanners in the background, so receive in the foreground.
public final class V3Peripheral: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    /// Messages `channel` delivered, for the app's prompts. The stream holds 2 while the app
    /// shows a third, and drops newer ones.
    public let messages: AsyncStream<Incoming>
    /// Latest `CBPeripheralManager` state. The host re-runs `start()` after a Bluetooth toggle.
    public private(set) var bluetoothState: CBManagerState = .unknown
    /// The published PSM, or 0 while none is.
    public private(set) var l2capPsm: CBL2CAPPSM = 0
    /// Called on the peripheral queue whenever `bluetoothState` changes.
    public var onBluetoothStateChange: ((CBManagerState) -> Void)?
    private let channel: ExtraChannel
    private let name: Data
    private let advertisedName: String?
    private let inbox: AsyncStream<Incoming>.Continuation
    private let queue = DispatchQueue(label: "org.bledrop.v3peripheral")
    private let powered: Pending<Void>
    private let pending: Pending<Void>
    private lazy var manager = CBPeripheralManager(delegate: self, queue: queue)
    /// INFO's bytes once the channel is published. Peripheral queue.
    private var info: Data?

    /// `name` is served on NAME. On macOS the advertisement carries no local name: with one,
    /// CoreBluetooth drops the service UUID from the packet on some Macs.
    public init(name: String, channel: ExtraChannel) {
        self.channel = channel
        self.name = truncatedName(name)
        #if os(macOS)
        advertisedName = nil
        #else
        advertisedName = advertisedNameFor(name)
        #endif
        (messages, inbox) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(2))
        powered = Pending(queue: queue)
        pending = Pending(queue: queue)
        super.init()
    }

    /// Publishes the service and the channel, then advertises. Calling again restarts.
    public func start() async throws {
        // Do not touch `manager` before powered.wait: creating it early can deliver
        // DidUpdateState before anything waits, and hang forever.
        _ = try await powered.wait(timeout: nil) { [self] in
            if let result = readiness(manager.state) { powered.finish(result) }
        }
        try await pending.wait { [self] in
            takeDown()
            let service = CBMutableService(type: BledropCBUUID.service, primary: true)
            service.characteristics = [
                CBMutableCharacteristic(type: BledropCBUUID.name, properties: .read, value: name, permissions: .readable),
                // Value nil: reads reach the delegate, which answers once the PSM is known.
                CBMutableCharacteristic(type: channel.characteristic, properties: .read, value: nil, permissions: .readable),
            ]
            manager.add(service)
        }
        try await pending.wait { [self] in
            manager.publishL2CAPChannel(withEncryption: false)
        }
        fputs("bledrop: v3 peripheral published psm=\(l2capPsm)\n", stderr)
        try await pending.wait { [self] in
            var data: [String: Any] = [CBAdvertisementDataServiceUUIDsKey: [BledropCBUUID.service]]
            if let advertisedName { data[CBAdvertisementDataLocalNameKey] = advertisedName }
            manager.startAdvertising(data)
        }
    }

    public func stop() {
        queue.async { [self] in takeDown() }
    }

    /// Queue a message the channel took, for the prompts. False when the queue is full.
    public func deliver(_ incoming: Incoming) -> Bool {
        if case .enqueued = inbox.yield(incoming) { return true }
        return false
    }

    /// Peripheral queue.
    private func takeDown() {
        manager.stopAdvertising()
        if l2capPsm != 0 { manager.unpublishL2CAPChannel(l2capPsm) }
        l2capPsm = 0
        info = nil
        manager.removeAllServices()
    }

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        bluetoothState = peripheral.state
        onBluetoothStateChange?(peripheral.state)
        if let result = readiness(peripheral.state) { powered.finish(result) }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        pending.finish(error.map { .failure($0) } ?? .success(()))
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?) {
        if let error {
            pending.finish(.failure(error))
            return
        }
        l2capPsm = PSM
        info = channel.value(psm: UInt16(PSM))
        pending.finish(.success(()))
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        pending.finish(error.map { .failure($0) } ?? .success(()))
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == channel.characteristic, let base = info else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        // Per read: with LAN on, each GATT connection gets its own token (`SPEC.md` §4.1).
        // Parts of one long read come within moments and see the same one.
        let value = channel.read(base, peer: request.central.identifier.uuidString)
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        if let error {
            fputs("bledrop: v3 channel open failed: \(error)\n", stderr)
            return
        }
        guard let channel, l2capPsm != 0, channel.psm == l2capPsm else { return }
        self.channel.serve(channel)
    }
}
