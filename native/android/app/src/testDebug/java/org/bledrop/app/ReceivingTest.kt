package org.bledrop.app

import org.bledrop.Message
import org.bledrop.Payload
import org.bledrop.Reach
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ReceivingTest {
    private val words = ResourceWords()
    private val key = "54d0d493"

    @Test fun `nothing runs with the app closed and the switch off`() {
        assertEquals(ReceiveMode.Off, receiveMode(background = false, inFront = false, permitted = true, canNotify = true))
    }

    @Test fun `the app in front is enough, and so is the switch`() {
        assertEquals(ReceiveMode.On, receiveMode(background = false, inFront = true, permitted = true, canNotify = true))
        assertEquals(ReceiveMode.On, receiveMode(background = true, inFront = false, permitted = true, canNotify = true))
    }

    @Test fun `it never receives without a way to ask`() {
        assertEquals(
            ReceiveMode.NeedsNotifications,
            receiveMode(background = true, inFront = true, permitted = true, canNotify = false),
        )
    }

    @Test fun `a missing Bluetooth permission is named before notifications`() {
        assertEquals(
            ReceiveMode.NeedsPermission,
            receiveMode(background = true, inFront = false, permitted = false, canNotify = false),
        )
    }

    @Test fun `receiving says how the PC sees this phone, and spells the key for a screen reader`() {
        assertEquals(
            ReceivePanel.Receiving(
                ReceivePanel.Identity(
                    "Receiving as Pixel 8, key 54d0d493.",
                    "Receiving as Pixel 8, key 5 4 d 0 d 4 9 3.",
                ),
            ),
            presentReceive(words, ReceiveMode.On, "Pixel 8", key),
        )
    }

    @Test fun `receiving before this phone's key is known shows no name`() {
        assertEquals(ReceivePanel.Receiving(identity = null), presentReceive(words, ReceiveMode.On, null, null))
        assertEquals(ReceivePanel.Receiving(identity = null), presentReceive(words, ReceiveMode.On, "Pixel 8", null))
    }

    @Test fun `a missing Nearby devices permission gives the reason and Allow`() {
        assertEquals(
            ReceivePanel.NotReceiving("Allow Nearby devices so other devices can find this phone.", "Allow"),
            presentReceive(words, ReceiveMode.NeedsPermission, "Pixel 8", key),
        )
    }

    @Test fun `blocked notifications give the reason and Allow`() {
        assertEquals(
            ReceivePanel.NotReceiving(
                "Sidepass needs notifications to ask before it keeps anything.",
                "Allow",
            ),
            presentReceive(words, ReceiveMode.NeedsNotifications, "Pixel 8", key),
        )
    }

    @Test fun `receiving that is off has nothing to allow`() {
        assertEquals(ReceivePanel.NotReceiving(reason = null, fix = null), presentReceive(words, ReceiveMode.Off, "Pixel 8", key))
    }

    @Test fun `a link shows its host on a line of its own and can open`() {
        val prompt = presentPrompt(words, Arrival.Link("akyl", "https://example.org/a/b", "example.org"))

        assertEquals("Link from \"akyl\" (not paired)", prompt.title)
        assertEquals(listOf("example.org", "https://example.org/a/b"), prompt.lines)
        assertTrue(prompt.canOpen)
        assertTrue(prompt.canCopy)
    }

    // A paired sender's device_id: shown as its first 8 hex, as its own panel shows it.
    private val pinnedKey = ByteArray(16) { 7 }
    private val pinnedFp = "07070707"
    private fun url(body: String) = Message("akyl", Payload.Url(body))

    @Test fun `a trusted link on the local network says why, gives its key, and opens only from its button`() {
        val arrival = linkOrText(url("http://192.168.1.50:8080/"), pinnedKey)
        assertEquals(
            Arrival.Link("akyl", "http://192.168.1.50:8080/", "192.168.1.50:8080", pinnedFp, Reach(plainHttp = true, local = true)),
            arrival,
        )
        val prompt = presentPrompt(words, arrival)

        assertEquals("Link from \"akyl\" (paired)", prompt.title)
        assertEquals(
            listOf("192.168.1.50:8080", "Not encrypted (http).", "On your local network.", "Sender key $pinnedFp", "http://192.168.1.50:8080/"),
            prompt.lines,
        )
        assertTrue(prompt.canOpen)
        assertTrue(prompt.canCopy)
        assertTrue(prompt.openExplicit)
    }

    @Test fun `each reason shows only when it holds`() {
        assertEquals(
            listOf("example.com", "Not encrypted (http).", "Sender key $pinnedFp", "http://example.com/"),
            presentPrompt(words, linkOrText(url("http://example.com/"), pinnedKey)).lines,
        )
        assertEquals(
            listOf("nas.local", "On your local network.", "Sender key $pinnedFp", "https://nas.local/"),
            presentPrompt(words, linkOrText(url("https://nas.local/"), pinnedKey)).lines,
        )
    }

    @Test fun `a trusted link anyone could open says who sent it and nothing more`() {
        val prompt = presentPrompt(words, linkOrText(url("https://example.org/a"), pinnedKey))

        assertEquals("Link from \"akyl\" (paired)", prompt.title)
        assertEquals(listOf("example.org", "Sender key $pinnedFp", "https://example.org/a"), prompt.lines)
        assertTrue(prompt.canOpen)
        assertFalse(prompt.openExplicit)
    }

    @Test fun `a link the standard allowlist refuses offers no Open`() {
        for (u in listOf("https://127.1/", "https://0x7f.1/", "https://localhost./", "http://example.org/", "https://192.168.1.5/")) {
            val prompt = presentPrompt(words, linkOrText(url(u), null))
            assertFalse(u, prompt.canOpen)
            assertTrue(u, prompt.canCopy)
        }
    }

    @Test fun `a trusted link outside both allowlists offers no Open`() {
        assertFalse(presentPrompt(words, linkOrText(url("https://127.1/"), pinnedKey)).canOpen)
    }

    @Test fun `a link the trusted allowlist refuses gains no reason and no relaxed Open`() {
        val arrival = linkOrText(url("http://127.0.0.1:8080/"), pinnedKey) as Arrival.Link
        assertNull(arrival.reach)
        assertFalse(presentPrompt(words, arrival).openExplicit)
    }

    @Test fun `an unsigned link, or one under a key that is not pinned, looks the same`() {
        for (body in listOf("http://192.168.1.50:8080/", "https://example.org/a", "http://nas/")) {
            val unsigned = linkOrText(url(body), trustedKey = null)
            assertTrue(unsigned is Arrival.Link)
            assertNull((unsigned as Arrival.Link).senderKey)
            val prompt = presentPrompt(words, unsigned)
            assertEquals("Link from \"akyl\" (not paired)", prompt.title)
            assertFalse(prompt.lines.any { "Sender key" in it || "http)." in it || "local network" in it })
            assertFalse(prompt.openExplicit)
        }
        assertEquals(Arrival.Text("akyl", "ftp://a.com/", paired = true), linkOrText(Message("akyl", Payload.Text("ftp://a.com/")), pinnedKey))
    }

    @Test fun `text never opens`() {
        val prompt = presentPrompt(words, Arrival.Text("akyl", "hello"))

        assertEquals("Text from \"akyl\" (not paired)", prompt.title)
        assertEquals("Text from \"akyl\" (paired)", presentPrompt(words, Arrival.Text("akyl", "hello", paired = true)).title)
        assertEquals(Arrival.Text("akyl", "hi", paired = true), linkOrText(Message("akyl", Payload.Text("hi")), pinnedKey))
        assertFalse(prompt.canOpen)
    }

    @Test fun `long text is cut and says how long it really is`() {
        val prompt = presentPrompt(words, Arrival.Text("akyl", "a".repeat(300) + "\nb"))

        assertEquals("a".repeat(PREVIEW_CHARS) + "…", prompt.lines[0])
        assertEquals("Cut short: 302 characters, 2 lines in all", prompt.lines[1])
    }

    @Test fun `a secret from a pair is trusted, is not shown, and never opens`() {
        val prompt = presentPrompt(words, Arrival.Secret("akyl", 14, "e23f7162"))

        assertEquals("Secret from \"akyl\" (paired)", prompt.title)
        assertEquals(listOf("14 characters, hidden here", "Sender key e23f7162"), prompt.lines)
        assertTrue(prompt.canCopy)
        assertFalse(prompt.canOpen)
    }

    @Test fun `an unpaired v3 secret is unverified and shows no key`() {
        val prompt = presentPrompt(words, Arrival.Secret("Alice's MacBook", 14, null))

        assertEquals("Secret from \"Alice's MacBook\" (not paired)", prompt.title)
        assertEquals(listOf("14 characters, hidden here"), prompt.lines)
        assertTrue(prompt.canCopy)
    }

    private fun files(source: Arrival.Transfer.Source) = Arrival.Transfer(
        from = "akyl",
        items = listOf(Arrival.Transfer.Item("a.txt", 12), Arrival.Transfer.Item("b.jpg", 2048)),
        source = source,
        senderKey = "e23f7162",
    )

    @Test fun `files name each file, its size, and where Accept fetches from`() {
        val prompt = presentPrompt(words, files(Arrival.Transfer.Source.LocalNetwork("http://192.168.1.5:8080/x")))

        assertEquals("Files from \"akyl\" (paired)", prompt.title)
        assertEquals("2 files, 2.0 KB", prompt.lines[0])
        assertTrue("a.txt (12 B)" in prompt.lines)
        assertTrue("b.jpg (2.0 KB)" in prompt.lines)
        assertTrue("Accept fetches from the local network." in prompt.lines)
        assertTrue("Sender key e23f7162" in prompt.lines)
        assertTrue(prompt.canAccept)
        assertFalse(prompt.canCopy)
        assertFalse(prompt.canOpen)
    }

    @Test
    fun filesOnlyTheCocCarriesSayAcceptFetchesOverBluetooth() {
        val prompt = presentPrompt(words, files(Arrival.Transfer.Source.Bluetooth))
        assertTrue("Accept fetches over Bluetooth, which is slow for large files." in prompt.lines)
        assertFalse("Accept fetches from the local network." in prompt.lines)
        assertTrue(prompt.canAccept)
    }

    @Test fun `a transfer that cannot be fetched safely offers no Accept`() {
        assertFalse(presentPrompt(words, files(Arrival.Transfer.Source.Unusable)).canAccept)
    }

    @Test fun `a name that would leave the folder or hide its ending is refused`() {
        assertEquals("report.pdf", reducedName("report.pdf"))
        assertNull(reducedName("../report.pdf"))
        assertNull(reducedName("a/b"))
        assertNull(reducedName("a\\b"))
        assertNull(reducedName(".."))
        assertNull(reducedName(""))
        assertNull(reducedName("evil\u202Egpj.exe"))
        assertNull(reducedName("a\nb"))
    }

    @Test fun `characters that reorder or hide text are spelled out`() {
        assertEquals("evil[U+202E]gpj.exe", visible("evil‮gpj.exe"))
        assertEquals("a[U+200B]b", visible("a​b"))
        assertEquals("[U+202E]x", presentPrompt(words, Arrival.Text("‮x", "hi")).title.substringAfter("\"").substringBefore("\""))
    }

    @Test fun `leaving with a prompt up takes the radio off the air, and coming back puts it on`() {
        assertEquals(RadioStep.Leave, radioStep(on = false, busy = false, off = false))
        // A prompt or a fetch keeps the service, but no new message is taken meanwhile.
        assertEquals(RadioStep.Quiet, radioStep(on = false, busy = true, off = false))
        assertEquals(RadioStep.Quiet, radioStep(on = false, busy = true, off = true))
        assertEquals(RadioStep.Again, radioStep(on = true, busy = true, off = true))
        assertEquals(RadioStep.Run, radioStep(on = true, busy = false, off = false))
    }
}
