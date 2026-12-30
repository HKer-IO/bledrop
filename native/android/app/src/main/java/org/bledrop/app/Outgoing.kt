package org.bledrop.app

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import android.util.Log
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.bledrop.TransferItem
import org.bledrop.TransferLocation
import org.bledrop.V3Bulk
import org.bledrop.V3Sender
import org.bledrop.share.FileOffer
import org.bledrop.share.FileProblem
import org.bledrop.share.FilesException
import org.bledrop.share.SharedFiles

/**
 * Room for the file list in the setup message, whose envelope holds 16384 bytes with the
 * keys and the signature. Counted as each name's UTF-8 bytes plus [ITEM_OVERHEAD].
 */
const val ITEMS_BUDGET = 8000
const val ITEM_OVERHEAD = 64

/**
 * File names a receiver will take: one path component each, nothing that hides or reorders
 * text, and no two alike. Receivers refuse a whole transfer over one bad or repeated name,
 * so the sender repairs names instead of passing on whatever the sharing app called them.
 */
fun sendableNames(names: List<String?>): List<String> {
    val taken = HashSet<String>()
    return names.map { raw ->
        val kept = visible(raw.orEmpty())
            .map { if (it == '/' || it == '\\' || it.code < 0x20 || it.code == 0x7F) '_' else it }
            .joinToString("")
            .replace("..", "_")
            .trim()
            .take(120)
        // "." alone (". " trimmed) names no file: receivers refuse it, and with it the whole offer.
        val name = if (kept.isEmpty() || kept == ".") "file" else kept
        var unique = name
        var n = 2
        while (!taken.add(unique.lowercase())) {
            val dot = name.lastIndexOf('.').takeIf { it > 0 }
            unique = if (dot == null) "$name ($n)" else "${name.substring(0, dot)} ($n)${name.substring(dot)}"
            n++
        }
        unique
    }
}

/** What stops files with these names before any is read. Size never does. */
fun sendProblem(names: List<String>): FileProblem? = when {
    names.isEmpty() -> FileProblem.Empty
    names.sumOf { it.toByteArray(Charsets.UTF_8).size + ITEM_OVERHEAD } > ITEMS_BUDGET -> FileProblem.TooMany
    else -> null
}

/** This phone's address on a local network, or null when it is on none. Mobile data does not count. */
fun lanIpv4(): String? =
    NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
        .filter { it.isUp && !it.isLoopback && (it.name.startsWith("wlan") || it.name.startsWith("eth") || it.name.startsWith("ap")) }
        .flatMap { it.inetAddresses.toList() }
        .firstOrNull { it is Inet4Address && it.isSiteLocalAddress }
        ?.hostAddress

/**
 * A file held open while it is offered. It is read by position, so two fetches of one offer
 * share no cursor and each starts at the beginning.
 */
interface HeldFile : Closeable {
    /** The size it was offered at. */
    val size: Long

    /** Reads up to [length] bytes at [position] into [into]. The count, or -1 at the end of the file. */
    fun read(position: Long, into: ByteArray, length: Int): Int
}

/**
 * Runs [make] to its end on the IO threads, whatever happens to the caller meanwhile. When the
 * caller was cancelled, [close] gets what was made: `withContext` drops a block's result once
 * its caller is cancelled, even under NonCancellable, and a dropped offer is a server and open
 * files that nobody can stop.
 */
internal suspend fun <T : Any> madeOrClosed(close: (T) -> Unit, make: () -> T?): T? {
    var made: T? = null
    try {
        return withContext(Dispatchers.IO + NonCancellable) { make().also { made = it } }
    } catch (e: CancellationException) {
        made?.let(close)
        throw e
    }
}

/**
 * Writes [files] to [out] as one v3 body (SPEC.md §8.3), sealed under [key] on the
 * way. Throws before the last chunk is written when a file is not the size it was offered at:
 * the receiver then keeps nothing.
 */
fun sealV3(files: List<HeldFile>, key: ByteArray, out: OutputStream) {
    val sealer = V3Bulk.Sealer(key, files.sumOf { it.size }) { out.write(it) }
    val chunk = ByteArray(256 * 1024)
    for (file in files) {
        var at = 0L
        while (at < file.size) {
            val n = file.read(at, chunk, minOf(chunk.size.toLong(), file.size - at).toInt())
            if (n <= 0) throw IOException("a file changed size after it was offered")
            sealer.write(chunk, 0, n)
            at += n
        }
        if (file.read(at, chunk, 1) > 0) throw IOException("a file changed size after it was offered")
    }
    sealer.finish()
}

/** Files another app shared, or the user picked, as content URIs this app may read for now. */
class UriFiles(context: Context, private val uris: List<Uri>) : SharedFiles {
    private val context = context.applicationContext
    private val listed = uris.map(::describe)

    override val names: List<String> = sendableNames(listed.map { it.first })
    override val bytes: Long = listed.sumOf { it.second }
    override val problem: FileProblem? = sendProblem(names)

    private fun describe(uri: Uri): Pair<String?, Long> = runCatching {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
            if (!it.moveToFirst()) return@use null
            val name = it.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { i -> i >= 0 }?.let(it::getString)
            val size = it.getColumnIndex(OpenableColumns.SIZE).takeIf { i -> i >= 0 && !it.isNull(i) }?.let(it::getLong)
            name to (size ?: 0L)
        }
    }.getOrNull() ?: ((uri.lastPathSegment?.substringAfterLast('/')) to 0L)

    /** A shared file's open descriptor. The sharing app taking its grant back does not close it. */
    private class Held(descriptor: ParcelFileDescriptor) : HeldFile {
        private val stream = ParcelFileDescriptor.AutoCloseInputStream(descriptor)
        override val size = descriptor.statSize

        override fun read(position: Long, into: ByteArray, length: Int): Int =
            stream.channel.read(ByteBuffer.wrap(into, 0, length), position)

        override fun close() = stream.close()
    }

    override suspend fun offerV3(): FileOffer = checkNotNull(madeOrClosed(FileOffer::close) { serveV3(hold()) })

    /**
     * Serves [held] for a v3 offer: sealed only after the session armed the server with its
     * key, and to one GET. Throws [FilesException] when the files cannot be held open, have
     * nothing in them, or are more than one offer carries (`SPEC.md` §8.1).
     */
    private fun serveV3(held: List<Held>?): FileOffer {
        if (held == null) {
            Log.i("SidepassSend", "v3 files: the files cannot be held open")
            throw FilesException(FileProblem.Unreadable)
        }
        val release = Closeable { held.forEach { runCatching { it.close() } } }
        val items = names.zip(held) { name, file -> TransferItem(name, file.size, null) }
        val plain = held.sumOf { it.size }
        // Without a LAN address the offer names only its CoC (`SPEC.md` §8.6).
        val ip = lanIpv4()
        val problem = when {
            plain == 0L -> FileProblem.Empty
            !V3Sender.canOffer(Build.MODEL, items) -> FileProblem.TooMany
            else -> null
        }
        if (problem != null) {
            Log.i("SidepassSend", "v3 files: $problem")
            release.close()
            throw FilesException(problem)
        }
        val key = AtomicReference<ByteArray?>(null)
        val claimed = AtomicBoolean(false)
        val path = "/v3/" + random(16).joinToString("") { "%02x".format(it) }
        val server =
            BulkHttpServer(V3Bulk.bodyLength(plain), path, claim = { key.get() != null && claimed.compareAndSet(false, true) }) { out ->
                sealV3(held, key.get()!!, out)
            }
        val serving = SendService.begin(context, outbound(names), plain, sealsFirst = false)
        serving.acceptWithinMs = 90_000L
        if (ip != null) {
            try {
                server.start()
            } catch (e: Throwable) {
                release.close()
                SendService.stop(serving)
                throw e
            }
        }
        SendService.ready(serving, server, plain, held = release)
        Log.i("SidepassSend", "v3 files: ${items.size} files, $plain B, served once armed${if (ip == null) ", over the CoC only" else ""}")
        val coc = org.bledrop.V3CocBody(server::serveCoc, server::cocEnded)
        return offered(serving, server, items, ip, arm = { key.set(it) }, coc = coc)
    }

    /**
     * Opens every file, to be sealed as the PC fetches it. Null when that cannot be done for
     * all of them: the offer carries each exact size, and a source that is not a whole plain
     * file only tells its size by being read to the end.
     */
    private fun hold(): List<Held>? {
        val held = ArrayList<Held>()
        val sized = runCatching {
            uris.all { uri ->
                val descriptor = context.contentResolver.openFileDescriptor(uri, "r") ?: return@all false
                held += Held(descriptor)
                held.last().size >= 0
            }
        }.getOrDefault(false)
        if (sized && held.sumOf { it.size } <= V3Bulk.MAX_PLAIN) return held
        held.forEach { runCatching { it.close() } }
        return null
    }

    private fun offered(
        serving: SendService.Serving,
        server: BulkHttpServer,
        items: List<TransferItem>,
        ip: String?,
        arm: ((ByteArray) -> Unit)? = null,
        coc: org.bledrop.V3CocBody? = null,
    ) =
        FileOffer(
            items = items,
            at = listOfNotNull(
                ip?.let { TransferLocation(via = "http", url = "http://$it:${server.port}${server.path}") },
                coc?.let { TransferLocation(via = "l2cap", url = null) },
            ),
            served = { serving.outcome.await() },
            stop = { SendService.stop(serving) },
            told = { pc -> SendService.offeredTo(serving, shownName(AndroidWords(context), pc)) },
            arm = arm,
            coc = coc,
        )

    private fun random(size: Int) = ByteArray(size).also { SecureRandom().nextBytes(it) }
}
