package org.bledrop.ble

import org.bledrop.Gatt
import org.bledrop.V3Sender
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiscoveryTest {
    @Test fun `a v3 receiver serves only NAME and INFO, and that is enough`() {
        assertTrue(hasWhatIsNeeded(setOf(Gatt.NAME, V3Sender.INFO)))
    }

    @Test fun `NAME is needed`() {
        assertFalse(hasWhatIsNeeded(setOf(V3Sender.INFO)))
    }
}
