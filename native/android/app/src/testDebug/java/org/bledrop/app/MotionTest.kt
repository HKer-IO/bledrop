package org.bledrop.app

import kotlin.time.Duration.Companion.seconds
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MotionTest {
    private val pc = Screen.Face("S", 229)
    private val everyLink = listOf(
        Screen.Link.Looking,
        Screen.Link.Countdown(pc, 3.seconds),
        Screen.Link.Sending(pc),
        Screen.Link.Waiting(pc),
        Screen.Link.Sent(pc),
        Screen.Link.Failed("S"),
    )

    @Test fun `a white letter reads on the colour of every hue`() {
        for (hue in 0 until 360) {
            val contrast = contrastWithWhite(pcColor(hue))
            assertTrue("hue $hue: $contrast", contrast >= 4.5)
        }
    }

    @Test fun `a hue that carries white at full lightness keeps it, and yellow and green are darkened`() {
        assertEquals(0xFFBE2D2D.toInt(), pcColor(0))
        assertEquals(0xFF2D47BE.toInt(), pcColor(229))
        assertEquals(0xFFBE2DBE.toInt(), pcColor(300))
        assertEquals(0xFFBE2D2F.toInt(), pcColor(359))
        assertTrue(contrastWithWhite(0xFFBEBE2D.toInt()) < 4.5)
        assertTrue(contrastWithWhite(0xFF2DBE2D.toInt()) < 4.5)
    }

    @Test fun `a PC's colour keeps the hue of its key`() {
        for (hue in 0 until 360) {
            val argb = pcColor(hue)
            val (r, g, b) = Triple(argb shr 16 and 0xFF, argb shr 8 and 0xFF, argb and 0xFF)
            val max = maxOf(r, g, b)
            val span = (max - minOf(r, g, b)).toFloat()
            val back = when (max) {
                r -> ((g - b) / span).mod(6f)
                g -> (b - r) / span + 2
                else -> (r - g) / span + 4
            } * 60
            val off = minOf((back - hue).mod(360f), (hue - back).mod(360f))
            assertTrue("hue $hue came back as $back", off <= 2f)
        }
    }

    @Test fun `with animations off every link rests on a frame that says its state, and asks for no other`() {
        for (link in everyLink) {
            for (elapsed in listOf(0L, 200L, 60_000L)) {
                val frame = linkFrame(link, elapsed, still = true)
                assertFalse("$link", frame.moving)
                assertEquals("$link", emptyList<LinkFrame.Ring>(), frame.rings)
                assertEquals("$link", 1f, frame.pcScale)
                assertEquals("$link", 0f, frame.pcShift)
            }
        }
        assertEquals(1f, linkFrame(Screen.Link.Countdown(pc, 3.seconds), 0, still = true).countdown)
        assertEquals(1f, linkFrame(Screen.Link.Sent(pc), 0, still = true).tick)
        assertEquals(0f, linkFrame(Screen.Link.Sending(pc), 123, still = true).dots)
    }

    @Test fun `looking sends out one ring, and a second half a loop behind it`() {
        val first = linkFrame(Screen.Link.Looking, 0, still = false)
        assertEquals(listOf(LinkFrame.Ring(scale = 1f, alpha = 0.55f)), first.rings)
        assertTrue(first.moving)

        val both = linkFrame(Screen.Link.Looking, 900, still = false).rings
        assertEquals(2, both.size)
        assertEquals(LinkFrame.Ring(scale = 1f, alpha = 0.55f), both[1])
        assertTrue(both[0].scale > 1f && both[0].alpha < 0.55f)

        assertEquals(first.rings.single(), linkFrame(Screen.Link.Looking, 1800, still = false).rings[0])
    }

    @Test fun `the countdown ring closes exactly when the window ends, and stays closed`() {
        val link = Screen.Link.Countdown(pc, 3.seconds)
        assertEquals(0f, linkFrame(link, 0, still = false).countdown)
        assertEquals(0.5f, linkFrame(link, 1500, still = false).countdown)
        assertTrue(linkFrame(link, 2999, still = false).moving)

        val closed = linkFrame(link, 3000, still = false)
        assertEquals(1f, closed.countdown)
        assertFalse(closed.moving)
        assertEquals(1f, linkFrame(link, 9000, still = false).countdown)
    }

    @Test fun `dots travel while sending and waiting, and only waiting pulses the PC`() {
        val sending = linkFrame(Screen.Link.Sending(pc), 250, still = false)
        assertEquals(0.5f, sending.dots)
        assertEquals(1f, sending.pcScale)
        assertTrue(sending.moving)
        assertEquals(0f, linkFrame(Screen.Link.Sending(pc), 500, still = false).dots)

        val waiting = linkFrame(Screen.Link.Waiting(pc), 550, still = false)
        assertEquals(1.08f, waiting.pcScale, 0.001f)
        assertEquals(1f, linkFrame(Screen.Link.Waiting(pc), 1100, still = false).pcScale, 0.001f)
        assertTrue(waiting.moving)

        for (link in everyLink - Screen.Link.Sending(pc) - Screen.Link.Waiting(pc)) {
            assertNull("$link", linkFrame(link, 250, still = false).dots)
        }
    }

    @Test fun `sent pops the PC and then draws the tick, and comes to rest with the tick whole`() {
        val link = Screen.Link.Sent(pc)
        val start = linkFrame(link, 0, still = false)
        assertEquals(0.7f, start.pcScale, 0.001f)
        assertEquals(0f, start.tick)
        assertEquals(0f, linkFrame(link, 150, still = false).tick)

        val midway = linkFrame(link, 325, still = false).tick
        assertTrue(midway > 0f && midway < 1f)

        assertEquals(LinkFrame(tick = 1f), linkFrame(link, 500, still = false))
    }

    @Test fun `a failure shakes the PC once and leaves it where it was`() {
        val link = Screen.Link.Failed("S")
        assertEquals(0f, linkFrame(link, 0, still = false).pcShift)
        assertEquals(-7f, linkFrame(link, 76, still = false).pcShift, 0.001f)
        assertEquals(6f, linkFrame(link, 152, still = false).pcShift, 0.001f)
        assertEquals(LinkFrame(), linkFrame(link, SHAKE_MS, still = false))
    }
}
