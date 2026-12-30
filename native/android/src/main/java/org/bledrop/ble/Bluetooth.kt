package org.bledrop.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothSocket
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.ParcelUuid
import java.io.Closeable
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.withContext
import org.bledrop.Gatt
import org.bledrop.GattLink
import org.bledrop.SendTiming

/**
 * Whether a receiver serves what a sender needs to tell what it is: NAME. A v3 receiver serves
 * NAME and INFO only; one without INFO is told apart later as needing an update.
 */
internal fun hasWhatIsNeeded(found: Set<UUID>): Boolean = Gatt.NAME in found

private val EMPTY = ByteArray(0)

/** A receiver that [BledropSender.scan] found. [name] is the advertised name, if any. NAME holds the full one. */
data class DiscoveredReceiver(val device: BluetoothDevice, val name: String?, val rssi: Int)

/**
 * Sender on `BluetoothLeScanner` and `BluetoothGatt`. The app must hold BLUETOOTH_SCAN and
 * BLUETOOTH_CONNECT on API 31 and later, or ACCESS_FINE_LOCATION before that.
 */
@SuppressLint("MissingPermission")
class BledropSender(private val context: Context) {
    /** Scans for receivers by service UUID, never by name. Each device appears once. Scanning stops with the collector. */
    fun scan(): Flow<DiscoveredReceiver> = callbackFlow {
        val scanner = context.getSystemService(BluetoothManager::class.java).adapter?.bluetoothLeScanner
            ?: throw BluetoothException("Bluetooth is off")
        val seen = HashMap<String, String?>()
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val address = result.device.address
                val name = result.scanRecord?.deviceName
                // Report a device again when a later packet carries the local name the first one lacked.
                if (!seen.containsKey(address) || (name != null && seen[address].isNullOrBlank())) {
                    seen[address] = name
                    trySend(DiscoveredReceiver(result.device, name, result.rssi))
                }
            }

            override fun onScanFailed(errorCode: Int) {
                close(BluetoothException("scan failed", errorCode))
            }
        }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(Gatt.SERVICE)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, callback)
        awaitClose { runCatching { scanner.stopScan(callback) } }
    }

    /** Connects to a receiver and finds its six characteristics. Close the connection when done. */
    suspend fun connect(device: BluetoothDevice): GattConnection = connect(device, SendTiming())

    /** As [connect], with the phases counted into [timing], which one send shares across its connections. */
    internal suspend fun connect(device: BluetoothDevice, timing: SendTiming): GattConnection {
        val connection = GattConnection()
        connection.timing = timing
        try {
            val t0 = System.nanoTime()
            connection.ops.run {
                connection.gatt = device.connectGatt(context, false, connection, BluetoothDevice.TRANSPORT_LE)
                connection.gatt != null
            }
            timing.connected(SendTiming.msSince(t0))
            val t1 = System.nanoTime()
            connection.ops.run { connection.gatt!!.discoverServices() }
            timing.discovered(SendTiming.msSince(t1))
        } catch (e: Throwable) {
            connection.close()
            throw e
        }
        return connection
    }
}

/**
 * One connection to a receiver, as a [GattLink]. One operation runs at a time, and each fails
 * after 30 seconds with no response. After a timeout or a disconnect, every call fails, and a
 * retry needs a new connection.
 */
@SuppressLint("MissingPermission")
class GattConnection internal constructor() : BluetoothGattCallback(), GattLink, Closeable {
    internal val ops = Pending<ByteArray>()
    @Volatile internal var gatt: BluetoothGatt? = null
    @Volatile private var characteristics: Map<UUID, BluetoothGattCharacteristic> = emptyMap()
    /** The send this connection serves, for the `bledrop timing` line. */
    @Volatile var timing: SendTiming = SendTiming()
        internal set

    override suspend fun read(characteristic: UUID): ByteArray {
        val c = find(characteristic)
        val t0 = System.nanoTime()
        val value = ops.run { gatt!!.readCharacteristic(c) }
        timing.discovered(SendTiming.msSince(t0))
        return value
    }

    override suspend fun write(characteristic: UUID, value: ByteArray) {
        val c = find(characteristic)
        val t0 = System.nanoTime()
        writeOnce(c, value)
        timing.written(SendTiming.msSince(t0))
    }

    @Suppress("DEPRECATION")
    private suspend fun writeOnce(c: BluetoothGattCharacteristic, value: ByteArray) {
        ops.run {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gatt!!.writeCharacteristic(c, value, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                    BluetoothStatusCodes.SUCCESS
            } else {
                c.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                c.value = value
                gatt!!.writeCharacteristic(c)
            }
        }
    }

    /** The receiver's Bluetooth address, while connected. */
    val address: String? get() = gatt?.device?.address

    /** [address]'s type, public or random, where Android says (API 35); null before. */
    val addressType: Int?
        get() = if (Build.VERSION.SDK_INT >= 35) gatt?.device?.addressType else null

    /** Whether the receiver serves [uuid] (INFO is there only on a v3 receiver). */
    fun has(uuid: UUID): Boolean = characteristics.containsKey(uuid)

    /** As [withL2cap], for a v3 channel (`SPEC.md` §4). */
    /** As [withL2cap]; a result [keepOpen] says yes to leaves the socket open, for whoever took it over. */
    suspend fun <T> withChannel(psm: Int, keepOpen: (T) -> Boolean = { false }, block: (BluetoothSocket) -> T): T {
        // `psm` 0 (Windows): reached only over its local network (`SPEC.md` §4.1).
        if (psm == 0) throw BluetoothException(NO_CHANNEL)
        return withL2cap(psm, keepOpen, block)
    }

    /**
     * A new insecure CoC to [psm] on this device, from a thread that may block (a pairing's,
     * resuming on a new link once the first dropped: `SPEC.md` §6.1). Android brings
     * the link up for it. The caller closes the socket.
     */
    fun openChannelNow(psm: Int): BluetoothSocket {
        if (psm == 0) throw BluetoothException(NO_CHANNEL)
        val device = gatt?.device ?: throw BluetoothException("no device")
        val socket = device.createInsecureL2capChannel(psm)
        try {
            socket.connect()
        } catch (e: Exception) {
            runCatching { socket.close() }
            throw e
        }
        return socket
    }

    /** Opens an insecure CoC to [psm] on the IO dispatcher, runs [block], and closes the socket. */
    private suspend fun <T> withL2cap(psm: Int, keepOpen: (T) -> Boolean = { false }, block: (BluetoothSocket) -> T): T {
        val device = gatt?.device ?: throw BluetoothException("no device")
        return withContext(Dispatchers.IO) {
            var socket: BluetoothSocket? = null
            var keep = false
            try {
                socket = device.createInsecureL2capChannel(psm)
                socket.connect()
                block(socket).also { keep = keepOpen(it) }
            } finally {
                if (!keep) runCatching { socket?.close() }
            }
        }
    }

    override fun close() {
        ops.close(BluetoothException("closed"))
        val g = gatt
        gatt = null
        g?.disconnect()
        g?.close()
    }

    private fun find(uuid: UUID) = characteristics[uuid] ?: throw BluetoothException("not a bledrop receiver")

    override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
        if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
            ops.finish(EMPTY)
        } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
            ops.close(BluetoothException("disconnected", status))
        }
    }

    override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
        // iOS leaves the service of an app that was killed in its GATT table, so a live receiver can
        // show the service more than once. Only the newest, with the highest handles, still has an
        // app behind it: a read of INFO on an older one fails with ATT error 10.
        val found =
            gatt.services.filter { it.uuid == Gatt.SERVICE }.maxByOrNull { it.instanceId }
                ?.characteristics.orEmpty().associateBy { it.uuid }
        when {
            status != BluetoothGatt.GATT_SUCCESS -> ops.fail(BluetoothException("service discovery failed", status))
            !hasWhatIsNeeded(found.keys) -> ops.fail(BluetoothException("not a bledrop receiver"))
            else -> {
                characteristics = found
                ops.finish(EMPTY)
            }
        }
    }

    override fun onCharacteristicRead(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
        status: Int,
    ) = answer(status, value)

    // API 33 and later deliver the value to the overload above, so this one answers only before that.
    @Suppress("OVERRIDE_DEPRECATION", "DEPRECATION")
    override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) answer(status, characteristic.value ?: EMPTY)
    }

    override fun onCharacteristicWrite(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) =
        answer(status, EMPTY)

    private fun answer(status: Int, value: ByteArray) {
        if (status == BluetoothGatt.GATT_SUCCESS) ops.finish(value) else ops.fail(BluetoothException("ATT error $status", status))
    }
}
