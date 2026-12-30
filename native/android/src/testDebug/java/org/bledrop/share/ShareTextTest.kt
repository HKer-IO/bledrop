package org.bledrop.share

import org.bledrop.share.ShareText.Parsed
import org.bledrop.share.ShareText.Problem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ShareTextTest {
    private fun problem(shared: CharSequence?) = (ShareText.parse(shared, "Pixel 9") as? Parsed.Bad)?.problem

    private fun parsed(shared: CharSequence?, from: String = "Pixel 9") =
        (ShareText.parse(shared, from) as Parsed.Ok).text

    @Test fun `nothing shared is empty`() {
        assertEquals(Problem.Empty, problem(null))
        assertEquals(Problem.Empty, problem(" \n "))
    }

    @Test fun `text is trimmed`() {
        assertEquals("https://transit.example.org/x", parsed("  https://transit.example.org/x\n").body)
    }

    @Test fun `text past the code point limit is too long`() {
        assertEquals("a".repeat(2000), parsed("a".repeat(2000)).body)
        assertEquals(Problem.TooLong, problem("a".repeat(2001)))
    }

    @Test fun `text within the code point limit that overflows the envelope is too long`() {
        assertEquals(Problem.TooLong, problem("漢".repeat(2000)))
    }

    @Test fun `control characters are refused`() {
        assertEquals(Problem.ForbiddenCharacter, problem("bell\u0007"))
    }

    @Test fun `the sender name loses what the wire forbids`() {
        assertEquals("Pixel 9", parsed("hi", from = "Pixel\u202e 9\n").from)
        assertEquals("Phone", parsed("hi", from = "\u0000").from)
    }

    private fun secret(shared: CharSequence?, from: String = "Pixel 9") =
        (ShareSecret.parse(shared, from) as ShareSecret.Parsed.Ok).secret

    private fun secretProblem(shared: CharSequence?) = (ShareSecret.parse(shared, "Pixel 9") as? ShareSecret.Parsed.Bad)?.problem

    @Test fun `a secret is kept as it was copied, spaces and line ends included`() {
        assertEquals(" hunter2\n", secret(" hunter2\n").body)
        assertEquals(" ", secret(" ").body)
    }

    @Test fun `a secret is measured in characters, and one past the limit is too long`() {
        assertEquals(2000, secret("\uD83D\uDD11".repeat(2000)).body.codePoints().count())
        assertEquals(Problem.TooLong, secretProblem("a".repeat(2001)))
    }

    @Test fun `no secret, and a secret with control characters, are refused`() {
        assertEquals(Problem.Empty, secretProblem(null))
        assertEquals(Problem.Empty, secretProblem(""))
        assertEquals(Problem.ForbiddenCharacter, secretProblem("bell\u0007"))
    }

    @Test fun `a secret carries the sender name without what the wire forbids`() {
        assertEquals("Pixel 9", secret("hunter2", from = "Pixel\u202e 9\n").from)
    }

    @Test fun `a device_id survives being stored as hex and anything else stored is none`() {
        val hex = FakePcs.STUDIO.toHex()
        assertEquals(32, hex.length)
        assertEquals("68f53e51", FakePcs.STUDIO.fingerprint)
        assertEquals(FakePcs.STUDIO, PcKey.parseHex(hex))
        assertNull(PcKey.parseHex(hex.dropLast(1)))
        assertNull(PcKey.parseHex(hex.dropLast(2) + "zz"))
        assertNull(PcKey.parseHex(hex + "00"))
        assertNull(PcKey.parseHex(""))
        // A P-256 key the last target kept before v3 names no PC now.
        assertNull(PcKey.parseHex("04" + "ab".repeat(64)))
    }

    @Test fun `the preview names the host of a link and quotes other text`() {
        assertEquals(
            SharePreview.Link("transit.example.org", "https://transit.example.org/planner"),
            SharePreview.of(" https://transit.example.org/planner "),
        )
        assertEquals(SharePreview.Text("see you at 8"), SharePreview.of("see you at 8"))
        assertEquals(SharePreview.Text(""), SharePreview.of(null))
    }
}
