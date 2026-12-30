package org.bledrop

import java.io.InputStream
import java.io.OutputStream
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.bledrop.ProtocolException.Reason

/**
 * The v3 files body (`SPEC.md` §8.3): the plaintext in 64 KiB chunks, each sealed
 * with AES-256-GCM under the session's bulk key, nonce 0^32 ‖ u64 BE index, AD 0x01 on the
 * last chunk and 0x00 on the others. A body cut at a chunk boundary fails on its last chunk.
 */
object V3Bulk {
    const val CHUNK = 65536
    const val TAG = 16

    /** The most a body may hold: 2^40 bytes, as the core's `v3bulk::MAX_PLAIN`. */
    const val MAX_PLAIN: Long = 1L shl 40

    /** Chunks in a body of [plain] bytes: at least one, so an empty body still ends. */
    fun chunks(plain: Long): Long = maxOf(1L, (plain + CHUNK - 1) / CHUNK)

    fun bodyLength(plain: Long): Long = plain + TAG * chunks(plain)

    private fun cipher(mode: Int, key: ByteArray, index: Long, last: Boolean): Cipher {
        val nonce = ByteArray(12)
        for (i in 0 until 8) nonce[4 + i] = (index ushr (56 - 8 * i)).toByte()
        return Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG * 8, nonce))
            updateAAD(byteArrayOf(if (last) 1 else 0))
        }
    }

    fun sealChunk(key: ByteArray, index: Long, last: Boolean, plain: ByteArray, offset: Int = 0, count: Int = plain.size): ByteArray =
        cipher(Cipher.ENCRYPT_MODE, key, index, last).doFinal(plain, offset, count)

    /** Throws [ProtocolException] when the chunk does not open. */
    fun openChunk(key: ByteArray, index: Long, last: Boolean, sealed: ByteArray, offset: Int = 0, count: Int = sealed.size): ByteArray =
        try {
            cipher(Cipher.DECRYPT_MODE, key, index, last).doFinal(sealed, offset, count)
        } catch (e: javax.crypto.AEADBadTagException) {
            fail(Reason.INVALID_ENVELOPE)
        }

    /** Opens a body of [plain] plaintext bytes as it arrives, handing each chunk's plaintext to [out]. */
    class Opener(private val key: ByteArray, private val plain: Long, private val out: (ByteArray, Int, Int) -> Unit) {
        private val n = chunks(plain)
        private var index = 0L
        private val buffer = ByteArray(CHUNK + TAG)
        private var have = 0

        private fun sealedSize(i: Long): Int = (if (i == n - 1) (plain - (n - 1) * CHUNK).toInt() else CHUNK) + TAG

        fun write(bytes: ByteArray, offset: Int, count: Int) {
            var at = offset
            var left = count
            while (left > 0) {
                if (index >= n) fail(Reason.TOO_LARGE)
                val size = sealedSize(index)
                val take = minOf(size - have, left)
                System.arraycopy(bytes, at, buffer, have, take)
                have += take
                at += take
                left -= take
                if (have == size) {
                    val opened = openChunk(key, index, index == n - 1, buffer, 0, size)
                    out(opened, 0, opened.size)
                    index++
                    have = 0
                }
            }
        }

        /** Throws unless every chunk arrived and opened. */
        fun finish() {
            if (index != n || have != 0) fail(Reason.BAD_LENGTH)
        }
    }

    /** Seals exactly [plain] bytes, written in any pieces, handing out each sealed chunk. */
    class Sealer(private val key: ByteArray, private val plain: Long, private val out: (ByteArray) -> Unit) {
        private val n = chunks(plain)
        private var index = 0L
        private val buffer = ByteArray(CHUNK)
        private var have = 0
        private var written = 0L

        private fun plainSize(i: Long): Int = if (i == n - 1) (plain - (n - 1) * CHUNK).toInt() else CHUNK

        fun write(bytes: ByteArray, offset: Int = 0, count: Int = bytes.size) {
            if (written + count > plain) throw IllegalStateException("more than the offer said")
            var at = offset
            var left = count
            while (left > 0) {
                val take = minOf(plainSize(index) - have, left)
                System.arraycopy(bytes, at, buffer, have, take)
                have += take
                at += take
                left -= take
                written += take
                if (have == plainSize(index) && index < n - 1) flush()
            }
        }

        private fun flush() {
            out(sealChunk(key, index, index == n - 1, buffer, 0, have))
            index++
            have = 0
        }

        /** Seals the last chunk. Throws unless exactly [plain] bytes were written. */
        fun finish() {
            if (written != plain) throw IllegalStateException("fewer bytes than the offer said")
            flush()
        }
    }
}

/** The `at` entry for `{via: "l2cap"}`: the body moves on the offer's own CoC (`SPEC.md` §8.6). */
const val V3_AT_L2CAP = "l2cap"

/**
 * A files offer's own CoC, held open while the user decides (`SPEC.md` §8.6). The
 * channel's thread waits in [decision]; the app either fetches over it with [fetch] or lets it
 * go with [close].
 */
class V3CocFetch {
    private val lock = Object()
    private var done = false
    private var asked: Pipe? = null

    /** Set by the channel: stops it, for a fetch the app gave up on. */
    @Volatile var cancel: () -> Unit = {}

    /** The body as the BULK records bring it, once the channel has written FETCH. Only the first call fetches. */
    fun fetch(): InputStream = synchronized(lock) {
        if (done) throw java.io.IOException("the offer's channel is closed")
        done = true
        Pipe { cancel() }.also {
            asked = it
            lock.notifyAll()
        }
    }

    /** No fetch over this channel: Decline, Ignore, or a fetch done over HTTP. */
    fun close() = synchronized(lock) {
        done = true
        lock.notifyAll()
    }

    /** For the channel's thread: where to pass the body, or null when it closes unfetched. */
    fun decision(timeoutMs: Long): Pipe? = synchronized(lock) {
        val until = System.nanoTime() + timeoutMs * 1_000_000
        while (!done) {
            val left = (until - System.nanoTime()) / 1_000_000
            if (left <= 0) {
                done = true
                return null
            }
            lock.wait(left)
        }
        asked
    }

    /** The body from the channel's thread to the fetch: [push] each piece, then [end] or [fail]. */
    class Pipe(private val gaveUp: () -> Unit) : InputStream() {
        private val pieces = java.util.concurrent.LinkedBlockingQueue<Any>(16)
        private var current: ByteArray = ByteArray(0)
        private var at = 0
        private var over = false
        @Volatile private var abandoned = false

        fun push(piece: ByteArray) = put(piece)

        /** Waits for room as [push] does: a dropped end would fail a body that came whole. */
        fun end() = put(END)

        fun fail(e: Exception) {
            try {
                put(e)
            } catch (_: java.io.IOException) {
                // The fetch gave up already: nobody is left to tell.
            }
        }

        private fun put(item: Any) {
            while (!pieces.offer(item, 1, java.util.concurrent.TimeUnit.SECONDS)) {
                if (abandoned) throw java.io.IOException("the fetch gave up")
            }
        }

        override fun read(): Int {
            val one = ByteArray(1)
            return if (read(one, 0, 1) < 0) -1 else one[0].toInt() and 0xff
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            while (at == current.size) {
                if (over) return -1
                when (val next = pieces.poll(60, java.util.concurrent.TimeUnit.SECONDS)) {
                    null -> throw java.io.IOException("the channel stood still")
                    END -> over = true
                    is Exception -> throw java.io.IOException(next.message, next)
                    is ByteArray -> {
                        current = next
                        at = 0
                    }
                }
            }
            val n = minOf(len, current.size - at)
            System.arraycopy(current, at, b, off, n)
            at += n
            return n
        }

        override fun close() {
            if (!over) {
                abandoned = true
                gaveUp()
            }
        }

        private companion object {
            val END = Any()
        }
    }
}

/** A v3 files offer (`SPEC.md` §8.1) and the bulk key its session made. */
class V3FilesOffer(
    /** The pair record's name when it came PAIRED, else what the sender typed. */
    val from: String,
    /** The pair record's `device_id` when it came PAIRED: only then is the sender known. */
    val senderId: ByteArray?,
    val items: List<TransferItem>,
    /** The `http` URLs it may be fetched from, and [V3_AT_L2CAP] for its own CoC (§8.6). */
    val at: List<String>,
    val bulkKey: ByteArray,
    private val arrivedNs: Long = System.nanoTime(),
    /** The offer's CoC, held open for a fetch over it (§8.6); null when the offer named none. */
    val coc: V3CocFetch? = null,
) {
    val plain: Long get() = items.sumOf { it.size }
    val bodyLength: Long get() = V3Bulk.bodyLength(plain)

    /** The sender serves it for 90 s from about its arrival (§8.4), less a margin for the fetch to begin. */
    val expired: Boolean get() = System.nanoTime() - arrivedNs > FETCHABLE_FOR_MS * 1_000_000

    /** The offer as the prompts know a transfer. The sender's key is its pair's device id, or none when it came ANON. */
    fun transferOffer(): TransferOffer {
        val locations = at.map { if (it == V3_AT_L2CAP) TransferLocation(via = "l2cap", url = null) else TransferLocation(via = "http", url = it) }
        return TransferOffer(
            message = Message(from, Payload.Transfer(transferOfferSummary(items, locations, plain))),
            senderId = senderId ?: ByteArray(0),
            at = locations,
            items = items,
            v3 = this,
        )
    }

    companion object {
        const val FETCHABLE_FOR_MS = 85_000L
    }
}

/** How long a v3 fetch may take to reach the sender before the offer's CoC is tried (§8.6). */
const val V3_CONNECT_TIMEOUT_MS = 3_000

/**
 * Fetches a v3 files body after Accept straight into [sink], published only once every chunk
 * opened and every file is whole: from the first URL the address policy passes, then, when
 * none answered, over the offer's own CoC (§8.6). The CoC is let go once a fetch over HTTP
 * began. On any failure [sink] is discarded and the error thrown.
 */
fun acceptV3Files(offer: V3FilesOffer, sink: FileSink, onProgress: (Long, Long) -> Unit = { _, _ -> }) {
    val url = offer.at.firstOrNull { it.startsWith("http://") && BulkUrls.classifyBulkHttpUrl(it) == BulkUrlDecision.LOCAL_CONFIRM }
    var failed: Throwable = ProtocolException(Reason.INVALID_ENVELOPE)
    if (url != null) {
        val began = java.util.concurrent.atomic.AtomicBoolean(false)
        try {
            fetchV3Http(offer, url, sink, onProgress) { began.set(true) }
            return
        } catch (e: Throwable) {
            if (began.get() || offer.coc == null) throw e
            failed = e
        }
    }
    val coc = offer.coc
    if (coc == null) {
        runCatching { sink.discard() }
        throw failed
    }
    val body = try {
        coc.fetch()
    } catch (e: Exception) {
        runCatching { sink.discard() }
        throw e
    }
    body.use { receiveV3Files(offer, it, sink, onProgress) }
}

private fun fetchV3Http(offer: V3FilesOffer, url: String, sink: FileSink, onProgress: (Long, Long) -> Unit, began: () -> Unit) {
    val conn = java.net.URL(url).openConnection() as java.net.HttpURLConnection
    conn.instanceFollowRedirects = false
    conn.connectTimeout = V3_CONNECT_TIMEOUT_MS
    conn.readTimeout = 30_000
    conn.requestMethod = "GET"
    try {
        if (conn.responseCode != 200) {
            runCatching { sink.discard() }
            fail(Reason.INVALID_ENVELOPE)
        }
        val length = conn.contentLengthLong
        if (length >= 0 && length != offer.bodyLength) {
            runCatching { sink.discard() }
            fail(Reason.BAD_LENGTH)
        }
        began()
        offer.coc?.close()
        conn.inputStream.use { receiveV3Files(offer, it, sink, onProgress) }
    } finally {
        conn.disconnect()
    }
}

/** The body of [acceptV3Files] once the bytes are flowing. Reads [body] to its end. */
fun receiveV3Files(offer: V3FilesOffer, body: InputStream, sink: FileSink, onProgress: (Long, Long) -> Unit = { _, _ -> }) {
    try {
        val items = offer.items
        if (items.isEmpty() || items.any { it.size < 0 || it.name.isEmpty() || it.name == "." || it.name.contains("..") || it.name.any { c -> c == '/' || c == '\\' || c == '\u0000' } }) {
            fail(Reason.INVALID_ENVELOPE)
        }
        var index = -1
        var out: OutputStream? = null
        var written = 0L

        // Ends the item in hand if it is complete, and starts the next. An empty file is both at once.
        fun settle() {
            while (true) {
                if (out == null) {
                    if (index + 1 == items.size) return
                    index++
                    out = sink.open(index, items[index])
                    written = 0
                }
                if (written < items[index].size) return
                out!!.close()
                out = null
            }
        }

        try {
            val opener = V3Bulk.Opener(offer.bulkKey, offer.plain) { bytes, offset, count ->
                var at = offset
                var left = count
                while (left > 0) {
                    settle()
                    val to = out ?: fail(Reason.BAD_LENGTH)
                    val take = minOf(left.toLong(), items[index].size - written).toInt()
                    to.write(bytes, at, take)
                    written += take
                    at += take
                    left -= take
                }
            }
            val total = offer.bodyLength
            val chunk = ByteArray(256 * 1024)
            var fetched = 0L
            onProgress(0, total)
            while (true) {
                val n = body.read(chunk)
                if (n < 0) break
                fetched += n
                if (fetched > total) fail(Reason.TOO_LARGE)
                opener.write(chunk, 0, n)
                onProgress(fetched, total)
            }
            opener.finish()
            settle()
            if (out != null || index + 1 != items.size) fail(Reason.BAD_LENGTH)
        } finally {
            runCatching { out?.close() }
        }
        sink.publish()
    } catch (e: Throwable) {
        runCatching { sink.discard() }
        throw e
    }
}
