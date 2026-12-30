package org.bledrop

import org.junit.Assert.assertEquals
import org.junit.Test

class SendTimingTest {
    // docs/platform-support.md compares this line across platforms, key for key.
    @Test
    fun theLineHasEveryKeyInOrderAndMinusOneForAPhaseThatDidNotHappen() {
        val timing = SendTiming()
        assertEquals(
            "bledrop timing kind=text carrier=gatt kem=none connect_ms=-1 discover_ms=-1 kem_ms=-1 " +
                "seal_ms=-1 write_ms=-1 ack_ms=-1 total_ms=0",
            timing.line(0),
        )
    }

    @Test
    fun phasesSumAcrossConnections() {
        val timing = SendTiming().apply {
            kind = "secret"
            carrier = "l2cap"
            kem = "pin"
            connected(1200)
            connected(800)
            discovered(300)
            sealed(40)
            written(90)
            acked(12)
        }
        assertEquals(
            "bledrop timing kind=secret carrier=l2cap kem=pin connect_ms=2000 discover_ms=300 kem_ms=-1 " +
                "seal_ms=40 write_ms=90 ack_ms=12 total_ms=2500",
            timing.line(2500),
        )
    }

}
