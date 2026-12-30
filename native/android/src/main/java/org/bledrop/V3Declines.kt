package org.bledrop

/**
 * Auto-decline (`SPEC.md` §5.4): a peer whose pairing requests the user declined three
 * times in ten minutes is declined with no code shown, as AirDrop does. A peer is its Bluetooth
 * address and its `from`, since neither is authenticated.
 */
class V3Declines(private val clock: () -> Long = System::currentTimeMillis) {
    private val seen = HashMap<String, MutableList<Long>>()

    private fun key(peer: String, from: String) = "$peer\u0000$from"

    @Synchronized
    fun record(peer: String, from: String) {
        val now = clock()
        // Old entries go, so strangers cannot grow the map without end.
        seen.values.forEach { times -> times.removeAll { now - it >= WINDOW_MS } }
        seen.values.removeAll { it.isEmpty() }
        seen.getOrPut(key(peer, from)) { ArrayList() } += now
    }

    @Synchronized
    fun blocked(peer: String, from: String): Boolean {
        val now = clock()
        return (seen[key(peer, from)] ?: return false).count { now - it < WINDOW_MS } >= LIMIT
    }

    internal val peers: Int @Synchronized get() = seen.size

    companion object {
        const val LIMIT = 3
        const val WINDOW_MS = 10 * 60 * 1000L
    }
}
