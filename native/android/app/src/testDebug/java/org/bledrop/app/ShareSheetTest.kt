package org.bledrop.app

import org.bledrop.share.Shared
import org.junit.Assert.assertTrue
import org.junit.Test

class ShareSheetTest {
    private val password = "Tr0ub4dor&3"

    @Test fun `with no choice, text opens as guessed`() {
        assertTrue(textShared("hello", chosen = null, flagged = true) is Shared.Secret)
        assertTrue(textShared(password, chosen = null, flagged = false) is Shared.Secret)
        assertTrue(textShared("hello there", chosen = null, flagged = false) is Shared.Text)
    }

    @Test fun `text unlocked before an edit stays text, flagged or looking like a password`() {
        assertTrue(textShared(password, chosen = false, flagged = true) is Shared.Text)
        assertTrue(textShared(password, chosen = false, flagged = false) is Shared.Text)
    }

    @Test fun `a secret kept locked stays a secret`() {
        assertTrue(textShared("hello there", chosen = true, flagged = false) is Shared.Secret)
    }
}
