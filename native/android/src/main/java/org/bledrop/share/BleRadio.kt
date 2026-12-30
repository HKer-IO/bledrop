package org.bledrop.share

import android.Manifest
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.os.Build
import android.util.Log
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.map
import org.bledrop.Gatt
import org.bledrop.ble.BledropSender
import org.bledrop.SendTiming
import org.bledrop.ble.GattConnection

/** [Radio] over [BledropSender]. Every send goes over v3 (`SPEC.md`). */
class BleRadio(
    context: Context,
    /** The pair records: a share to a paired receiver goes PAIRED, any other ANON. */
    private val v3Pairs: org.bledrop.V3Pairs? = null,
    /**
     * The code a PC shows, typed, to pair with it and send a secret (`SPEC.md` §6);
     * null when the user cancels. `again` after a code that was not 6 digits. Without it, a
     * secret to a PC this phone is not paired with cannot go.
     */
    private val askCode: (suspend (name: String, again: Boolean) -> String?)? = null,
) : Radio {
    private val context = context.applicationContext
    private val sender = BledropSender(this.context)
    private var permissionRefused = false

    /**
     * Call when a permission request came back denied and the system will not show its dialog
     * again. Only an Activity can tell, so it tells the radio, and [problem] reports it.
     */
    fun permissionRefused() {
        permissionRefused = true
    }

    // Permission first: asking the system to turn Bluetooth on needs BLUETOOTH_CONNECT.
    override fun problem(): RadioProblem? = when {
        PERMISSIONS.any { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED } ->
            if (permissionRefused) RadioProblem.PermissionRefused else RadioProblem.PermissionMissing
        context.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled != true ->
            RadioProblem.BluetoothOff
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S && !locationOn() -> RadioProblem.LocationOff
        else -> null
    }

    private fun locationOn(): Boolean {
        val manager = context.getSystemService(LocationManager::class.java) ?: return true
        return manager.isLocationEnabled
    }

    override fun scan(): Flow<Sighting> =
        sender.scan()
            .map<_, Sighting> { BleSighting(it.device, it.rssi) }
            .catch { throw radioFailure(it) }

    private val known = KnownReceivers(this.context)

    private inner class BleSighting(private val device: BluetoothDevice, override val rssi: Int) : Sighting {
        override val id: String get() = device.address

        /**
         * A paired v3 receiver this sheet has already read opens with no connection at all: its
         * send goes straight over a CoC ([DirectLink]). Any other opens over GATT.
         */
        override suspend fun open(): PcLink = direct() ?: openGatt()

        private fun direct(): PcLink? {
            if (org.bledrop.V3Sender.benchAnon) return null
            val pairs = v3Pairs ?: return null
            val seen = known[device.address] ?: return null
            val pair = pairs.get(seen.deviceId) ?: return null
            // Once a day a receiver kept with no local network opens over GATT, whose INFO says
            // whether it has one now (`SPEC.md` §4.1).
            if (runCatching { pairs.lanCheckDue(seen.deviceId, seen.info) }.getOrDefault(false)) return null
            return DirectLink(seen.pc, device, seen.info, pair, this)
        }

        /**
         * Connects and reads the name and INFO. A receiver with no INFO needs a newer Sidepass:
         * it opens as one that `speaksV3` not, named by its Bluetooth address.
         */
        suspend fun openGatt(): PcLink = overRadio {
            val connection = sender.connect(device)
            try {
                val name = pcName(String(connection.read(Gatt.NAME), Charsets.UTF_8))
                if (!connection.has(org.bledrop.V3Sender.INFO)) {
                    val key = checkNotNull(PcKey.parse(addressId(device.address)))
                    return@overRadio BleLink(Pc(name, key), connection, device, null)
                }
                val info = connection.read(org.bledrop.V3Sender.INFO).joinToString("") { "%02x".format(it) }
                val parsed =
                    try {
                        org.bledrop.V3Sender.parseInfo(info)
                    } catch (e: LinkageError) {
                        throw RadioException("no v3 core in this build", e)
                    }
                val deviceId = parsed.getString("device_id")
                val key = PcKey.parseHex(deviceId) ?: throw RadioException("not a Sidepass receiver")
                val pc = Pc(name, key)
                val pair = if (org.bledrop.V3Sender.benchAnon) null else v3Pairs?.get(deviceId)
                // Kept for [direct] next time: only a paired receiver opens with no connection.
                if (pair != null) known[device.address] = Known(pc, info, deviceId)
                BleLink(pc, connection, device, V3Read(info, parsed, pair != null))
            } catch (e: Throwable) {
                runCatching { connection.close() }
                throw e
            }
        }
    }

    /**
     * A paired v3 receiver, opened with no connection: a link, text, secret or files go over a
     * CoC that is the first connection, as the Mac's direct send does. When that channel will
     * not open, nothing was sent, and the share reads the PC over GATT.
     */
    private inner class DirectLink(
        override val pc: Pc,
        private val device: BluetoothDevice,
        private val info: String,
        private val pair: org.bledrop.V3Pair,
        private val sighting: BleSighting,
    ) : PcLink {
        private var gatt: PcLink? = null

        /** The GATT link, opened on first need. Only to the `device_id` the sheet showed. */
        private suspend fun overGatt(): PcLink =
            gatt ?: sighting.openGatt().also { opened ->
                if (opened.pc.key != pc.key) {
                    known.remove(device.address)
                    runCatching { opened.close() }
                    throw KeyChangedException(opened.pc.key)
                }
                gatt = opened
            }

        /** True when sent; false, with nothing sent, when the channel did not open. */
        private suspend fun direct(body: String, from: String, secret: Boolean): Boolean {
            val t0 = System.nanoTime()
            val result =
                try {
                    overRadio {
                        withContext(Dispatchers.IO) { org.bledrop.V3Sender.sendOnDevice(device, info, pair, from, body, secret) }
                    }
                } catch (e: RadioException) {
                    // Nothing went out: GATT may still deliver it. After MSG, the PC may have it.
                    if (e.cause is org.bledrop.V3MaybeSentException) throw MaybeSentException(e.message ?: "v3 failed", e)
                    val why = e.cause as? org.bledrop.V3NotSentException ?: throw e
                    Log.i("bledrop", "v3 direct to ${pc.name}: ${why.message}; over GATT")
                    known.remove(device.address)
                    return false
                } catch (e: LinkageError) {
                    throw RadioException("no v3 core in this build", e)
                }
            val total = SendTiming.msSince(t0).toDouble()
            Log.i("bledrop", result.line("v3-direct" + if (secret) "-secret" else "", 0.0, total))
            if (result.outcome != "queued") throw RadioException("the receiver answered ${result.outcome}")
            known.touch(device.address)
            // Its kept local address did not answer (a new port, or another network): the next
            // share reads INFO again over GATT.
            if (org.bledrop.V3Lan.stale(info)) known.remove(device.address)
            return true
        }

        override suspend fun send(text: ShareText) {
            if (!direct(text.body, text.from, secret = false)) overGatt().send(text)
        }

        override suspend fun secret(secret: ShareSecret) {
            if (!direct(secret.body, secret.from, secret = true)) overGatt().secret(secret)
        }

        /** Over a CoC that is the first connection; over GATT when it will not open. */
        override suspend fun offerV3(files: FileOffer, from: String): Boolean {
            val out = v3Files(files)
            val t0 = System.nanoTime()
            val result =
                try {
                    overRadio { withContext(Dispatchers.IO) { org.bledrop.V3Sender.sendOnDevice(device, info, pair, from, out) } }
                } catch (e: RadioException) {
                    if (e.cause is org.bledrop.V3MaybeSentException) throw MaybeSentException(e.message ?: "v3 failed", e)
                    val why = e.cause as? org.bledrop.V3NotSentException ?: throw e
                    Log.i("bledrop", "v3 direct files to ${pc.name}: ${why.message}; over GATT")
                    known.remove(device.address)
                    return overGatt().offerV3(files, from)
                } catch (e: LinkageError) {
                    throw RadioException("no v3 core in this build", e)
                }
            Log.i("bledrop", result.line("v3-direct-files", 0.0, SendTiming.msSince(t0).toDouble()))
            if (org.bledrop.V3Lan.stale(info)) known.remove(device.address)
            return queuedOrUnsupported(result.outcome)
        }

        override val paired: Boolean get() = true
        override val speaksV3: Boolean get() = true
        private val flags by lazy { runCatching { org.bledrop.V3Sender.parseInfo(info) }.getOrNull() }
        override val takesUnpaired: Boolean get() = flags?.optBoolean("unpaired") ?: true
        override val takesPairing: Boolean get() = flags?.optBoolean("pairing") ?: true

        override suspend fun pairAndSend(secret: ShareSecret, left: () -> Boolean): Boolean = false

        override fun close() {
            gatt?.let { runCatching { it.close() } }
        }
    }

    /** INFO as read at open, parsed, and whether this phone is paired with its receiver. */
    private class V3Read(val info: String, val parsed: org.json.JSONObject, val paired: Boolean)

    /** A PC read over GATT. Every send goes to the `device_id` the sheet showed, PAIRED or ANON. */
    private inner class BleLink(
        override val pc: Pc,
        private val connection: GattConnection,
        private val device: BluetoothDevice,
        /** Null for a PC with no INFO: nothing goes to it. */
        private val v3: V3Read?,
    ) : PcLink {
        override val speaksV3: Boolean get() = v3 != null
        override val paired: Boolean get() = v3?.paired == true
        override val takesUnpaired: Boolean get() = v3?.parsed?.optBoolean("unpaired") == true
        override val takesPairing: Boolean get() = v3?.parsed?.optBoolean("pairing") == true

        /** PAIRED when paired, else ANON: the session sends only what the PC takes. */
        private suspend fun v3(out: org.bledrop.V3Out, from: String, kind: String): org.bledrop.V3Result {
            val pairs = v3Pairs ?: throw RadioException("this app keeps no pairs")
            v3 ?: throw RadioException("${pc.name} has no v3")
            val t0 = System.nanoTime()
            val result =
                try {
                    overRadio { org.bledrop.V3Sender.send(connection, pairs, from, out) }
                } catch (e: RadioException) {
                    if (e.cause is org.bledrop.V3MaybeSentException) throw MaybeSentException(e.message ?: "v3 failed", e)
                    throw e
                } catch (e: LinkageError) {
                    throw RadioException("no v3 core in this build", e)
                }
            val timing = connection.timing
            val total = maxOf(0L, timing.connectMs) + maxOf(0L, timing.discoverMs) + SendTiming.msSince(t0)
            Log.i("bledrop", result.line((if (result.paired) "v3-paired" else "v3-anon") + kind, timing.connectMs.toDouble(), total.toDouble()))
            return result
        }

        override suspend fun send(text: ShareText) {
            val result = v3(org.bledrop.V3Out.Text(text.body, secret = false), text.from, "")
            if (result.outcome != "queued") throw RadioException("the receiver answered ${result.outcome}")
        }

        /** PAIRED only: the session pairs first ([pairAndSend]) for an unpaired PC. */
        override suspend fun secret(secret: ShareSecret) {
            if (!paired) throw RadioException("a secret goes PAIRED only")
            val result = v3(org.bledrop.V3Out.Text(secret.body, secret = true), secret.from, "-secret")
            if (result.outcome != "queued") throw RadioException("the receiver answered ${result.outcome}")
        }

        /** PAIRED, or ANON when not paired (`SPEC.md` §8.1): what must be private goes through pairing. */
        override suspend fun offerV3(files: FileOffer, from: String): Boolean {
            return queuedOrUnsupported(v3(v3Files(files), from, "-files").outcome)
        }

        /** Over TCP with this read's token first, else the CoC; resumes a cut link (§6.1). */
        override suspend fun pairAndSend(secret: ShareSecret, left: () -> Boolean): Boolean {
            val pairs = v3Pairs ?: return false
            val ask = askCode ?: return false
            var asked = 0
            val t0 = System.nanoTime()
            val result =
                try {
                    org.bledrop.V3Sender.pair(connection, pairs, secret.from, first = secret.body) { name ->
                        // Nothing goes out behind a user who left while the code was asked.
                        if (left()) null else ask(name, asked++ > 0)?.takeUnless { left() }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: LinkageError) {
                    Log.w("bledrop", "v3 core missing: $e")
                    return false
                }
            Log.i("bledrop", result.line("v3-pair-secret", connection.timing.connectMs.toDouble(), SendTiming.msSince(t0).toDouble()))
            when (result.outcome) {
                "paired" -> {}
                "cancelled" -> throw CodeCancelledException()
                else -> throw RadioException("pairing with ${pc.name}: ${result.outcome}")
            }
            return true
        }

        // Runs in finally blocks, where a throw would replace the outcome of the share.
        override fun close() {
            runCatching { connection.close() }
        }
    }

    companion object {
        /** What the app must hold before [scan] or [Sighting.open] can work. */
        val PERMISSIONS: List<String> =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                listOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
            } else {
                listOf(Manifest.permission.ACCESS_FINE_LOCATION)
            }
    }
}

/**
 * The Android Bluetooth stack throws more than it documents: IllegalStateException when the
 * adapter turns off under a scan start, SecurityException, a dead binder. The sheet shows
 * every one of them as a failed attempt, so none may leave here as anything but a
 * [RadioException]. Cancellation is not a failure and passes through.
 */
private fun radioFailure(e: Throwable): Throwable = when (e) {
    is CancellationException, is RadioException, is KeyChangedException, is CodeCancelledException,
    is MaybeSentException, is PcRefusedException -> e
    is Exception -> RadioException(e.message ?: "Bluetooth failed", e)
    else -> e
}

private inline fun <T> overRadio(block: () -> T): T =
    try {
        block()
    } catch (e: Exception) {
        throw radioFailure(e)
    }

/** A [FileOffer] served for v3, as the session sends it. */
private fun v3Files(files: FileOffer): org.bledrop.V3Out.Files {
    val arm = files.arm ?: throw RadioException("files not served for v3")
    val at = files.at.mapNotNull { if (it.via == "l2cap") org.bledrop.V3_AT_L2CAP else it.url }
    return org.bledrop.V3Out.Files(files.items, at, arm, files.coc)
}

/**
 * Queued is sent; `unsupported` is nothing offered: the PC takes no files. Any other answer
 * (too large, busy, refused) is the PC's: offering again would only be refused again.
 */
private fun queuedOrUnsupported(outcome: String): Boolean = when (outcome) {
    "queued" -> true
    "unsupported" -> false
    "too_large" -> throw PcRefusedException(tooLarge = true)
    "busy" -> throw PcRefusedException(tooLarge = false)
    else -> throw MaybeSentException("the receiver answered $outcome", null)
}

/**
 * A stand-in identity for a receiver with no INFO, which has no `device_id`: its address,
 * padded to 16 bytes. It only names the PC on the failure that says to update it.
 */
internal fun addressId(address: String): ByteArray {
    val bytes = address.split(':').mapNotNull { it.toIntOrNull(16)?.toByte() }.toByteArray()
    return bytes.copyOf(PcKey.LENGTH)
}

/** A paired receiver read over GATT, by address: who it is, and its v3 INFO and `device_id`. */
internal class Known(val pc: Pc, val info: String, val deviceId: String)

/**
 * Paired receivers read lately, by address, kept between share sheets as the iPhone keeps
 * them: a sheet shows one it hears at a known address at once, with no connection, and its
 * send goes straight over a CoC. Only paired ones: their send is authenticated by the pair's
 * PSK, so an address that now belongs to someone else fails there (and is forgotten) rather
 * than reach the wrong device. Entries older than [KEEP_MS] go when another is written.
 */
internal class KnownReceivers(context: Context) {
    private val prefs = context.getSharedPreferences("sidepass_known", Context.MODE_PRIVATE)
    private val cache = java.util.concurrent.ConcurrentHashMap<String, Known>()

    init {
        val now = System.currentTimeMillis()
        for ((address, value) in prefs.all) {
            val o = runCatching { org.json.JSONObject(value as String) }.getOrNull() ?: continue
            if (now - o.optLong("at") > KEEP_MS) continue
            val key = PcKey.parseHex(o.optString("key")) ?: continue
            cache[address] = Known(Pc(o.optString("name"), key), o.optString("info"), o.optString("device_id"))
        }
    }

    operator fun get(address: String): Known? = cache[address]

    operator fun set(address: String, known: Known) {
        cache[address] = known
        val now = System.currentTimeMillis()
        val edit = prefs.edit()
        val ats = prefs.all.mapValues { (_, value) -> runCatching { org.json.JSONObject(value as String).optLong("at") }.getOrDefault(0L) }
        for (other in expired(ats, address, now)) {
            edit.remove(other)
            cache.remove(other)
        }
        val o = org.json.JSONObject()
            .put("name", known.pc.name).put("key", known.pc.key.toHex())
            .put("info", known.info).put("device_id", known.deviceId).put("at", now)
        edit.putString(address, o.toString()).apply()
    }

    /** A send to [address] went through: it is kept another [KEEP_MS] from now. */
    fun touch(address: String) {
        cache[address]?.let { set(address, it) }
    }

    fun remove(address: String) {
        cache.remove(address)
        prefs.edit().remove(address).apply()
    }

    companion object {
        /** A week: a desktop keeps its address; a phone's or a Mac's changes every ~15 min. */
        const val KEEP_MS = 7L * 24 * 3600 * 1000

        /** The addresses to drop when [writing] is written at [now]: any other older than [KEEP_MS]. */
        fun expired(ats: Map<String, Long>, writing: String, now: Long): List<String> =
            ats.filter { (address, at) -> address != writing && now - at > KEEP_MS }.keys.sorted()
    }
}
