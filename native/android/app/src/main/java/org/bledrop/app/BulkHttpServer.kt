package org.bledrop.app

import java.io.BufferedInputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlinx.coroutines.CompletableDeferred

/**
 * Ephemeral HTTP/1.1 server that answers GET [path] with a body of [length] bytes. [body]
 * writes it a piece at a time, once for each request, so it can be of any size. When [body]
 * throws, the response ends where it stood and the request does not count as fetched.
 */
class BulkHttpServer(
    val length: Long,
    val path: String,
    /**
     * Asked once a GET names [path]: false answers it 404. A v3 body (`SPEC.md` §8.4)
     * is served to one GET only, and only once the session armed it.
     */
    private val claim: () -> Boolean = { true },
    private val body: (OutputStream) -> Unit,
) {
    constructor(body: ByteArray, path: String = "/b/transfer") : this(body.size.toLong(), path, body = { it.write(body) })

    /** Completes once a client has taken the whole body. */
    val fetched = CompletableDeferred<Unit>()

    /** A client has asked for the body. */
    @Volatile var requested = false
        private set

    /** Body bytes written to the client that asked last. */
    @Volatile var sent = 0L
        private set

    @Volatile var port: Int = 0
        private set
    private var server: ServerSocket? = null
    private val running = AtomicBoolean(false)
    private val clients = Collections.synchronizedSet(HashSet<Socket>())

    fun start() {
        val sock = ServerSocket(0)
        server = sock
        port = sock.localPort
        running.set(true)
        thread(name = "bledrop-bulk-http", isDaemon = true) {
            while (running.get()) {
                val client =
                    try {
                        sock.accept()
                    } catch (_: Exception) {
                        break
                    }
                thread(name = "bledrop-bulk-http-client", isDaemon = true) { handle(client) }
            }
        }
    }

    /** Stops listening and drops every client, including one in the middle of the body. */
    fun stop() {
        running.set(false)
        runCatching { server?.close() }
        server = null
        synchronized(clients) { clients.toList() }.forEach { runCatching { it.close() } }
    }

    /**
     * Serves the body on the offer's CoC (`SPEC.md` §8.6) into [out], as one GET would
     * be: false, with nothing written, when the one serve is taken. Throws as [body] does.
     */
    fun serveCoc(out: OutputStream): Boolean {
        if (!claim()) return false
        requested = true
        sent = 0
        body(
            object : OutputStream() {
                override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

                override fun write(b: ByteArray, off: Int, len: Int) {
                    out.write(b, off, len)
                    sent += len
                }
            },
        )
        return true
    }

    /** The body on the CoC ended; [whole] when all of it went out and the receiver closed. */
    fun cocEnded(whole: Boolean) {
        if (whole && sent == length) fetched.complete(Unit)
    }

    private fun handle(client: Socket) {
        clients += client
        try {
            client.soTimeout = 10_000
            val input = BufferedInputStream(client.getInputStream())
            val req = ByteArray(8192)
            val n = input.read(req)
            if (n <= 0) return
            val head = String(req, 0, n, Charsets.ISO_8859_1)
            val first = head.substringBefore("\r\n")
            val ok = (first.startsWith("GET $path ") || first.startsWith("GET $path?")) && claim()
            val status = if (ok) "200 OK" else "404 Not Found"
            val out = client.getOutputStream()
            out.write(
                "HTTP/1.1 $status\r\nContent-Length: ${if (ok) length else 0}\r\nConnection: close\r\n\r\n"
                    .toByteArray(Charsets.US_ASCII),
            )
            if (!ok) return
            requested = true
            sent = 0
            body(
                object : OutputStream() {
                    override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

                    override fun write(b: ByteArray, off: Int, len: Int) {
                        out.write(b, off, len)
                        sent += len
                    }
                },
            )
            out.flush()
            // Flushed is not received. The client closing its side after the body is.
            client.shutdownOutput()
            client.soTimeout = 30_000
            if (sent == length && input.read() < 0) fetched.complete(Unit)
        } catch (_: Exception) {
        } finally {
            clients -= client
            runCatching { client.close() }
        }
    }

    companion object {
        /** Prefer wlan0/ap0 IPv4; else any non-loopback IPv4. */
        fun wifiIpv4(): String? {
            val ifaces = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
            fun pick(pred: (NetworkInterface) -> Boolean): String? {
                for (iface in ifaces) {
                    if (!iface.isUp || iface.isLoopback || !pred(iface)) continue
                    for (addr in iface.inetAddresses) {
                        if (addr is Inet4Address && !addr.isLoopbackAddress) {
                            return addr.hostAddress
                        }
                    }
                }
                return null
            }
            return pick { it.name.startsWith("wlan") || it.name.startsWith("ap") }
                ?: pick { true }
        }
    }
}
