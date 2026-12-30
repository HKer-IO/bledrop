package org.bledrop.share

import org.junit.Assert.assertEquals
import org.junit.Test

class KnownReceiversTest {
    private val week = KnownReceivers.KEEP_MS

    @Test
    fun onlyOthersOlderThanAWeekGo() {
        val now = 10 * week
        val ats = mapOf("old" to now - week - 1, "edge" to now - week, "fresh" to now - 1000, "writing" to 0L)
        assertEquals(listOf("old"), KnownReceivers.expired(ats, "writing", now))
    }

    @Test
    fun anEntryWithNoTimeGoes() {
        assertEquals(listOf("broken"), KnownReceivers.expired(mapOf("broken" to 0L), "new", week + 1))
    }
}
