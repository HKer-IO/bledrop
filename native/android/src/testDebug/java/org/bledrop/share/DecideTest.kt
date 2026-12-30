package org.bledrop.share

import org.bledrop.share.FakePcs.MACBOOK
import org.bledrop.share.FakePcs.STUDIO
import org.bledrop.share.FakePcs.STUDIO_2
import org.bledrop.share.PcRow.Mark.DifferentKey
import org.bledrop.share.PcRow.Mark.LastUsed
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DecideTest {
    private val studio = Pc("Studio-PC", STUDIO)
    private val studio2 = Pc("Studio-PC-2", STUDIO_2)
    private val macbook = Pc("Mika's MacBook Air", MACBOOK)
    private val lastStudio = LastTarget(STUDIO, "Studio-PC")

    private class Heard(override val rssi: Int) : Sighting {
        override val id = "heard-$rssi"
        override suspend fun open(): PcLink = error("the rule never opens a link")
    }

    private fun nearby(vararg seen: Pair<Pc, Int>, unread: Int = 0) =
        Nearby(unread, seen.associate { (pc, rssi) -> pc.key to Seen(pc, Heard(rssi)) })

    @Test fun `nothing identified waits`() {
        assertEquals(Decision.Wait, decide(nearby(), last = lastStudio))
        assertEquals(Decision.Wait, decide(nearby(unread = 2), last = null))
    }

    @Test fun `the lone PC that was used last is sent to without asking`() {
        assertEquals(Decision.AutoSend(studio), decide(nearby(studio to -50), last = lastStudio))
    }

    @Test fun `the last target waits while another sighting is unread`() {
        assertEquals(Decision.Wait, decide(nearby(studio to -50, unread = 1), last = lastStudio))
    }

    @Test fun `a first PC is asked about and suggested`() {
        val rows = listOf(PcRow(studio, mark = null, bars = 3))
        assertEquals(Decision.Ask(rows, STUDIO), decide(nearby(studio to -50), last = null))
    }

    @Test fun `a lone PC with another key is asked about and not suggested`() {
        val rows = listOf(PcRow(studio2, mark = null, bars = 3))
        assertEquals(Decision.Ask(rows, null), decide(nearby(studio2 to -50), last = lastStudio))
    }

    @Test fun `a lone unknown PC is asked about even while another sighting is unread`() {
        val asked = decide(nearby(studio2 to -50, unread = 1), last = lastStudio)
        assertEquals(Decision.Ask(listOf(PcRow(studio2, mark = null, bars = 3)), null), asked)
    }

    @Test fun `a PC with the last name and another key is marked and never suggested`() {
        val poser = Pc("Studio-PC", STUDIO_2)
        assertEquals(
            Decision.Ask(listOf(PcRow(poser, mark = DifferentKey, bars = 3)), null),
            decide(nearby(poser to -50), last = lastStudio),
        )
        val both = decide(nearby(poser to -40, studio to -80), last = lastStudio)
        assertEquals(
            Decision.Ask(listOf(PcRow(studio, mark = LastUsed, bars = 1), PcRow(poser, mark = DifferentKey, bars = 3)), STUDIO),
            both,
        )
    }

    @Test fun `a last target stored without a name marks no row as a different key`() {
        val poser = Pc("Studio-PC", STUDIO_2)
        val asked = decide(nearby(poser to -50), last = LastTarget(STUDIO, name = null))
        assertEquals(Decision.Ask(listOf(PcRow(poser, mark = null, bars = 3)), null), asked)
    }

    @Test fun `several PCs list the last target first then strongest first`() {
        val asked = decide(nearby(macbook to -58, studio2 to -52, studio to -80), last = lastStudio)
        val rows = listOf(
            PcRow(studio, mark = LastUsed, bars = 1),
            PcRow(studio2, mark = null, bars = 3),
            PcRow(macbook, mark = null, bars = 3),
        )
        assertEquals(Decision.Ask(rows, STUDIO), asked)
    }

    @Test fun `several PCs without the last target suggest none`() {
        val asked = decide(nearby(macbook to -70, studio2 to -52), last = lastStudio) as Decision.Ask
        assertEquals(listOf(studio2, macbook), asked.rows.map { it.pc })
        assertNull(asked.suggested)
    }

    @Test fun `signal bars follow strength`() {
        assertEquals(listOf(3, 3, 2, 2, 1), listOf(-40, -60, -61, -75, -76).map(::signalBars))
    }
}
