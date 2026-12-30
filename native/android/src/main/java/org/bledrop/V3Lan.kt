package org.bledrop

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap

/**
 * The receiver's listener on the local network (`SPEC.md` §4.1), as on Linux, Windows and
 * Apple: one TCP port on each private address, a session per connection through the same
 * records as on a CoC. Who gets in is the Rust core's (`lan_gate`): a token from an INFO
 * read in the last minute lets in everything once; none lets in only paired messages.
 */
class V3LanListener(
    context: Context,
    /** Serves one admitted connection, on a thread of its own: `near` when it showed a good token. */
    private val serve: (ch: V3Channel, near: Boolean, peer: String) -> Unit,
) {
    private val prefs = context.getSharedPreferences("bledrop_v3", Context.MODE_PRIVATE)
    private val sockets = mutableListOf<ServerSocket>()
    private val sessions = ConcurrentHashMap<Long, V3Channel>()

    @Volatile var listening = false
        private set

    /** What [start] listened on, and the check that follows address changes every 30 s. */
    private var bound: List<Pair<InetAddress, Int>> = emptyList()
    private var rescan: java.util.Timer? = null

    /** Listens on this device's private addresses. Calling it again listens afresh. */
    @Synchronized
    fun start() {
        stop()
        val nets = privateNets()
        bound = nets
        rescan = java.util.Timer("bledrop-v3-tcp-rescan", true).apply {
            schedule(object : java.util.TimerTask() {
                override fun run() {
                    if (privateNets() != bound) {
                        Log.i(TAG, "v3 tcp: addresses changed; listening again")
                        start()
                    }
                }
            }, 30_000, 30_000)
        }
        var port = prefs.getInt("lan_port", 0)
        for ((addr, _) in nets) {
            val server = bind(addr, port) ?: (if (sockets.isEmpty() && port != 0) bind(addr, 0) else null)
            if (server == null) {
                Log.i(TAG, "v3 tcp: cannot listen on ${addr.hostAddress}:$port")
                continue
            }
            if (sockets.isEmpty()) port = server.localPort
            sockets += server
            Thread({ accept(server) }, "bledrop-v3-tcp-accept").apply { isDaemon = true }.start()
        }
        if (sockets.isEmpty()) {
            Log.i(TAG, "v3 tcp: no private address to listen on; Bluetooth only")
            return
        }
        prefs.edit().putInt("lan_port", port).apply()
        val list = JSONArray()
        sockets.forEach { s -> nets.firstOrNull { it.first == s.inetAddress }?.let { (a, p) -> list.put(JSONObject().put("addr", text(a)).put("prefix", p)) } }
        Core.ask(JSONObject().put("op", "v3_lan_listening").put("port", port).put("nets", list))
        listening = true
        Log.i(TAG, "v3 tcp listening on port $port at ${sockets.joinToString { text(it.inetAddress) }}")
    }

    /** Stops listening: INFO drops LAN. Sessions under way finish. */
    @Synchronized
    fun stop() {
        rescan?.cancel()
        rescan = null
        if (sockets.isEmpty() && !listening) return
        listening = false
        runCatching { Core.ask(JSONObject().put("op", "v3_lan_stopped")) }
        sockets.forEach { runCatching { it.close() } }
        sockets.clear()
    }

    private fun bind(addr: InetAddress, port: Int): ServerSocket? =
        runCatching {
            ServerSocket().apply {
                reuseAddress = true
                bind(InetSocketAddress(addr, port), 16)
            }
        }.getOrNull()

    private fun accept(server: ServerSocket) {
        while (true) {
            val socket =
                try {
                    server.accept()
                } catch (_: IOException) {
                    return // closed by stop()
                }
            Thread({ handle(socket) }, "bledrop-v3-tcp").apply { isDaemon = true }.start()
        }
    }

    private fun handle(socket: Socket) {
        val source = text(socket.inetAddress)
        val arrived = runCatching { Core.ask(JSONObject().put("op", "v3_lan_arrive").put("source", source)) }.getOrNull()
        if (arrived == null || !arrived.has("ticket")) {
            Log.i(TAG, "v3 tcp: refused $source: not on a local subnet, or too many owe a preamble")
            runCatching { socket.close() }
            return
        }
        val ticket = arrived.getLong("ticket")
        val preamble = readPreamble(socket)
        if (preamble == null) {
            runCatching { Core.ask(JSONObject().put("op", "v3_lan_gone").put("ticket", ticket)) }
            runCatching { socket.close() }
            return
        }
        val admitted = runCatching {
            Core.ask(JSONObject().put("op", "v3_lan_admit").put("ticket", ticket).put("preamble", preamble.joinToString("") { "%02x".format(it) }))
        }.getOrNull()
        if (admitted == null || !admitted.has("slot")) {
            Log.i(TAG, "v3 tcp from $source: no slot, or no preamble")
            runCatching { socket.close() }
            return
        }
        val slot = admitted.getLong("slot")
        val near = admitted.optBoolean("near")
        socket.tcpNoDelay = true
        val ch = V3Channel(socket.getInputStream(), socket.getOutputStream(), { 16_384 }, socket, "lan $source")
        if (!admitted.isNull("evict")) {
            sessions.remove(admitted.getLong("evict"))?.let {
                Log.i(TAG, "v3 tcp: closing a session without a token for a sender with one")
                it.close()
            }
        }
        sessions[slot] = ch
        Log.i(TAG, "v3 tcp from $source (${if (near) "token" else "no token: paired only"})")
        try {
            serve(ch, near, source)
        } catch (e: Exception) {
            Log.i(TAG, "v3 tcp session ended: $e")
        } finally {
            sessions.remove(slot)
            runCatching { ch.close() }
            runCatching { Core.ask(JSONObject().put("op", "v3_lan_free").put("slot", slot)) }
        }
    }

    /** The 12-byte preamble within 2 s (`lan_gate::PREAMBLE_WAIT`), or null. */
    private fun readPreamble(socket: Socket): ByteArray? =
        runCatching {
            socket.soTimeout = 2_000
            val buf = ByteArray(12)
            var got = 0
            val until = System.nanoTime() + 2_000_000_000L
            while (got < buf.size && System.nanoTime() < until) {
                val n = socket.getInputStream().read(buf, got, buf.size - got)
                if (n < 0) return null
                got += n
            }
            socket.soTimeout = 0
            buf.takeIf { got == it.size }
        }.getOrNull()

    companion object {
        private const val TAG = "bledrop-v3"

        private fun text(a: InetAddress): String = a.hostAddress!!.substringBefore('%')

        /**
         * This device's private addresses with their prefix lengths, Wi-Fi and Ethernet first, at
         * most four (INFO holds four). Mobile data, tunnels and loopback are left out, and only
         * private ones are kept, by the core's own rule.
         */
        fun privateNets(): List<Pair<InetAddress, Int>> {
            val found = mutableListOf<Triple<Int, InetAddress, Int>>()
            val names = runCatching { NetworkInterface.getNetworkInterfaces()?.toList() }.getOrNull().orEmpty()
            for (nif in names) {
                if (!runCatching { nif.isUp && !nif.isLoopback }.getOrDefault(false)) continue
                val name = nif.name
                if (listOf("rmnet", "tun", "ppp", "ccmni", "dummy", "p2p", "lo").any { name.startsWith(it) }) continue
                val rank = if (name.startsWith("wlan") || name.startsWith("eth")) 0 else 1
                for (ia in nif.interfaceAddresses) {
                    val a = ia.address ?: continue
                    if (a is Inet6Address && a.isLinkLocalAddress) continue
                    found += Triple(rank, a, ia.networkPrefixLength.toInt())
                }
            }
            if (found.isEmpty()) {
                Log.i(TAG, "v3 tcp: no address on ${names.size} interfaces")
                return emptyList()
            }
            val ask = JSONArray().apply { found.forEach { put(text(it.second)) } }
            val kept = runCatching { Core.ask(JSONObject().put("op", "v3_lan_private").put("addrs", ask)).getJSONArray("addrs") }
                .onFailure { Log.i(TAG, "v3 tcp: cannot sort addresses: $it") }
                .getOrNull() ?: return emptyList()
            val allowed = (0 until kept.length()).map { kept.getString(it) }.toSet()
            return found.filter { text(it.second) in allowed }
                .sortedWith(compareBy({ it.first }, { if (it.second is Inet6Address) 1 else 0 }))
                .distinctBy { text(it.second) }
                .take(4)
                .map { it.second to it.third }
        }
    }
}
