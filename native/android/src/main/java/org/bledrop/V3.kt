package org.bledrop

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothSocket
import android.os.Build
import android.content.Context
import android.util.Log
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.bledrop.ble.GattConnection
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * The Rust core through JNI: one JSON request, one JSON reply (`native/core/src/ffi.rs`).
 * Only v3 goes through it for now; the library is built by `scripts/android-core.sh`.
 */
object Core {
    init {
        System.loadLibrary("bledrop_core")
    }

    @JvmStatic external fun call(request: ByteArray): ByteArray

    /** The `ok` value of the reply. Throws [V3Exception] with the core's `err`. */
    fun ask(request: JSONObject): JSONObject {
        val reply = JSONObject(String(call(request.toString().toByteArray()), Charsets.UTF_8))
        if (reply.has("err")) throw V3Exception(reply.getString("err"))
        return reply.optJSONObject("ok") ?: JSONObject()
    }
}

open class V3Exception(message: String) : Exception(message)

/** A send that failed before its message went out: the receiver has nothing, and it may be tried again. */
open class V3NotSentException(message: String) : V3Exception(message)

/** A send that failed once its message may have gone out: never to be sent again. */
class V3MaybeSentException(message: String) : V3Exception(message)

/** A direct channel that did not open: nothing was sent. */
class V3ChannelException(message: String) : V3NotSentException(message)

/** Where a v3 receiver was last reached: its address, of [addressType] when known, and INFO. */
data class V3Seen(val address: String, val info: String, val addressType: Int?)

private fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }

private fun String.unhex(): ByteArray = chunked(2).map { it.toInt(16).toByte() }.toByteArray()

/**
 * v3 records (`SPEC.md` §4): `kind (1) | length (3, BE) | body`, on a CoC or on TCP
 * over the local network (§4.1). [carrier] says which, for logs.
 */
class V3Channel(
    private val input: java.io.InputStream,
    private val output: java.io.OutputStream,
    /** How much one write may carry: a CoC's packet size; TCP takes any. */
    private val chunkSize: () -> Int,
    private val closer: Closeable,
    val carrier: String,
) : Closeable {
    constructor(socket: BluetoothSocket) :
        this(socket.inputStream, socket.outputStream, { socket.maxTransmitPacketSize.coerceIn(20, 512) }, socket, "l2cap")

    private val chunks = LinkedBlockingQueue<ByteArray>()
    private val buf = ByteArrayOutputStream()

    /** Once the other side closed, every later [next] says so at once: the close is not used up. */
    @Volatile private var closed = false
    private val reader =
        Thread({
            val tmp = ByteArray(2048)
            try {
                while (true) {
                    val n = input.read(tmp)
                    if (n < 0) break
                    if (n > 0) chunks.put(tmp.copyOf(n))
                }
            } catch (_: Exception) {
            }
            chunks.put(CLOSED)
        }, "bledrop-v3-read").also { it.start() }

    fun write(record: ByteArray) {
        val chunk = chunkSize()
        var offset = 0
        while (offset < record.size) {
            val n = minOf(chunk, record.size - offset)
            output.write(record, offset, n)
            offset += n
        }
        output.flush()
    }

    /** The next record as (kind, body), within [timeoutMs]. */
    fun next(timeoutMs: Long): Pair<Int, ByteArray> {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        while (true) {
            val have = buf.toByteArray()
            if (have.size >= 4) {
                val n = ((have[1].toInt() and 0xff) shl 16) or ((have[2].toInt() and 0xff) shl 8) or (have[3].toInt() and 0xff)
                if (n > MAX_BODY) throw V3Exception("record too large")
                if (have.size >= 4 + n) {
                    buf.reset()
                    buf.write(have, 4 + n, have.size - 4 - n)
                    return (have[0].toInt() and 0xff) to have.copyOfRange(4, 4 + n)
                }
            }
            if (closed) throw V3Exception("the receiver closed the channel")
            val left = deadline - System.nanoTime()
            if (left <= 0) throw V3Exception("timed out waiting for a record")
            val chunk = chunks.poll(left, TimeUnit.NANOSECONDS) ?: throw V3Exception("timed out waiting for a record")
            if (chunk === CLOSED) {
                closed = true
                throw V3Exception("the receiver closed the channel")
            }
            buf.write(chunk)
        }
    }

    /** A record already here or arriving within [timeoutMs], or null when none came: a close still throws. */
    fun pending(timeoutMs: Long): Pair<Int, ByteArray>? =
        try {
            next(timeoutMs)
        } catch (e: V3Exception) {
            if (closed) throw e
            null
        }

    override fun close() {
        runCatching { closer.close() }
        reader.join(500)
    }

    companion object {
        const val MAX_BODY = 16_384

        /** Receiver → sender, empty: send the files body now (`SPEC.md` §8.6). */
        const val FETCH = 0x06

        /** Sender → receiver: a piece of the files body. */
        const val BULK = 0x07

        /** `kind (1) | length (3, big-endian) | body`. */
        fun record(kind: Int, body: ByteArray, off: Int = 0, len: Int = body.size): ByteArray {
            require(len <= MAX_BODY)
            val out = ByteArray(4 + len)
            out[0] = kind.toByte()
            out[1] = (len shr 16).toByte()
            out[2] = (len shr 8).toByte()
            out[3] = len.toByte()
            System.arraycopy(body, off, out, 4, len)
            return out
        }

        private val CLOSED = ByteArray(0)
    }
}

/** Cuts a body into BULK records (`SPEC.md` §8.6) on [ch]. Call [flushRest] at its end. */
private class BulkRecords(private val ch: V3Channel) : java.io.OutputStream() {
    private val buf = ByteArray(V3Channel.MAX_BODY)
    private var n = 0
    var sent = 0L
        private set

    override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

    override fun write(b: ByteArray, off: Int, len: Int) {
        var at = off
        var left = len
        while (left > 0) {
            val take = minOf(left, buf.size - n)
            System.arraycopy(b, at, buf, n, take)
            n += take
            at += take
            left -= take
            if (n == buf.size) send()
        }
    }

    fun flushRest() {
        if (n > 0) send()
    }

    private fun send() {
        ch.write(V3Channel.record(V3Channel.BULK, buf, 0, n))
        sent += n
        n = 0
    }
}

/**
 * A v3 offer's body for a FETCH on its CoC (`SPEC.md` §8.6). [serve] writes the body
 * into the stream it is given and returns true, or returns false when the one serve is taken.
 * [ended] hears how it went: true when all of it went out and the receiver closed.
 */
class V3CocBody(val serve: (java.io.OutputStream) -> Boolean, val ended: (Boolean) -> Unit)

/**
 * One pair record (`SPEC.md` §6). [autoFiles]: files from this peer are fetched with
 * no prompt (§8.5); off until the user turns it on, and a new pairing starts with it off.
 */
data class V3Pair(val deviceId: String, val name: String, val psk: String, val created: Long, val autoFiles: Boolean = false)

/** This install's `device_id` and its pair records, in private preferences. */
class V3Pairs(context: Context) {
    private val prefs = context.getSharedPreferences("bledrop_v3", Context.MODE_PRIVATE)

    val deviceId: String
        get() =
            prefs.getString("device_id", null) ?: ByteArray(16).also { SecureRandom().nextBytes(it) }.hex().also {
                prefs.edit().putString("device_id", it).apply()
            }

    fun get(deviceId: String): V3Pair? {
        val o = JSONObject(prefs.getString("pairs", "{}")!!).optJSONObject(deviceId) ?: return null
        return V3Pair(deviceId, o.getString("name"), o.getString("psk"), o.optLong("created"), o.optBoolean("auto_files"))
    }

    fun put(pair: V3Pair) {
        val all = JSONObject(prefs.getString("pairs", "{}")!!)
        val record = JSONObject().put("name", pair.name).put("psk", pair.psk).put("created", pair.created)
        if (pair.autoFiles) record.put("auto_files", true)
        all.put(pair.deviceId, record)
        prefs.edit().putString("pairs", all.toString()).apply()
    }

    /** Turns auto-accept for files on or off for one pair. False when there is no such pair. */
    fun setAutoFiles(deviceId: String, on: Boolean): Boolean {
        val all = JSONObject(prefs.getString("pairs", "{}")!!)
        val record = all.optJSONObject(deviceId) ?: return false
        if (on) record.put("auto_files", true) else record.remove("auto_files")
        prefs.edit().putString("pairs", all.toString()).apply()
        return true
    }

    /**
     * The pair's name when a files offer from [senderId] is to be fetched with no prompt: only
     * an offer that came over a pair's key carries one, and only a pair the user turned it on for.
     */
    fun autoAccepts(senderId: ByteArray?): String? = senderId?.let { get(it.hex()) }?.takeIf { it.autoFiles }?.name

    /** Where a v3 receiver was last reached, and its INFO then, by `device_id`. */
    fun seen(deviceId: String): V3Seen? {
        val o = JSONObject(prefs.getString("seen", "{}")!!).optJSONObject(deviceId) ?: return null
        return V3Seen(o.getString("address"), o.getString("info"), if (o.has("type")) o.getInt("type") else null)
    }

    fun remember(deviceId: String, address: String, info: String, addressType: Int?) {
        val all = JSONObject(prefs.getString("seen", "{}")!!)
        all.put(deviceId, JSONObject().put("address", address).put("info", info).apply { addressType?.let { put("type", it) } })
        prefs.edit().putString("seen", all.toString()).apply()
    }

    /**
     * Whether a paired receiver kept with [info] (hex) and no local network should be read
     * again over GATT, once a day, to learn whether it listens on one now (§4.1). Asking
     * counts as the check.
     */
    fun lanCheckDue(deviceId: String, info: String): Boolean {
        val hasLan = runCatching { !Core.ask(JSONObject().put("op", "v3_info").put("info", info)).isNull("lan") }.getOrDefault(true)
        if (hasLan) return false
        val now = System.currentTimeMillis()
        if (now - prefs.getLong("lan_checked.$deviceId", 0) < 24 * 3600_000L) return false
        prefs.edit().putLong("lan_checked.$deviceId", now).apply()
        return true
    }

    /** Every pair record, newest first. */
    fun all(): List<V3Pair> {
        val all = JSONObject(prefs.getString("pairs", "{}")!!)
        return all.keys().asSequence().mapNotNull { get(it) }.sortedByDescending { it.created }.toList()
    }

    fun remove(deviceId: String) {
        val all = JSONObject(prefs.getString("pairs", "{}")!!)
        all.remove(deviceId)
        prefs.edit().putString("pairs", all.toString()).apply()
    }
}

/** What a v3 send or pairing came to, and the time each phase took. */
data class V3Result(
    val outcome: String,
    val paired: Boolean,
    val infoMs: Double,
    val channelMs: Double,
    val sessionMs: Double,
    /** "l2cap", or "lan" over the local network. */
    val carrier: String = "l2cap",
) {
    fun line(kind: String, connectMs: Double, totalMs: Double): String =
        "bledrop timing kind=$kind carrier=$carrier kem=none connect_ms=${"%.0f".format(connectMs)} " +
            "info_ms=${"%.0f".format(infoMs)} channel_ms=${"%.0f".format(channelMs)} " +
            "session_ms=${"%.0f".format(sessionMs)} total_ms=${"%.0f".format(totalMs)} outcome=$outcome"
}

/** The v3 sender (`SPEC.md` §5–§6) on a connection [BledropSender.connect] opened. */
/** What one v3 MSG from this phone carries. */
sealed class V3Out {
    class Text(val body: String, val secret: Boolean) : V3Out()

    /**
     * A files offer (`SPEC.md` §8.1). [arm] gets the bulk key the session made, before
     * the MSG goes out, so the body is served by the time the receiver can fetch it.
     */
    class Files(val items: List<TransferItem>, val at: List<String>, val arm: (ByteArray) -> Unit, val coc: V3CocBody? = null) : V3Out()
}

/**
 * v3 over the receiver's local network (`SPEC.md` §4.1): TCP to an address its INFO
 * offers, opened with the preamble. A GATT read's token lets anything through; a cached INFO's
 * paired sender opens with none, which takes only PAIRED messages and RESUME.
 */
object V3Lan {
    private const val TAG = "bledrop-v3"

    /** How long one address may take to answer: a receiver off this network never does. */
    private const val CONNECT_MS = 1_000

    /** INFOs whose addresses did not answer: skipped until INFO is read again (a new INFO). */
    private val failed = java.util.Collections.synchronizedSet(HashSet<String>())

    /** Whether [info]'s local addresses were tried and did not answer: it is out of date. */
    fun stale(info: String): Boolean = info in failed

    /**
     * A channel to the receiver of [info] (hex) over TCP, the preamble written: with this
     * read's token when [token], else with none. Null when INFO offers no local network, or no
     * address answered. Blocks: call it off the main thread.
     */
    fun open(info: String, token: Boolean): V3Channel? {
        if (info in failed) return null
        val parsed = runCatching { Core.ask(JSONObject().put("op", "v3_info").put("info", info)) }.getOrNull() ?: return null
        val lan = parsed.optJSONObject("lan") ?: return null
        val preamble = (if (token) lan.getString("preamble") else parsed.getString("preamble_paired")).unhex()
        val port = lan.getInt("port")
        val addrs = lan.getJSONArray("addrs")
        for (i in 0 until addrs.length()) {
            val socket = java.net.Socket()
            try {
                socket.tcpNoDelay = true
                socket.connect(java.net.InetSocketAddress(java.net.InetAddress.getByName(addrs.getString(i)), port), CONNECT_MS)
                socket.getOutputStream().apply {
                    write(preamble)
                    flush()
                }
                return V3Channel(socket.getInputStream(), socket.getOutputStream(), { 16_384 }, socket, "lan ${addrs.getString(i)}")
            } catch (e: Exception) {
                runCatching { socket.close() }
                Log.i(TAG, "v3 lan: ${addrs.getString(i)}:$port did not answer: ${e.message}")
            }
        }
        failed += info
        return null
    }
}

object V3Sender {
    val INFO: UUID = UUID.fromString("6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001")
    private const val TAG = "bledrop-v3"
    private const val WAIT_MS = 5_000L

    /** How long a direct channel may take to open before the send goes another way. */
    private const val CHANNEL_WAIT_MS = 2_500L

    /** The receiver took nothing over TCP: it wants the message from nearby (§4.1). */
    private const val NOT_NEARBY = "refused:not_nearby"

    /** Debug benches: send as if unpaired, to try ANON with paired devices. */
    @Volatile var benchAnon = false

    /** What the core says of a code that is not 6 digits (`pair::parse_code`). */
    private const val CODE_FORMAT = "the code is 6 digits"

    private fun ms(t0: Long) = (System.nanoTime() - t0) / 1e6

    private suspend fun readInfo(conn: GattConnection): Pair<String, JSONObject> {
        if (!conn.has(INFO)) throw V3Exception("this receiver does not speak v3")
        val info = conn.read(INFO).hex()
        return info to Core.ask(JSONObject().put("op", "v3_info").put("info", info))
    }

    /** Sends [text] (a link or text, or a secret with [secret]). PAIRED when a pair record exists. */
    @SuppressLint("MissingPermission")
    suspend fun send(conn: GattConnection, pairs: V3Pairs, from: String, text: String, secret: Boolean): V3Result =
        sendOn(conn, pairs, from, V3Out.Text(text, secret), onlyPaired = false)!!

    /**
     * As [send], the share sheet's path: PAIRED to a receiver this phone is paired with, else
     * ANON when its INFO takes unpaired messages and [anon] allows (`SPEC.md` §5.4).
     * Null, and nothing sent, when the receiver has no v3, or neither applies, or an ANON send
     * failed before its message: v1/v2 may carry it. A secret never goes ANON: unpaired, v3
     * sends it through pairing.
     */
    suspend fun sendIfPaired(conn: GattConnection, pairs: V3Pairs, from: String, text: String, secret: Boolean, anon: Boolean = true): V3Result? =
        sendIfPaired(conn, pairs, from, V3Out.Text(text, secret), anon)

    /** As [send], for any [out]: a files offer as well as text. PAIRED when a pair record exists, else ANON. */
    suspend fun send(conn: GattConnection, pairs: V3Pairs, from: String, out: V3Out): V3Result =
        sendOn(conn, pairs, from, out, onlyPaired = false)!!

    /** INFO (hex) as the core parses it: `device_id`, `psm`, `unpaired`, `pairing`, `lan`. Throws when it does not parse. */
    fun parseInfo(info: String): JSONObject = Core.ask(JSONObject().put("op", "v3_info").put("info", info))

        /** As [sendIfPaired], for any [out]: a files offer as well as text. */
    suspend fun sendIfPaired(conn: GattConnection, pairs: V3Pairs, from: String, out: V3Out, anon: Boolean = true): V3Result? =
        if (conn.has(INFO)) sendOn(conn, pairs, from, out, onlyPaired = true, anon = anon) else null

    /**
     * Whether v3 can carry [items] from [from] in one MSG: names v2 allows, more than 256
     * items, or an offer too long are not. Such files go over v1/v2 from the start.
     */
    fun canOffer(from: String, items: List<TransferItem>): Boolean = runCatching {
        val list = org.json.JSONArray()
        items.forEach { list.put(JSONObject().put("name", it.name).put("size", it.size)) }
        Core.ask(
            JSONObject().put("op", "v3_check_files").put("t", "files").put("from", from).put("items", list)
                .put("at", org.json.JSONArray().put("http://192.168.0.1:65535/v3/" + "0".repeat(32))),
        )
    }.onFailure { android.util.Log.i("bledrop-v3", "v3 files cannot be offered: ${it.message} items=${items.map { i -> i.name to i.size }}") }.isSuccess

    @SuppressLint("MissingPermission")
    private suspend fun sendOn(conn: GattConnection, pairs: V3Pairs, from: String, out: V3Out, onlyPaired: Boolean, anon: Boolean = true): V3Result? {
        val t0 = System.nanoTime()
        val (info, parsed) =
            try {
                readInfo(conn)
            } catch (e: kotlin.coroutines.cancellation.CancellationException) {
                throw e
            } catch (e: Exception) {
                // An INFO that will not read or parse is no v3: the share goes v1/v2, as before v3.
                Log.i(TAG, "v3 INFO did not read or parse: $e")
                if (onlyPaired) return null
                throw e
            }
        val infoMs = ms(t0)
        val deviceId = parsed.getString("device_id")
        val pair = if (benchAnon) null else pairs.get(deviceId)
        val secret = out is V3Out.Text && out.secret
        if (onlyPaired && pair == null && !(anon && !secret && parsed.optBoolean("unpaired"))) return null
        if (pair != null) conn.address?.let { pairs.remember(deviceId, it, info, conn.addressType) }
        // ANON is a better v1/v2: one that fails before its message leaves v1/v2 to carry it.
        // PAIRED never falls back (§5.4).
        if (onlyPaired && pair == null) {
            return try {
                sendOver(conn, info, parsed, null, from, out, infoMs)
            } catch (e: kotlin.coroutines.cancellation.CancellationException) {
                throw e
            } catch (e: V3MaybeSentException) {
                throw e
            } catch (e: Exception) {
                // Before the message (a channel that would not open, say): nothing went out.
                Log.i(TAG, "v3 anon not sent (${e.message}); v1/v2")
                null
            }
        }
        return sendOver(conn, info, parsed, pair, from, out, infoMs)
    }

    private suspend fun sendOver(conn: GattConnection, info: String, parsed: JSONObject, pair: V3Pair?, from: String, out: V3Out, infoMs: Double): V3Result {
        val t1 = System.nanoTime()
        var channelMs = 0.0
        // On the receiver's network, over TCP with this read's token (§4.1); nothing sent there
        // goes on over the CoC. A token that ran out (a retry, a slow trust question) is refused
        // not_nearby: INFO read again carries a new one, tried once.
        var current = info
        val lanOutcome =
            withContext(Dispatchers.IO) {
                repeat(2) { attempt ->
                    val lan = V3Lan.open(current, token = true) ?: return@withContext null
                    channelMs = ms(t1)
                    try {
                        val outcome = session(lan, current, pair, from, out)
                        Log.i(TAG, "v3 over ${lan.carrier}: ${outcome.status}")
                        if (outcome.status != NOT_NEARBY) return@withContext outcome
                    } catch (e: V3NotSentException) {
                        Log.i(TAG, "v3 over ${lan.carrier} not sent (${e.message}); the CoC")
                        return@withContext null
                    }
                    if (attempt == 0) {
                        current =
                            try {
                                readInfo(conn).first
                            } catch (e: kotlin.coroutines.cancellation.CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                return@withContext null
                            }
                    }
                }
                null
            }
        val outcome =
            // `current`'s psm: the INFO read last is the one the receiver binds now.
            lanOutcome ?: conn.withChannel(Core.ask(JSONObject().put("op", "v3_info").put("info", current)).getInt("psm"), keepOpen = { it.held }) { socket ->
                channelMs = ms(t1)
                session(V3Channel(socket), current, pair, from, out)
            }
        return V3Result(outcome.status, pair != null, infoMs, channelMs, outcome.ms, outcome.carrier)
    }

    /**
     * Sends to a paired receiver at the address and INFO it had last time, with no scan and no
     * GATT: the CoC is the first connection. Throws when it is not there, or its INFO changed
     * (the handshake then fails at the first tag); the caller falls back to [send].
     */
    @SuppressLint("MissingPermission")
    fun sendDirect(adapter: BluetoothAdapter, pairs: V3Pairs, pair: V3Pair, from: String, text: String, secret: Boolean): V3Result {
        val seen = pairs.seen(pair.deviceId) ?: throw V3Exception("never reached ${pair.name}")
        val device =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                // Macs and phones send from random addresses: a public connect to one never lands.
                val type = if (seen.addressType == BluetoothDevice.ADDRESS_TYPE_RANDOM) BluetoothDevice.ADDRESS_TYPE_RANDOM else BluetoothDevice.ADDRESS_TYPE_PUBLIC
                adapter.getRemoteLeDevice(seen.address, type)
            } else {
                adapter.getRemoteDevice(seen.address)
            }
        return sendOnDevice(device, seen.info, pair, from, text, secret)
    }

    /**
     * Sends to [device], a paired receiver whose INFO is [info], over a CoC that is the first
     * connection: no GATT. [V3ChannelException] when the channel does not open within
     * [CHANNEL_WAIT_MS], before anything is sent, so the caller may go another way; any later
     * failure is a [V3Exception] like the rest.
     */
    @SuppressLint("MissingPermission")
    fun sendOnDevice(device: BluetoothDevice, info: String, pair: V3Pair, from: String, text: String, secret: Boolean): V3Result =
        sendOnDevice(device, info, pair, from, V3Out.Text(text, secret))

    /** As [sendOnDevice], for any [out]: a files offer as well as text. */
    @SuppressLint("MissingPermission")
    fun sendOnDevice(device: BluetoothDevice, info: String, pair: V3Pair, from: String, out: V3Out): V3Result {
        val psm = Core.ask(JSONObject().put("op", "v3_info").put("info", info)).getInt("psm")
        val t0 = System.nanoTime()
        // On the receiver's network: straight over TCP, paired, with no token and no Bluetooth
        // (§4.1). Nothing sent there goes on over the CoC.
        V3Lan.open(info, token = false)?.let { lan ->
            val channelMs = ms(t0)
            try {
                val outcome = session(lan, info, pair, from, out)
                Log.i(TAG, "v3 direct over ${lan.carrier}: ${outcome.status}")
                if (outcome.status != NOT_NEARBY) return V3Result(outcome.status, true, 0.0, channelMs, outcome.ms, outcome.carrier)
            } catch (e: V3NotSentException) {
                Log.i(TAG, "v3 direct over ${lan.carrier} not sent (${e.message}); the CoC")
            }
        }
        val t1 = System.nanoTime()
        val socket =
            try {
                device.createInsecureL2capChannel(psm)
            } catch (e: java.io.IOException) {
                throw V3ChannelException("no channel to ${pair.name}: ${e.message}")
            }
        var held = false
        try {
            // A receiver gone from that address leaves connect waiting far longer than a scan.
            // Whichever of connect and the watchdog settles first wins, so it never closes an open channel.
            val settled = java.util.concurrent.atomic.AtomicBoolean(false)
            val watchdog = Thread {
                try {
                    Thread.sleep(CHANNEL_WAIT_MS)
                    if (settled.compareAndSet(false, true)) runCatching { socket.close() }
                } catch (_: InterruptedException) {
                }
            }
            watchdog.start()
            try {
                socket.connect()
            } catch (e: java.io.IOException) {
                throw V3ChannelException("no channel to ${pair.name} after ${"%.0f".format(ms(t1))} ms: ${e.message}")
            } finally {
                watchdog.interrupt()
            }
            if (!settled.compareAndSet(false, true)) throw V3ChannelException("no channel to ${pair.name} in $CHANNEL_WAIT_MS ms")
            val channelMs = ms(t1)
            val outcome = session(V3Channel(socket), info, pair, from, out)
            held = outcome.held
            return V3Result(outcome.status, true, 0.0, channelMs, outcome.ms, outcome.carrier)
        } finally {
            if (!held) runCatching { socket.close() }
        }
    }

    /** The `device_id` in [info] (hex), or null when it is no v3 INFO this core reads. */
    fun deviceIdOf(info: String): String? =
        runCatching { Core.ask(JSONObject().put("op", "v3_info").put("info", info)).getString("device_id") }.getOrNull()

    /** How a session on a channel went. [held]: the channel is a files offer's hold's now, closed by it. */
    private class Session(val status: String, val ms: Double, val held: Boolean, val carrier: String)

    /** HELLO, MSG, ACK on an open channel. The outcome and how long the session took. */
    private fun session(ch: V3Channel, info: String, pair: V3Pair?, from: String, out: V3Out): Session {
        var held = false
        try {
            val t2 = System.nanoTime()
            val sent =
                try {
                    val (kind, hello) = ch.next(WAIT_MS)
                    val req =
                        JSONObject().put("op", "v3_send").put("info", info).put("kind", kind).put("record", hello.hex()).put("from", from)
                    when (out) {
                        is V3Out.Text -> req.put("t", if (out.secret) "secret" else "auto").put("body", out.body)
                        is V3Out.Files -> {
                            val items = org.json.JSONArray()
                            out.items.forEach { items.put(JSONObject().put("name", it.name).put("size", it.size)) }
                            req.put("t", "files").put("items", items).put("at", org.json.JSONArray(out.at))
                        }
                    }
                    if (pair != null) req.put("psk", pair.psk)
                    Core.ask(req).also { sent ->
                        if (out is V3Out.Files) out.arm(sent.getString("bulk_key").unhex())
                    }
                } catch (e: Exception) {
                    // Before MSG: the receiver has nothing.
                    throw V3NotSentException("before the message: ${e.message}")
                }
            val reply =
                try {
                    ch.write(sent.getString("record").unhex())
                    val (k, b) = ch.next(WAIT_MS)
                    Core.ask(JSONObject().put("op", "v3_read_ack").put("session", sent.getLong("session")).put("kind", k).put("record", b.hex()))
                } catch (e: Exception) {
                    // MSG may be out: the receiver may have it.
                    throw V3MaybeSentException("after the message: ${e.message}")
                }
            val outcome = if (reply.has("ack")) reply.getString("status") else "refused:${reply.getString("status")}"
            Log.i(TAG, "send ${if (pair != null) "paired" else "anon"} → $outcome in ${"%.0f".format(ms(t2))} ms")
            val coc = (out as? V3Out.Files)?.takeIf { outcome == "queued" && V3_AT_L2CAP in it.at }?.coc
            if (coc != null) {
                // After queued the CoC stays open for a fetch over it (§8.6), on its own thread.
                held = true
                Thread({
                    try {
                        Log.i(TAG, "v3 files CoC: ${holdFiles(ch, HOLD_MS, coc)}")
                    } finally {
                        ch.close()
                    }
                }, "bledrop-v3-hold").start()
            }
            return Session(outcome, ms(t2), held, ch.carrier.substringBefore(' '))
        } finally {
            if (!held) ch.close()
        }
    }

    /** How long a queued offer's CoC waits for FETCH: the sender's hold (§8.4). */
    private const val HOLD_MS = 90_000L

    /**
     * Holds a queued files offer's CoC (`SPEC.md` §8.6), blocking: until the receiver
     * writes FETCH or closes (Decline, Ignore, a fetch over HTTP), or [holdMs] passes. On FETCH
     * the body goes out as BULK records; then the receiver's close is waited for, as closing
     * first could drop the end of the body.
     */
    fun holdFiles(ch: V3Channel, holdMs: Long, coc: V3CocBody): String {
        val kind = try {
            ch.next(holdMs).first
        } catch (e: Exception) {
            return "no FETCH (${e.message})"
        }
        if (kind != V3Channel.FETCH) return "record $kind in place of FETCH"
        val t0 = System.nanoTime()
        val records = BulkRecords(ch)
        val served = try {
            coc.serve(records).also { if (it) records.flushRest() }
        } catch (e: Exception) {
            coc.ended(false)
            return "body cut after ${records.sent} bytes: ${e.message}"
        }
        if (!served) return "FETCH after the body was taken"
        runCatching { while (true) ch.next(10_000) }
        coc.ended(true)
        val took = ms(t0).coerceAtLeast(1.0)
        return "sent ${records.sent} bytes on the CoC in ${"%.0f".format(took)} ms (${"%.0f".format(records.sent / took)} KB/s)"
    }

    /**
     * Pairs with the receiver. [askCode] is called with the receiver's name once it shows a code,
     * and returns what the user typed, or null to give up. [first], when given, rides along.
     */
    @SuppressLint("MissingPermission")
    suspend fun pair(
        conn: GattConnection,
        pairs: V3Pairs,
        from: String,
        first: String?,
        askCode: suspend (String) -> String?,
    ): V3Result {
        val t0 = System.nanoTime()
        val (info, parsed) = readInfo(conn)
        conn.address?.let { pairs.remember(parsed.getString("device_id"), it, info, conn.addressType) }
        val name = String(conn.read(Gatt.NAME), Charsets.UTF_8)
        val infoMs = ms(t0)
        val t1 = System.nanoTime()
        var channelMs = 0.0
        val psm = parsed.getInt("psm")
        // Set once the receiver shows its code: a failure after that is the pairing's own.
        var codeShown = false
        var carrier = "l2cap"
        val pairOn: (V3Channel) -> Pair<String, Double> = { ch ->
            carrier = ch.carrier.substringBefore(' ')
            ch.use { ch ->
                    channelMs = ms(t1)
                    val t2 = System.nanoTime()
                    val (kind, hello) = ch.next(WAIT_MS)
                    val asked =
                        Core.ask(
                            JSONObject().put("op", "v3_pair").put("info", info).put("kind", kind).put("record", hello.hex())
                                .put("from", from).put("device_id", pairs.deviceId),
                        )
                    ch.write(asked.getString("record").unhex())
                    val (k, b) = ch.next(30_000)
                    val step =
                        Core.ask(JSONObject().put("op", "v3_pair_challenge").put("session", asked.getLong("session")).put("kind", k).put("record", b.hex()))
                    // Over TCP whose token ran out: the receiver took nothing, the CoC may (§4.1).
                    if (step.optString("status") == "not_nearby") throw V3NotSentException("not nearby: the token ran out")
                    if (step.getString("step") != "challenge") return@use "${step.getString("step")}" to ms(t2)
                    codeShown = true
                    val waited = System.nanoTime()
                    // A mistyped code is asked for again: the core keeps the session until it parses.
                    var fin: JSONObject? = null
                    while (fin == null) {
                        val code = runBlocking { askCode(name) }
                        if (code == null) {
                            Core.ask(JSONObject().put("op", "v3_drop").put("session", step.getLong("session")))
                            return@use "cancelled" to ms(t2) - ms(waited)
                        }
                        val answer = JSONObject().put("op", "v3_pair_answer").put("session", step.getLong("session")).put("code", code)
                        if (first != null) answer.put("first", JSONObject().put("t", "secret").put("from", from).put("body", first))
                        fin = try {
                            Core.ask(answer)
                        } catch (e: V3Exception) {
                            if (e.message != CODE_FORMAT) throw e
                            null
                        }
                    }
                    val typing = ms(waited)
                    // A receiver whose user cancelled while this one typed has already said "declined".
                    val record = fin.getString("record").unhex()
                    val (k2, b2) =
                        try {
                            ch.pending(50) ?: run {
                                ch.write(record)
                                ch.next(WAIT_MS)
                            }
                        } catch (e: Exception) {
                            // The channel dropped while the user typed: the run goes on over a new
                            // one, RESUME then the same PAIR_FIN (`SPEC.md` §6.1). Its
                            // HELLO goes unused; the run keeps the session it began in.
                            val resume = fin.optString("resume").takeIf { it.isNotEmpty() }?.unhex() ?: throw e
                            Log.i(TAG, "v3 pair: the channel dropped while the code was typed ($e); resuming")
                            // Over TCP first, where RESUME needs no token; else a new CoC.
                            (V3Lan.open(info, token = false) ?: V3Channel(conn.openChannelNow(psm))).use { again ->
                                again.next(WAIT_MS)
                                again.write(resume + record)
                                again.next(WAIT_MS)
                            }
                        }
                    val end =
                        Core.ask(JSONObject().put("op", "v3_pair_end").put("session", fin.getLong("session")).put("kind", k2).put("record", b2.hex()))
                    when (end.getString("end")) {
                        "paired" -> {
                            pairs.put(V3Pair(parsed.getString("device_id"), name, end.getString("psk"), System.currentTimeMillis() / 1000))
                            "paired"
                        }
                        else -> end.getString("end") + (end.optString("status").takeIf { it.isNotEmpty() }?.let { ":$it" } ?: "")
                    } to ms(t2) - typing
            }
        }
        // On the receiver's network, over TCP with this read's token (§4.1): no link to drop
        // while the code is typed. One that fails before the code is shown gives way to the CoC.
        val lanOutcome =
            withContext(Dispatchers.IO) {
                val lan = V3Lan.open(info, token = true) ?: return@withContext null
                Log.i(TAG, "v3 pair over ${lan.carrier}")
                try {
                    pairOn(lan)
                } catch (e: Exception) {
                    if (codeShown) throw e
                    Log.i(TAG, "v3 pair over ${lan.carrier} failed before the code ($e); the CoC")
                    null
                }
            }
        val outcome = lanOutcome ?: conn.withChannel(psm) { socket -> pairOn(V3Channel(socket)) }
        return V3Result(outcome.first, outcome.first == "paired", infoMs, channelMs, outcome.second, carrier)
    }
}

/** What a v3 receiver tells the app besides messages (`SPEC.md` §6). */
sealed class V3Event {
    /** Show [code] until [PairEnded] for the same [link]. [decline] ends the pairing. */
    data class PairCode(val link: Long, val from: String, val code: String, val decline: () -> Unit) : V3Event()

    data class PairEnded(val link: Long, val from: String, val paired: Boolean) : V3Event()
}

/**
 * The v3 receiver on one CoC (`SPEC.md` §4–§6): HELLO, MSG, then an ACK, or a
 * pairing. A message goes to [queue] as the [Incoming] the prompts already know: PAIRED ones
 * named by the pair record, a paired link as a trusted one.
 */
class V3Receiver(
    private val pairs: V3Pairs,
    private val queue: (Incoming) -> Boolean,
    private val events: (V3Event) -> Unit,
    /**
     * A files offer (`SPEC.md` §8), and the ACK status to answer it: 0 queued, 2 too
     * large, 3 busy. Null answers files `unsupported`, and the sender may offer them over v1/v2.
     */
    private val files: ((V3FilesOffer) -> Int)? = null,
) {
    private val links = java.util.concurrent.atomic.AtomicLong()

    /** Peers whose pairing requests the user declined lately (`SPEC.md` §5.4). */
    val declines = V3Declines()

    /** Files offers holding their CoCs open (`SPEC.md` §8.6), at most [MAX_OPEN_OFFERS]. */
    private val openOffers = java.util.concurrent.atomic.AtomicInteger()

    /** INFO for a channel on [psm]: unpaired messages and pairing taken while receiving. */
    fun info(psm: Int): ByteArray =
        byteArrayOf(0x03, 0x03, (psm and 0xff).toByte(), ((psm shr 8) and 0xff).toByte()) + pairs.deviceId.unhex()

    /** The listener on the local network (`SPEC.md` §4.1), once [startLan] made it. */
    @Volatile private var lan: V3LanListener? = null

    /** INFO for one GATT read by [peer]: with LAN and a token while listening (`lan_gate`). */
    fun read(base: ByteArray, peer: String): ByteArray {
        if (lan?.listening != true) return base
        return runCatching {
            Core.ask(JSONObject().put("op", "v3_lan_info").put("info", base.hex()).put("peer", peer)).getString("info").unhex()
        }.getOrDefault(base)
    }

    /**
     * Listens on the local network too: INFO then carries LAN and a fresh token per read, and a
     * paired sender can come straight over TCP with no Bluetooth at all. [info] is the INFO
     * the CoC's sessions are served with.
     */
    fun startLan(context: android.content.Context, info: ByteArray) {
        val listener = lan ?: V3LanListener(context) { ch, near, peer -> serve(ch, peer, info, near) }
        lan = listener
        listener.start()
    }

    fun stopLan() {
        lan?.stop()
    }

    /** Runs one channel to its end. Blocking. */
    fun serve(socket: BluetoothSocket, info: ByteArray) {
        val peer = runCatching { socket.remoteDevice.address }.getOrDefault("?")
        V3Channel(socket).use { ch -> serve(ch, peer, info, near = true) }
    }

    /** One session on [ch], a CoC or TCP. Without [near] (TCP with no good token) only a paired message is taken (§4.1). */
    private fun serve(ch: V3Channel, peer: String, info: ByteArray, near: Boolean) {
        val link = links.incrementAndGet()
        val t0 = System.nanoTime()
        fun at() = (System.nanoTime() - t0) / 1_000_000
        run {
            val hello = Core.ask(JSONObject().put("op", "v3_recv_hello").put("info", info.hex()).put("l2cap", true).put("near", near))
            ch.write(hello.getString("record").unhex())
            val helloMs = at()
            val (kind, body) = ch.next(10_000)
            Log.i(TAG, "v3 $link hello written at $helloMs ms, msg read at ${at()} ms")
            val held = pairs.all()
            val keys = org.json.JSONArray()
            held.forEach { keys.put(JSONObject().put("device_id", it.deviceId).put("psk", it.psk)) }
            val got =
                Core.ask(
                    JSONObject().put("op", "v3_recv_msg").put("session", hello.getLong("session")).put("kind", kind)
                        .put("record", body.hex()).put("pairs", keys),
                )
            when (got.getString("incoming")) {
                "refused" -> {
                    got.getString("record").takeIf { it.isNotEmpty() }?.let { ch.write(it.unhex()) }
                    Log.i(TAG, "v3 $link refused ${got.getString("status")} (${got.optString("why")})")
                }
                "message" -> {
                    val pair = got.optString("paired").takeIf { it.isNotEmpty() && it != "null" }?.let { pairs.get(it) }
                    var held: Pair<V3CocFetch, Long>? = null
                    val status =
                        if (got.getString("t") == "files") {
                            // The offer's CoC stays open for a fetch over it, at most MAX_OPEN_OFFERS at once.
                            val at = got.getJSONArray("at")
                            val overCoc = (0 until at.length()).any { at.getString(it) == V3_AT_L2CAP }
                            val coc = if (overCoc && openOffers.incrementAndGet() <= MAX_OPEN_OFFERS) V3CocFetch() else null
                            if (overCoc && coc == null) openOffers.decrementAndGet()
                            val status = when {
                                overCoc && coc == null -> 3
                                else -> filesOffer(got, pair, coc)?.let { offer ->
                                    files?.invoke(offer)?.also { if (it == 0 && coc != null) held = coc to offer.bodyLength }
                                } ?: 1
                            }
                            if (coc != null && held == null) openOffers.decrementAndGet()
                            status
                        } else if (queue(incoming(got, pair))) 0 else 3
                    try {
                        val ack =
                            Core.ask(JSONObject().put("op", "v3_recv_ack").put("session", got.getLong("session")).put("status", status))
                        ch.write(ack.getString("record").unhex())
                    } catch (e: Exception) {
                        // The app has the offer already: a fetch over this channel fails now, not after a wait.
                        held?.let { (coc, _) ->
                            coc.decision(0)?.fail(e)
                            openOffers.decrementAndGet()
                        }
                        throw e
                    }
                    val said = when (status) { 0 -> "queued"; 1 -> "unsupported"; 2 -> "too large"; else -> "busy" }
                    Log.i(TAG, "v3 $link ${got.getString("t")} $said (${pair?.let { "paired ${it.name}" } ?: "anon"}), ack at ${at()} ms")
                    held?.let { (coc, total) ->
                        try {
                            Log.i(TAG, "v3 $link ${serveFetch(ch, coc, total)}")
                        } finally {
                            openOffers.decrementAndGet()
                        }
                    }
                }
                "pair" -> pair(ch, link, peer, got)
            }
            Thread.sleep(300)
        }
    }

    /**
     * Keeps a queued offer's CoC open until the app decides (`SPEC.md` §8.6). A fetch
     * writes FETCH and passes the BULK records on until all [total] bytes came; then, as for
     * anything else, the channel closes.
     */
    private fun serveFetch(ch: V3Channel, coc: V3CocFetch, total: Long): String {
        coc.cancel = { ch.close() }
        val body = coc.decision(OFFER_HOLD_MS) ?: return "closed with no fetch"
        var got = 0L
        val t0 = System.nanoTime()
        return try {
            ch.write(V3Channel.record(V3Channel.FETCH, ByteArray(0)))
            while (got < total) {
                val (kind, piece) = ch.next(30_000)
                if (kind != V3Channel.BULK) throw V3Exception("record $kind in the body")
                got += piece.size
                if (got > total) throw V3Exception("more than the body's $total bytes")
                body.push(piece)
            }
            body.end()
            val took = ((System.nanoTime() - t0) / 1_000_000).coerceAtLeast(1)
            "fetched $got bytes over the CoC in $took ms (${got / took} KB/s)"
        } catch (e: Exception) {
            body.fail(e)
            "fetch cut after $got of $total bytes: ${e.message}"
        }
    }

    private fun pair(ch: V3Channel, link: Long, peer: String, got: JSONObject) {
        val from = got.getString("from")
        if (declines.blocked(peer, from)) {
            val record = Core.ask(JSONObject().put("op", "v3_recv_decline").put("session", got.getLong("session"))).getString("record")
            ch.write(record.unhex())
            Log.i(TAG, "v3 $link pairing from $from declined with no code: declined three times lately")
            return
        }
        val code = Core.ask(JSONObject().put("op", "v3_new_code")).getString("code")
        val chal = Core.ask(JSONObject().put("op", "v3_recv_challenge").put("session", got.getLong("session")).put("code", code))
        ch.write(chal.getString("record").unhex())
        events(
            V3Event.PairCode(link, from, "${code.take(3)} ${code.drop(3)}") {
                declines.record(peer, from)
                // The sender hears "declined", not a dropped channel. Off the caller's thread (a
                // service's main thread), and a moment before the close so the ACK leaves first.
                Thread({
                    runCatching {
                        val record = Core.ask(JSONObject().put("op", "v3_recv_decline").put("session", chal.getLong("session"))).getString("record")
                        ch.write(record.unhex())
                        Thread.sleep(DECLINE_LINGER_MS)
                    }
                    ch.close()
                }, "bledrop-v3-decline").start()
            },
        )
        var paired = false
        try {
            val (k, b) = ch.next(120_000)
            val end = Core.ask(JSONObject().put("op", "v3_recv_finish").put("session", chal.getLong("session")).put("kind", k).put("record", b.hex()))
            if (end.getString("end") == "paired") {
                pairs.put(V3Pair(end.getString("device_id"), end.getString("name"), end.getString("psk"), System.currentTimeMillis() / 1000))
                ch.write(end.getString("ack").unhex())
                paired = true
                Log.i(TAG, "v3 $link paired with $from")
                end.optJSONObject("first")?.let { queue(incoming(it, pairs.get(end.getString("device_id")))) }
            } else {
                end.getString("record").takeIf { it.isNotEmpty() }?.let { ch.write(it.unhex()) }
                Log.i(TAG, "v3 $link pairing with $from failed: ${end.optString("why")}")
            }
        } catch (e: Exception) {
            Log.i(TAG, "v3 $link pairing with $from ended: ${e.message}")
        } finally {
            events(V3Event.PairEnded(link, from, paired))
        }
    }

    /** A files payload as the core gave it, with its bulk key. */
    private fun filesOffer(p: JSONObject, pair: V3Pair?, coc: V3CocFetch? = null): V3FilesOffer? = runCatching {
        val list = p.getJSONArray("items")
        val items = (0 until list.length()).map { list.getJSONObject(it).let { o -> TransferItem(o.getString("name"), o.getLong("size"), null) } }
        val at = p.getJSONArray("at").let { a -> (0 until a.length()).map { a.getString(it) } }
        V3FilesOffer(pair?.name ?: p.getString("from"), pair?.deviceId?.unhex(), items, at, p.getString("bulk_key").unhex(), coc = coc)
    }.getOrNull()

    /** A v3 payload as the prompts know it. */
    private fun incoming(p: JSONObject, pair: V3Pair?): Incoming {
        val from = pair?.name ?: p.getString("from")
        val body = p.getString("body")
        val id = pair?.deviceId?.unhex()
        return when (p.getString("t")) {
            "url" -> if (id != null) Incoming.Link(PairedLink(Message(from, Payload.Url(body)), id)) else Incoming.Classical(Message(from, Payload.Url(body)))
            // No key for ANON: the prompt shows it unverified, since no pair vouches for it.
            "secret" -> Incoming.Secret(SecretDecrypt(Message(from, Payload.Secret(body)), id ?: ByteArray(0)))
            // Text from a pair is delivered as a paired message, so the prompt can say so.
            else -> if (id != null) Incoming.Link(PairedLink(Message(from, Payload.Text(body)), id)) else Incoming.Classical(Message(from, Payload.Text(body)))
        }
    }

    private companion object {
        const val TAG = "bledrop-v3"

        /** How long a DECLINED ACK has to leave before its channel closes. */
        const val DECLINE_LINGER_MS = 300L

        /** At most this many offers hold their CoCs at once; the next is answered busy. */
        const val MAX_OPEN_OFFERS = 4

        /** How long an offer's CoC waits for the user: the sender's hold. */
        const val OFFER_HOLD_MS = 90_000L
    }
}
