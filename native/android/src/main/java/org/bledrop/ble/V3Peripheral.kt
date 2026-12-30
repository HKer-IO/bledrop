package org.bledrop.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.os.ParcelUuid
import android.util.Log
import java.io.IOException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import org.bledrop.Gatt
import org.bledrop.Incoming
import org.bledrop.V3Event
import org.bledrop.V3Pairs
import org.bledrop.V3Receiver
import org.bledrop.V3Sender
import org.bledrop.truncatedName


/**
 * The receiver's prompt queue: it holds 2 messages while the app shows a third, and refuses
 * newer ones. Unlike `BufferOverflow.DROP_LATEST`, whose `trySend` reports success for a
 * message it discards, a full channel fails `trySend`, so a caller can tell a queued message
 * from a dropped one.
 */
internal fun <T> promptQueue(): Channel<T> = Channel(2)

/**
 * A v3 receiver (`SPEC.md` §3) on `BluetoothGattServer` and `BluetoothLeAdvertiser`:
 * the service with NAME and INFO, and v3's unencrypted LE CoC. INFO is in the table only once
 * the channel listens, so it never names a PSM nothing serves. The app must hold
 * BLUETOOTH_CONNECT and BLUETOOTH_ADVERTISE. Advertise only while a user can answer a prompt.
 */
@SuppressLint("MissingPermission")
class V3Peripheral(
    private val context: Context,
    name: String,
    private val pairs: V3Pairs,
    /** Pairing codes and outcomes, for the app to show. */
    private val events: (V3Event) -> Unit = {},
) {
    private val inbox = promptQueue<Incoming>()
    /** NAME's bytes. */
    private val nameValue = truncatedName(name)

    /** What senders delivered, for the app's prompts. Holds 2 while the app shows a third, and drops newer ones. */
    val messages: ReceiveChannel<Incoming> get() = inbox

    @Volatile private var server: BluetoothGattServer? = null
    @Volatile private var listener: BluetoothServerSocket? = null
    @Volatile private var info: ByteArray? = null
    @Volatile private var receiver: V3Receiver? = null
    @Volatile private var steps = Pending<Unit>()

    private val advertising = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) = steps.finish(Unit)

        override fun onStartFailure(errorCode: Int) = steps.fail(BluetoothException("advertising failed", errorCode))
    }

    private val callback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            if (status == BluetoothGatt.GATT_SUCCESS) steps.finish(Unit) else steps.fail(BluetoothException("addService failed", status))
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic,
        ) {
            val value =
                when (characteristic.uuid) {
                    Gatt.NAME -> nameValue
                    V3Sender.INFO -> info?.let { base -> receiver?.read(base, device.address) ?: base }
                    else -> null
                }
            if (value == null || offset > value.size) {
                server?.sendResponse(device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, offset, null)
                return
            }
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value.copyOfRange(offset, value.size))
        }
    }

    /** Listens, publishes the service and starts advertising it. Calling it again restarts all three. */
    suspend fun start() {
        stop()
        steps = Pending()
        val manager = context.getSystemService(BluetoothManager::class.java)
        try {
            val advertiser = manager.adapter?.bluetoothLeAdvertiser
                ?: throw BluetoothException("Bluetooth is off or cannot advertise")
            val server = manager.openGattServer(context, callback) ?: throw BluetoothException("cannot open a GATT server")
            this.server = server
            listen(manager)
            steps.run { server.addService(service()) }
            val settings = AdvertiseSettings.Builder()
                .setConnectable(true)
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                // Android's default, medium, is -7 dBm on a Seeker: a desktop across the room
                // heard it near -75 dBm, too seldom for its scan, where a phone at its own
                // default came in near -47.
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
                .setTimeout(0)
                .build()
            val data = AdvertiseData.Builder().addServiceUuid(ParcelUuid(Gatt.SERVICE)).build()
            val name = AdvertiseData.Builder().setIncludeDeviceName(true).build()
            try {
                steps.run { advertiser.startAdvertising(settings, data, name, advertising); true }
            } catch (e: BluetoothException) {
                if (e.status != AdvertiseCallback.ADVERTISE_FAILED_DATA_TOO_LARGE) throw e
                steps.run { advertiser.startAdvertising(settings, data, advertising); true }
            }
        } catch (e: Throwable) {
            stop()
            throw e
        }
    }

    /** Whether shared storage has room for [bytes] more, with 64 MiB to spare. */
    private fun hasRoom(bytes: Long): Boolean =
        runCatching {
            @Suppress("DEPRECATION")
            android.os.StatFs(android.os.Environment.getExternalStorageDirectory().path).availableBytes - (64L shl 20) >= bytes
        }.getOrDefault(true)

    /** The channel, and the INFO that names it. Without it nothing can reach this phone, so a failure throws. */
    private fun listen(manager: BluetoothManager) {
        val listener =
            try {
                manager.adapter.listenUsingInsecureL2capChannel()
            } catch (e: Exception) {
                throw BluetoothException("cannot listen for v3: $e")
            }
        // Files (SPEC.md §8) are put to the user as any transfer. Answered at once:
        // too large when there is no room for them, busy when the prompts are full.
        val v3 =
            V3Receiver(pairs, { inbox.trySend(it).isSuccess }, events) { offer ->
                when {
                    !hasRoom(offer.plain) -> 2
                    inbox.trySend(Incoming.Transfer(offer.transferOffer())).isSuccess -> 0
                    else -> 3
                }
            }
        val info = v3.info(listener.psm)
        this.listener = listener
        this.info = info
        this.receiver = v3
        Log.i(TAG, "v3 listening on PSM ${listener.psm}")
        // Senders on the same network come over TCP too (SPEC.md §4.1): a paired one straight.
        runCatching { v3.startLan(context, info) }.onFailure { Log.i(TAG, "v3 tcp: $it") }
        Thread(
            {
                while (true) {
                    val socket =
                        try {
                            listener.accept()
                        } catch (_: IOException) {
                            break
                        }
                    Thread({
                        try {
                            v3.serve(socket, info)
                        } catch (e: Exception) {
                            Log.i(TAG, "v3 channel ended: $e")
                        } finally {
                            runCatching { socket.close() }
                        }
                    }, "bledrop-v3").apply { isDaemon = true }.start()
                }
            },
            "bledrop-v3-accept",
        ).apply { isDaemon = true }.start()
    }

    /** Stops advertising, the channel and the GATT server. */
    fun stop() {
        runCatching { listener?.close() }
        listener = null
        info = null
        receiver?.stopLan()
        receiver = null
        val advertiser = context.getSystemService(BluetoothManager::class.java).adapter?.bluetoothLeAdvertiser
        runCatching { advertiser?.stopAdvertising(advertising) }
        steps.close(BluetoothException("stopped"))
        server?.close()
        server = null
    }

    private fun service() =
        BluetoothGattService(Gatt.SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY).apply {
            for (uuid in listOf(Gatt.NAME, V3Sender.INFO)) {
                addCharacteristic(
                    BluetoothGattCharacteristic(
                        uuid,
                        BluetoothGattCharacteristic.PROPERTY_READ,
                        BluetoothGattCharacteristic.PERMISSION_READ,
                    ),
                )
            }
        }

    private companion object {
        const val TAG = "bledrop"
    }
}
