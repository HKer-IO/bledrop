package org.bledrop

/**
 * Where one send spent its time, for the `bledrop timing` line, compared across platforms in docs/platform-support.md across
 * platforms. A phase that never happened stays -1. One send may open several connections
 * (KEM resume, GATT frame resume): each phase sums over all of them.
 */
class SendTiming {
    /** What was sent. */
    var kind: String = "text"

    /** What carried the message. */
    var carrier: String = "gatt"

    /** Always `none` since v3, which reads no receiver key; kept so the timing line keeps its fields. */
    var kem: String = "none"

    var connectMs: Long = -1
        private set
    var discoverMs: Long = -1
        private set
    var kemMs: Long = -1
        private set
    var sealMs: Long = -1
        private set
    var writeMs: Long = -1
        private set
    var ackMs: Long = -1
        private set

    private val started = System.nanoTime()

    fun connected(ms: Long) { connectMs = sum(connectMs, ms) }

    fun discovered(ms: Long) { discoverMs = sum(discoverMs, ms) }

    fun kemFetched(ms: Long) { kemMs = sum(kemMs, ms) }

    fun sealed(ms: Long) { sealMs = sum(sealMs, ms) }

    fun written(ms: Long) { writeMs = sum(writeMs, ms) }

    fun acked(ms: Long) { ackMs = sum(ackMs, ms) }

    /** Milliseconds since this send began. */
    fun elapsedMs(): Long = msSince(started)

    /** The line, with [totalMs] defaulting to the time since this send began. */
    fun line(totalMs: Long = elapsedMs()): String =
        "bledrop timing kind=$kind carrier=$carrier kem=$kem connect_ms=$connectMs discover_ms=$discoverMs " +
            "kem_ms=$kemMs seal_ms=$sealMs write_ms=$writeMs ack_ms=$ackMs total_ms=$totalMs"

    private fun sum(was: Long, ms: Long): Long = if (was < 0) ms else was + ms

    companion object {
        fun msSince(nanos: Long): Long = (System.nanoTime() - nanos) / 1_000_000
    }
}
