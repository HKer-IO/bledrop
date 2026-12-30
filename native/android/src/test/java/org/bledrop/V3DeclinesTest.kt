package org.bledrop

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class V3DeclinesTest {
    private var now = 1_000_000L
    private val declines = V3Declines { now }

    @Test fun `three declines in ten minutes decline that peer only`() {
        repeat(2) {
            declines.record("AA", "Pixel")
            assertFalse(declines.blocked("AA", "Pixel"))
            now += 1000
        }
        declines.record("AA", "Pixel")
        assertTrue(declines.blocked("AA", "Pixel"))
        // Another name from that device, or that name from another, is another peer.
        assertFalse(declines.blocked("AA", "Laptop"))
        assertFalse(declines.blocked("BB", "Pixel"))
    }

    @Test fun `declines older than ten minutes do not count`() {
        val t0 = now
        repeat(3) {
            declines.record("AA", "Pixel")
            now += 60_000
        }
        now = t0 + V3Declines.WINDOW_MS - 1
        assertTrue(declines.blocked("AA", "Pixel"))
        now = t0 + V3Declines.WINDOW_MS + 120_001
        assertFalse(declines.blocked("AA", "Pixel"))
    }

    @Test fun `old peers are forgotten`() {
        declines.record("AA", "Pixel")
        now += V3Declines.WINDOW_MS
        declines.record("BB", "Other")
        assertEquals(1, declines.peers)
    }
}
