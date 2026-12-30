package org.bledrop.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HomeTest {
    @Test fun `with nothing copied or typed, or only white space, there is nothing to send`() {
        for (copied in listOf(null, "", " \n")) {
            assertEquals(Paste.Empty, paste(copied, sensitive = false))
            assertEquals(Paste.Empty, paste(copied, sensitive = true))
        }
    }

    @Test fun `a copied book is cut to what can be handed to the sheet`() {
        assertEquals(PASTE_MOST, (paste("a".repeat(500_000), sensitive = false) as Paste.Copied).text.length)
    }

    @Test fun `what was copied is passed on as it was, with its flag, and it does not print`() {
        val paste = paste(" hunter2\n", sensitive = true) as Paste.Copied

        assertEquals(" hunter2\n", paste.text)
        assertTrue(paste.sensitive)
        assertFalse((paste("see you at 8", sensitive = false) as Paste.Copied).sensitive)
        assertFalse(paste.toString().contains("hunter2"))
    }
}
