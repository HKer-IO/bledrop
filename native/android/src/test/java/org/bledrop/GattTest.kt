package org.bledrop

import org.junit.Assert.assertEquals
import org.junit.Test

class GattTest {
    @Test
    fun uuidsMatchTheSpec() {
        assertEquals("b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01", Gatt.SERVICE.toString())
        assertEquals("b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01", Gatt.NAME.toString())
        assertEquals("6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001", V3Sender.INFO.toString())
    }
}
