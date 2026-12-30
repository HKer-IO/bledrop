package org.bledrop.share

import org.bledrop.share.TextKind.Link
import org.bledrop.share.TextKind.Secret
import org.bledrop.share.TextKind.Text
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class GuessTest {
    private fun guesses(expected: TextKind, vararg texts: String?) {
        for (text in texts) assertEquals("<$text>", expected, guessKind(text, flaggedSensitive = false))
    }

    @Test fun `text an app flagged sensitive is a secret whatever it looks like`() {
        for (text in listOf("see you at 8", "https://example.org/", "ok", "a".repeat(2001), "", null)) {
            assertEquals("<$text>", Secret, guessKind(text, flaggedSensitive = true))
        }
    }

    @Test fun `a URL is a link, even one that would pass for a password`() {
        guesses(Link, "https://transit.example.org/planner", " http://example.org/?token=Ab12cd34 \n")
    }

    @Test fun `a short run of digits is a secret`() {
        guesses(Secret, "4821", "482913", "0123456789", " 482913\n")
        guesses(Text, "482", "01234567890", "4829 13", "482-913")
    }

    @Test fun `one token of eight or more that mixes kinds of character is a secret`() {
        guesses(Secret, "Tr0ub4dor&3", "hunter22", "correct-horse", "hunter22\n", "p\u00E4ssw\u00F6rd1")
    }

    @Test fun `a token of letters is a secret only with a capital after its first letter`() {
        guesses(Secret, "aBcDeFgH", "pASSWORD", "WEDNESDAy", "McDonalds")
        guesses(Text, "Wednesday", "Greetings", "wednesday", "WEDNESDAY", "\u00C9l\u00E9phants")
    }

    @Test fun `an email address is text, and what only resembles one is a secret`() {
        guesses(Text, "user@example.com", "First.Last+tag@mail.example.org", "a_b-c@x1.io")
        guesses(Secret, "user@example", "user@@example.com", "us!er@example.com", "user@example..com", "@example.com", "user@.example")
        assertEquals(Secret, guessKind("user@example.com", flaggedSensitive = true))
    }

    @Test fun `words, short tokens and tokens of one kind are text`() {
        guesses(Text, "see you at 8", "hunter2", "password", "PASSWORD", "--------", "Tr0ub4dor &3", "Tr0ub4dor\n&3", "", "   ", null)
        guesses(Text, "\u4F60\u597D\u4E16\u754C\u4F60\u597D\u4E16\u754C", "\uD83D\uDD11\uD83D\uDD11\uD83D\uDD11\uD83D\uDD11a")
    }

    @Test fun `text that looks like a secret and cannot be sent as one is text`() {
        guesses(Text, "Tr0ub4dor&3" + "a".repeat(1990), "Tr0ub\u00074dor&3")
    }

    @Test fun `shared text opens as a secret exactly when it is guessed to be one`() {
        assertTrue(Shared.text("Tr0ub4dor&3", flaggedSensitive = false) is Shared.Secret)
        assertTrue(Shared.text("see you at 8", flaggedSensitive = true) is Shared.Secret)
        assertTrue(Shared.text("see you at 8", flaggedSensitive = false) is Shared.Text)
        assertTrue(Shared.text("https://example.org/", flaggedSensitive = false) is Shared.Text)
    }
}
