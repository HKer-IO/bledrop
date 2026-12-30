package org.bledrop.app

import kotlin.time.Duration.Companion.seconds
import org.bledrop.share.FakePcs.DEN
import org.bledrop.share.FakePcs.MACBOOK
import org.bledrop.share.FakePcs.STUDIO
import org.bledrop.share.FakePcs.STUDIO_2
import org.bledrop.share.FakePcs.STUDIO_REINSTALLED
import org.bledrop.share.FileProblem
import org.bledrop.share.Pc
import org.bledrop.share.PcRow
import org.bledrop.share.RadioProblem
import org.bledrop.share.ShareCard
import org.bledrop.share.SharePreview
import org.bledrop.share.ShareText
import org.bledrop.share.ShareUiState
import org.bledrop.share.ShareUiState.Failed
import org.bledrop.share.ShareUiState.Failed.Why
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PresentTest {
    private val studio = Pc("Studio-PC", STUDIO)
    private val studio2 = Pc("Studio-PC-2", STUDIO_2)
    private val macbook = Pc("Mika's MacBook Air", MACBOOK)
    private val link = SharePreview.Link("transit.example.org", "https://transit.example.org/planner")

    private val words = ResourceWords()

    private fun present(state: ShareUiState, preview: SharePreview, reader: Boolean = false) =
        present(words, state, ShareCard(preview), reader)

    private val picker = ShareUiState.Pick(
        rows = listOf(PcRow(studio, PcRow.Mark.LastUsed, 3), PcRow(studio2, null, 3), PcRow(macbook, null, 1)),
        chosen = STUDIO_2,
        stillLooking = false,
    )

    private val differentKey = ShareUiState.Pick(
        rows = listOf(PcRow(Pc("Studio-PC", STUDIO_REINSTALLED), PcRow.Mark.DifferentKey, 3)),
        chosen = null,
        stillLooking = false,
    )

    private val everyState: List<ShareUiState> =
        listOf(
            ShareUiState.Looking,
            ShareUiState.Countdown(studio, 1.seconds),
            picker,
            differentKey,
            picker.copy(chosen = null, stillLooking = true),
            ShareUiState.Sending(studio),
            ShareUiState.Sent(studio),
            ShareUiState.NoPcNearby,
            Failed(Why.CouldNotSend(studio)),
            Failed(Why.CouldNotSend(null)),
            Failed(Why.KeyChanged(studio, STUDIO_REINSTALLED)),
            Failed(Why.NeedsUpdate(studio)),
            Failed(Why.PairFirst(studio)),
            Failed(Why.PairingOff(studio)),
        ) + RadioProblem.entries.map { ShareUiState.Blocked(it) } +
            ShareText.Problem.entries.map { Failed(Why.Unsendable(it)) }

    private val everyFileState: List<ShareUiState> =
        listOf(ShareUiState.Offered(studio), Failed(Why.NotFetched(studio))) +
            FileProblem.entries.map { Failed(Why.CannotOffer(it)) }

    private fun shown(state: ShareUiState) = present(state, link)

    private fun Screen.words(): String =
        (
            listOfNotNull(header?.title, header?.detail, title, spoken, keyLine?.shown, keyLine?.spoken, body, moreComing, rowsNote, footnote) +
                listOfNotNull(primary?.label, secondary?.label) +
                facts.flatMap { listOf(it.label, it.value) } +
                rows.flatMap { listOfNotNull(it.name, it.keyLine, it.warning, it.spoken) }
            ).joinToString("\n")

    private fun Screen.taps() = listOfNotNull(secondary, primary).map { it.tap }

    @Test fun `every picker row shows its 8-hex key, and the last PC says so beside it`() {
        assertEquals(
            listOf("${STUDIO.fingerprint} · last used", STUDIO_2.fingerprint, MACBOOK.fingerprint),
            shown(picker).rows.map { it.keyLine },
        )
    }

    @Test fun `the picker has no title, marks the chosen row and names the chosen PC on its button`() {
        val screen = shown(picker)
        assertNull(screen.title)
        assertEquals(listOf(false, true, false), screen.rows.map { it.chosen })
        assertEquals(listOf(null, null, null), screen.rows.map { it.warning })
        assertEquals(Screen.Button("Send to Studio-PC-2", Screen.Tap.Send), screen.primary)
    }

    @Test fun `a row with the last PC's name and another key warns that the key is different`() {
        val screen = shown(differentKey)
        assertEquals("Different key than last time", screen.rows.single().warning)
        assertEquals(STUDIO_REINSTALLED.fingerprint, screen.rows.single().keyLine)
        assertEquals(Screen.Button("Choose a device", Screen.Tap.Send, enabled = false), screen.primary)
    }

    @Test fun `the note about checking keys shows only when a key is what tells the rows apart`() {
        val note = "Two names alike? Check the key each device shows."
        val twin = PcRow(Pc("Studio-PC", DEN), null, 3)

        assertNull(shown(picker).rowsNote)
        assertNull(shown(picker.copy(rows = picker.rows.take(1))).rowsNote)
        assertEquals(note, shown(picker.copy(rows = picker.rows + twin)).rowsNote)
        assertEquals(note, shown(differentKey).rowsNote)
    }

    @Test fun `a screen reader hears each row as name, key letter by letter, signal and badge`() {
        val spelled = STUDIO.fingerprint.toList().joinToString(" ")
        assertEquals(
            listOf(
                "Studio-PC, Key $spelled, strong signal, last used",
                "Studio-PC-2, Key ${STUDIO_2.fingerprint.toList().joinToString(" ")}, strong signal",
                "Mika's MacBook Air, Key ${MACBOOK.fingerprint.toList().joinToString(" ")}, weak signal",
            ),
            shown(picker).rows.map { it.spoken },
        )
        assertEquals(
            "Studio-PC, Key ${STUDIO_REINSTALLED.fingerprint.toList().joinToString(" ")}, fair signal, Different key than last time",
            shown(differentKey.copy(rows = differentKey.rows.map { it.copy(bars = 2) })).rows.single().spoken,
        )
        assertEquals("Key $spelled", shown(ShareUiState.Sent(studio)).keyLine?.spoken)
    }

    @Test fun `the picker cannot send while no row is chosen`() {
        assertFalse(shown(picker.copy(chosen = null)).primary!!.enabled)
    }

    @Test fun `the picker says when more PCs may still appear`() {
        assertNull(shown(picker).moreComing)
        assertEquals("Looking for more devices…", shown(picker.copy(stillLooking = true)).moreComing)
    }

    @Test fun `the countdown names the PC and its key and offers Change PC and Send now`() {
        val screen = shown(ShareUiState.Countdown(studio, 1.seconds))
        assertEquals("Sending to Studio-PC", screen.title)
        assertEquals("Key ${STUDIO.fingerprint}", screen.keyLine?.shown)
        assertEquals(listOf(Screen.Tap.ChangePc, Screen.Tap.Send), screen.taps())
    }

    @Test fun `the countdown is a ring that closes over the window, and its seconds are spoken and not written`() {
        val one = shown(ShareUiState.Countdown(studio, 1.seconds))
        assertEquals(Screen.Link.Countdown(Screen.Face("S", hue(STUDIO.fingerprint)), 1.seconds), one.link)
        assertNull(one.body)
        assertEquals("Sending to Studio-PC. Sends in 1 second", one.spoken)
        assertEquals("Sending to Studio-PC. Sends in 5 seconds", shown(ShareUiState.Countdown(studio, 5.seconds)).spoken)
    }

    @Test fun `every state draws the link that fits it, and none where no PC is named`() {
        val face = Screen.Face("S", hue(STUDIO.fingerprint))
        assertEquals(Screen.Link.Looking, shown(ShareUiState.Looking).link)
        assertEquals(Screen.Link.Sending(face), shown(ShareUiState.Sending(studio)).link)
        assertEquals(Screen.Link.Waiting(face), shown(ShareUiState.Offered(studio)).link)
        assertEquals(Screen.Link.Sent(face), shown(ShareUiState.Sent(studio)).link)
        val named = listOf(
            Why.NotFetched(studio),
            Why.CouldNotSend(studio),
            Why.KeyChanged(studio, STUDIO_REINSTALLED),
            Why.NeedsUpdate(studio),
            Why.PairFirst(studio),
            Why.PairingOff(studio),
        )
        for (why in named) assertEquals("$why", Screen.Link.Failed("S"), shown(Failed(why)).link)

        val unnamed = listOf(picker, differentKey, ShareUiState.NoPcNearby, Failed(Why.CouldNotSend(null))) +
            RadioProblem.entries.map { ShareUiState.Blocked(it) } +
            ShareText.Problem.entries.map { Failed(Why.Unsendable(it)) } +
            FileProblem.entries.map { Failed(Why.CannotOffer(it)) }
        for (state in unnamed) assertNull("$state", shown(state).link)
    }

    @Test fun `a PC's colour comes from its key, so the same key is the same colour in a row and in the link`() {
        assertEquals(229, hue("68f53e51"))
        assertEquals(16, hue("23385f21"))
        assertEquals(0, hue("00000000"))
        assertEquals(15, hue("ffff0000"))

        val row = shown(picker).rows.first()
        assertEquals(Screen.Face("S", hue(STUDIO.fingerprint)), row.face)
        assertEquals(row.face, (shown(ShareUiState.Sending(studio)).link as Screen.Link.Sending).pc)
        assertEquals("M", shown(picker).rows.last().face.initial)
    }

    @Test fun `a face takes the first letter of the name, whole and in capitals, and none from no name`() {
        assertEquals("A", face(Pc("akyl", STUDIO)).initial)
        assertEquals("É", face(Pc(" élan", STUDIO)).initial)
        assertEquals("😀", face(Pc("😀 desk", STUDIO)).initial)
        assertEquals("", face(Pc("", STUDIO)).initial)
    }

    @Test fun `the picker has no title on screen and is named for a screen reader`() {
        assertEquals("Choose a device", shown(picker).spoken)
        assertNull(shown(ShareUiState.Sending(studio)).spoken)
    }

    @Test fun `Sent closes on any tap and has no button, unless a screen reader is on, which gets Done`() {
        val sent = shown(ShareUiState.Sent(studio))
        assertTrue(sent.tapCloses)
        assertEquals(emptyList<Screen.Tap>(), sent.taps())

        val read = present(ShareUiState.Sent(studio), link, reader = true)
        assertFalse(read.tapCloses)
        assertEquals(Screen.Button("Done", Screen.Tap.Close), read.primary)

        for (state in everyState + everyFileState - ShareUiState.Sent(studio)) assertFalse("$state", shown(state).tapCloses)
    }

    @Test fun `Sent is felt as done and every failure as refused, and nothing else is felt`() {
        for (state in everyState + everyFileState) {
            val expected = when (state) {
                is ShareUiState.Sent -> Haptic.Confirm
                is Failed -> Haptic.Reject
                else -> null
            }
            assertEquals("$state", expected, shown(state).haptic)
        }
    }

    @Test fun `the sent screen says the PC asks before it keeps anything`() {
        val screen = shown(ShareUiState.Sent(studio))
        assertEquals("Sent to Studio-PC", screen.title)
        assertEquals("Key ${STUDIO.fingerprint}", screen.keyLine?.shown)
        assertEquals("Studio-PC asks before it keeps anything.", screen.body)
    }

    @Test fun `no screen claims what the phone cannot observe`() {
        for (state in everyState) {
            val words = shown(state).words().lowercase()
            for (claim in listOf("delivered", "opened", "received", "accepted")) {
                assertFalse("$state says $claim", claim in words)
            }
        }
    }

    @Test fun `every screen names a PC only together with its key`() {
        for (state in everyState) {
            val screen = shown(state)
            if ("Studio-PC" in screen.title.orEmpty()) {
                assertTrue("$state", STUDIO.fingerprint in screen.words())
            }
        }
    }

    @Test fun `a changed key shows both keys and says nothing was sent`() {
        val screen = shown(Failed(Why.KeyChanged(studio, STUDIO_REINSTALLED)))
        assertEquals("Studio-PC has a new key", screen.title)
        assertEquals(
            listOf(Screen.Fact("Expected", STUDIO.fingerprint), Screen.Fact("Now", STUDIO_REINSTALLED.fingerprint)),
            screen.facts,
        )
        assertTrue("Nothing was sent" in screen.body!!)
    }

    @Test fun `each radio problem says what to turn on or allow`() {
        fun blocked(problem: RadioProblem) = shown(ShareUiState.Blocked(problem))
        assertEquals("Bluetooth is off", blocked(RadioProblem.BluetoothOff).title)
        assertEquals("Turn on", blocked(RadioProblem.BluetoothOff).primary!!.label)
        assertEquals("Permission needed", blocked(RadioProblem.PermissionMissing).title)
        assertEquals("Allow", blocked(RadioProblem.PermissionMissing).primary!!.label)
        assertEquals("Location is off", blocked(RadioProblem.LocationOff).title)
        assertEquals("Open settings", blocked(RadioProblem.LocationOff).primary!!.label)
        assertTrue("Sidepass does not read your location" in blocked(RadioProblem.LocationOff).body!!)
    }

    @Test fun `a permission Android will not ask for again sends the user to Settings and says where to allow it`() {
        val screen = shown(ShareUiState.Blocked(RadioProblem.PermissionRefused))
        assertEquals("Permission needed", screen.title)
        assertEquals(Screen.Button("Open settings", Screen.Tap.Fix), screen.primary)
        assertTrue("Permissions" in screen.body!!)
        assertTrue("Nearby devices" in screen.body!!)
    }

    @Test fun `states that can be retried offer it and unsendable text offers only Close`() {
        assertEquals(listOf(Screen.Tap.Close, Screen.Tap.Retry), shown(ShareUiState.NoPcNearby).taps())
        assertEquals(listOf(Screen.Tap.Close, Screen.Tap.Retry), shown(Failed(Why.CouldNotSend(studio))).taps())
        for (problem in RadioProblem.entries) {
            assertEquals(listOf(Screen.Tap.Close, Screen.Tap.Fix), shown(ShareUiState.Blocked(problem)).taps())
        }
        for (problem in ShareText.Problem.entries) {
            assertEquals(listOf(Screen.Tap.Close), shown(Failed(Why.Unsendable(problem))).taps())
        }
    }

    @Test fun `every screen has a button, but Sending, and Sent that a tap closes`() {
        for (state in everyState + everyFileState - ShareUiState.Sending(studio)) {
            val screen = shown(state)
            assertTrue("$state", screen.taps().isNotEmpty() || screen.tapCloses)
        }
    }

    @Test fun `text can be edited until it is on the air, and files never`() {
        val text = SharePreview.Text("see you at 8")
        assertTrue(canEdit(ShareUiState.Looking, text))
        assertTrue(canEdit(ShareUiState.Countdown(studio, 1.seconds), SharePreview.Secret(12)))
        assertTrue(canEdit(ShareUiState.NoPcNearby, text))
        assertFalse(canEdit(ShareUiState.Sending(studio), text))
        assertFalse(canEdit(ShareUiState.Sent(studio), text))
        assertFalse(canEdit(ShareUiState.Looking, SharePreview.Files(listOf("a.pdf"), 10)))
    }

    @Test fun `the header shows what is being shared`() {
        assertEquals(
            Screen.Header(Screen.Header.Kind.Link, "transit.example.org", "https://transit.example.org/planner"),
            shown(ShareUiState.Looking).header,
        )
        assertEquals(
            Screen.Header(Screen.Header.Kind.Text, "Text", "see you at 8"),
            present(ShareUiState.Looking, SharePreview.Text("see you at 8")).header,
        )
        assertNull(present(Failed(Why.Unsendable(ShareText.Problem.Empty)), SharePreview.Text("")).header)
    }

    @Test fun `a secret is named by its length and never shown`() {
        assertEquals(
            Screen.Header(Screen.Header.Kind.Secret, "Secret", "12 characters, hidden"),
            present(ShareUiState.Looking, SharePreview.Secret(12)).header,
        )
        assertEquals("1 character, hidden", present(ShareUiState.Looking, SharePreview.Secret(1)).header?.detail)
        assertNull(present(Failed(Why.Unsendable(ShareText.Problem.Empty)), SharePreview.Secret(0)).header)
    }

    @Test fun `a secret that cannot be sent is called a secret, and other text is called text`() {
        for (problem in ShareText.Problem.entries) {
            val forSecret = present(Failed(Why.Unsendable(problem)), SharePreview.Secret(5)).copy(header = null).words()
            val forText = shown(Failed(Why.Unsendable(problem))).copy(header = null).words()

            assertTrue("$problem: $forSecret", "secret" in forSecret && "text" !in forSecret)
            assertTrue("$problem: $forText", "text" in forText && "secret" !in forText)
        }
    }

    @Test fun `a sent secret says the PC asks first, and claims no more than that`() {
        val screen = present(ShareUiState.Sent(studio), SharePreview.Secret(12))

        assertEquals("Sent to Studio-PC", screen.title)
        assertEquals("Studio-PC asks before it keeps anything.", screen.body)
    }

    @Test fun `a PC that needs updating or pairing first is named, and only Close is offered`() {
        val update = present(Failed(Why.NeedsUpdate(studio)), SharePreview.Link("example.org", "https://example.org"))
        assertEquals("Can't send to Studio-PC", update.title)
        assertEquals("Key ${STUDIO.fingerprint}", update.keyLine?.shown)
        assertEquals("It needs a newer Sidepass to receive from this phone. Nothing was sent.", update.body)
        assertEquals(listOf(Screen.Tap.Close), update.taps())

        val pair = present(Failed(Why.PairFirst(studio)), SharePreview.Link("example.org", "https://example.org"))
        assertEquals("It takes shares only from paired devices now. Pair with it in Sidepass first.", pair.body)
        assertEquals(listOf(Screen.Tap.Close), pair.taps())
    }

    @Test fun `a secret where pairing is off can be tried again once pairing is on`() {
        val screen = present(Failed(Why.PairingOff(studio)), SharePreview.Secret(12))
        assertEquals("Can't send to Studio-PC", screen.title)
        assertEquals("It isn't taking pairings now. Turn on pairing there, then try again.", screen.body)
        assertEquals(Screen.Button("Try again", Screen.Tap.Retry), screen.primary)
        assertEquals(Screen.Button("Close", Screen.Tap.Close), screen.secondary)
    }

    private val photos = SharePreview.Files(listOf("a.jpg", "b.jpg"), 2048)

    @Test fun `shared files are named in the header with their size`() {
        assertEquals(Screen.Header(Screen.Header.Kind.Files, "2 files, 2.0 KB", "a.jpg, b.jpg"), present(ShareUiState.Looking, photos).header)
        assertEquals(
            Screen.Header(Screen.Header.Kind.Files, "a.jpg", "1 file, 1.0 KB"),
            present(ShareUiState.Looking, SharePreview.Files(listOf("a.jpg"), 1024)).header,
        )
    }

    @Test fun `files are said to be prepared only while a sealed copy is made`() {
        val files = SharePreview.Files(listOf("a.jpg"), 2048)
        val preparing = ShareUiState.Sending(studio, preparing = true)
        assertEquals("Preparing files. Keep this open until Studio-PC is asked.", present(preparing, files).body)
        assertNull(present(ShareUiState.Sending(studio), files).body)
        assertNull(present(preparing, SharePreview.Text("hi")).body)
    }

    @Test fun `offered files say where to accept and that the sheet may close`() {
        val pc = Pc("Studio-PC", STUDIO)
        val screen = present(ShareUiState.Offered(pc), photos)

        assertEquals("Accept on Studio-PC", screen.title)
        assertEquals(Screen.Tap.Close, screen.secondary?.tap)
        assertNull(screen.primary)
    }

    @Test fun `Sent for files claims the fetch, and for text only that the PC asks first`() {
        val pc = Pc("Studio-PC", STUDIO)

        assertEquals("Studio-PC has fetched them.", present(ShareUiState.Sent(pc), photos).body)
        assertEquals("Studio-PC asks before it keeps anything.", present(ShareUiState.Sent(pc), SharePreview.Text("hi")).body)
    }

    @Test fun `only a missing network offers Try again among files that cannot be offered`() {
        val retryable = FileProblem.entries.filter {
            present(Failed(Why.CannotOffer(it)), photos).primary?.tap == Screen.Tap.Retry
        }

        assertEquals(listOf(FileProblem.NoWifi), retryable)
    }

    @Test fun `names are repaired to what a receiver accepts and never repeat`() {
        assertEquals(
            listOf("image.jpg", "image (2).jpg", "__evil.sh", "file", "a_b", "notes", "notes (2)"),
            sendableNames(listOf("image.jpg", "image.jpg", "../evil.sh", null, "a/b", "notes", "notes")),
        )
        assertTrue(sendableNames(listOf("x\u202Egpj.exe", "IMAGE.JPG", "image.jpg")).let { it.toSet().size == 3 && it.all { n -> reducedName(n) != null } })
        // A lone dot, once trimmed, names no file.
        assertEquals(listOf("file", "file (2)"), sendableNames(listOf(". ", " .")))
    }

    @Test fun `no files and names that overflow one offer are refused before any is read, and size never is`() {
        assertEquals(FileProblem.Empty, sendProblem(emptyList()))
        assertNull(sendProblem(List(50) { "IMG_20261215_$it.jpg" }))
        assertEquals(FileProblem.TooMany, sendProblem(List(400) { "IMG_20261215_$it.jpg" }))
    }

    @Test fun `the send notification waits for accept, then counts bytes`() {
        assertEquals(SendNote("Preparing a.mp4", "1.00 GB of 5.00 GB", 200), sendNote(words, Outbound.One("a.mp4"), null, null, 5L shl 30, preparing = 1L shl 30))
        assertEquals(SendNote("Preparing a.mp4", "12 B", null), sendNote(words, Outbound.One("a.mp4"), null, null, 0, preparing = 12))
        assertEquals(SendNote("Sending a.mp4", "Asking the other device", null), sendNote(words, Outbound.One("a.mp4"), null, null, 0))
        assertEquals(
            SendNote("Sending a.mp4 to Studio-PC", "Waiting for Studio-PC to accept", null),
            sendNote(words, Outbound.One("a.mp4"), "Studio-PC", null, 5L shl 30),
        )
        assertEquals(
            SendNote("Sending a.mp4 to Studio-PC", "1.20 GB of 5.00 GB", 239),
            sendNote(words, Outbound.One("a.mp4"), "Studio-PC", 1288490188L, 5L shl 30),
        )
    }

    @Test fun `several files are counted in the send notification, and one is named`() {
        assertEquals(Outbound.One("a.mp4"), outbound(listOf("a.mp4")))
        assertEquals(Outbound.Many(3), outbound(listOf("a.jpg", "b.jpg", "c.jpg")))
        assertEquals("Preparing 3 files", sendNote(words, Outbound.Many(3), null, null, 0, preparing = 12).title)
        assertEquals("Sending 3 files", sendNote(words, Outbound.Many(3), null, null, 0).title)
        assertEquals("Sending 3 files to Studio-PC", sendNote(words, Outbound.Many(3), "Studio-PC", null, 0).title)
        assertEquals("Sent 3 files to Studio-PC", words.about(Outbound.Many(3), R.string.sent_file_to, R.plurals.sent_files_to, "Studio-PC"))
        assertEquals("Studio-PC did not take a.mp4", words.about(Outbound.One("a.mp4"), R.string.pc_refused_file, R.plurals.pc_refused_files, "Studio-PC"))
    }

    @Test fun `a PC that sent no name is called unnamed`() {
        assertEquals("Sent to Unnamed device", shown(ShareUiState.Sent(Pc(org.bledrop.share.pcName(""), STUDIO))).title)
    }

    @Test fun `text that flips carries a lock that says which way it goes`() {
        val plain = present(words, ShareUiState.Looking, ShareCard(SharePreview.Text("Tr0ub4dor&3"), flips = true)).header
        val secret = present(words, ShareUiState.Looking, ShareCard(SharePreview.Secret(11), flips = true)).header
        val url = present(words, ShareUiState.Looking, ShareCard(link, flips = true)).header

        assertEquals(Screen.Lock(on = false, spoken = "Send as secret, off"), plain?.lock)
        assertEquals(Screen.Lock(on = false, spoken = "Send as secret, off"), url?.lock)
        assertEquals(
            Screen.Header(Screen.Header.Kind.Secret, "Secret", "11 characters, hidden", Screen.Lock(on = true, spoken = "Send as secret, on")),
            secret,
        )
    }

    @Test fun `a share that cannot change has no lock`() {
        val files = SharePreview.Files(listOf("a.jpg"), 1024)
        for (preview in listOf(link, SharePreview.Text("see you at 8"), SharePreview.Secret(12), files)) {
            assertNull("$preview", present(words, ShareUiState.Sending(studio), ShareCard(preview)).header?.lock)
        }
    }

    @Test fun `a countdown that started over is drawn from the start`() {
        val first = present(ShareUiState.Countdown(studio, 1.seconds), link)
        val again = present(ShareUiState.Countdown(studio, 1.seconds, restarts = 1), link)

        assertTrue(first.link != again.link)
        assertEquals(first.copy(link = null), again.copy(link = null))
    }
}
