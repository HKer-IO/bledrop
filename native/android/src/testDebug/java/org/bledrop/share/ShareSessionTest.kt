package org.bledrop.share

import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.bledrop.TransferItem
import org.bledrop.TransferLocation
import org.bledrop.share.FakePcs.MACBOOK
import org.bledrop.share.FakePcs.STUDIO
import org.bledrop.share.FakePcs.STUDIO_2
import org.bledrop.share.FakePcs.STUDIO_REINSTALLED
import org.bledrop.share.FakeRadio.Send
import org.bledrop.share.PcRow.Mark.DifferentKey
import org.bledrop.share.PcRow.Mark.LastUsed
import org.bledrop.share.ShareUiState.Blocked
import org.bledrop.share.ShareUiState.Countdown
import org.bledrop.share.ShareUiState.Failed
import org.bledrop.share.ShareUiState.Failed.Why
import org.bledrop.share.ShareUiState.Looking
import org.bledrop.share.ShareUiState.NoPcNearby
import org.bledrop.share.ShareUiState.Offered
import org.bledrop.share.ShareUiState.Pick
import org.bledrop.share.ShareUiState.Sending
import org.bledrop.share.ShareUiState.Sent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val LINK = "https://transit.example.org/planner/routes/2026/winter-timetable"

@OptIn(ExperimentalCoroutinesApi::class)
class ShareSessionTest {
    private val studio = Pc("Studio-PC", STUDIO)
    private val studio2 = Pc("Studio-PC-2", STUDIO_2)
    private val macbook = Pc("Mika's MacBook Air", MACBOOK)

    /** Studio-PC alone: heard at 200 ms, read by 600 ms. */
    private fun studioAlone(send: Send = Send.Works(), keyOnReconnect: PcKey? = null) = FakeRadio {
        studio(send, keyOnReconnect)
    }

    private fun FakeRadio.Script.studio(send: Send = Send.Works(), keyOnReconnect: PcKey? = null) =
        pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, send = send, keyOnReconnect = keyOnReconnect)

    private fun session(
        radio: Radio,
        last: LastPc = FakeLastPc(studio),
        shared: CharSequence? = LINK,
        timings: ShareTimings = ShareTimings(),
    ) = ShareSession(radio, last, Shared.Text(shared), from = "Pixel 9", timings)

    private val read = 601.milliseconds

    @Test fun `the PC used last gets the link with no tap`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(read)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        assertTrue(radio.delivered.isEmpty())
        advanceTimeBy(1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)

        advanceUntilIdle()
        assertTrue(run.isCompleted)
        assertEquals(0, radio.openLinks)
    }

    @Test fun `Send now sends before the window is up`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.send()
        runCurrent()

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        run.cancelAndJoin()
    }

    @Test fun `a tap on Send now after the window expired does not send twice`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        launch { session.run() }
        advanceTimeBy(read + 1.seconds)
        assertEquals(Sent(studio), session.state.value)

        session.send()
        session.send()
        advanceUntilIdle()

        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
    }

    @Test fun `Change PC shows the picker and sends nothing until Send`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.changePc()
        runCurrent()

        val picker = Pick(listOf(PcRow(studio, mark = LastUsed, bars = 2)), chosen = STUDIO, stillLooking = false)
        assertEquals(picker, session.state.value)
        advanceTimeBy(30.seconds)
        assertEquals(picker, session.state.value)
        assertTrue(radio.delivered.isEmpty())

        session.send()
        advanceTimeBy(read)
        assertEquals(Sent(studio), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a second PC heard during the countdown shows the picker before it is even read`() = runTest {
        val radio = FakeRadio {
            studio()
            pc("Studio-PC-2", STUDIO_2, rssi = -50, heardAfter = 900.milliseconds, readTakes = 2.seconds)
        }
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(read)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)

        advanceTimeBy(300.milliseconds)
        assertEquals(
            Pick(listOf(PcRow(studio, mark = LastUsed, bars = 2)), chosen = STUDIO, stillLooking = true),
            session.state.value,
        )

        advanceTimeBy(2.seconds)
        val rows = listOf(PcRow(studio, mark = LastUsed, bars = 2), PcRow(studio2, mark = null, bars = 3))
        assertEquals(Pick(rows, chosen = STUDIO, stillLooking = false), session.state.value)
        advanceTimeBy(30.seconds)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `a sighting that cannot be read delays the zero-tap send but does not cost it`() = runTest {
        val radio = FakeRadio {
            pc("ghost", MACBOOK, heardAfter = 100.milliseconds, readTakes = Duration.INFINITE)
            studio()
        }
        val session = session(radio)
        launch { session.run() }

        advanceTimeBy(10.seconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        advanceTimeBy(1.seconds + read)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `a PC whose open takes 5 seconds still gets the link with no tap when it was used last`() = runTest {
        val radio = FakeRadio { pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 5.seconds) }
        val session = session(radio)
        launch { session.run() }

        advanceTimeBy(5100.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        advanceTimeBy(1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `an unknown PC whose open takes 5 seconds is offered in the picker`() = runTest {
        val radio = FakeRadio { pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 5.seconds) }
        val session = session(radio, FakeLastPc())
        val run = launch { session.run() }

        advanceTimeBy(5201.milliseconds)

        assertEquals(
            Pick(listOf(PcRow(studio, mark = null, bars = 2)), chosen = STUDIO, stillLooking = false),
            session.state.value,
        )
        run.cancelAndJoin()
    }

    @Test fun `an open that starts late and is slow is waited for past the look deadline`() = runTest {
        val radio = FakeRadio { pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 7.seconds, readTakes = 9.seconds) }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(15900.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a sighting whose open never completes ends in No PC nearby once its one attempt is spent`() = runTest {
        val radio = FakeRadio { pc("ghost", MACBOOK, heardAfter = 200.milliseconds, readTakes = Duration.INFINITE) }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(10100.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(NoPcNearby, session.state.value)
        advanceTimeBy(60.seconds)
        assertEquals(NoPcNearby, session.state.value)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a PC that refuses its first connects is read again and still gets the link with no tap`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, readFails = 2)
        }
        val session = session(radio)
        launch { session.run() }

        advanceTimeBy(2300.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        advanceTimeBy(1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `a peer that always refuses does not delay the zero-tap send to the last PC beside it`() = runTest {
        val radio = FakeRadio {
            pc("ghost", MACBOOK, heardAfter = 100.milliseconds, readable = false)
            studio()
        }
        val session = session(radio)
        launch { session.run() }

        advanceTimeBy(read)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        advanceTimeBy(1.seconds)
        assertEquals(Sending(studio), session.state.value)
        advanceTimeBy(read)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `a peer that always refuses, alone, ends in No PC nearby at the look deadline`() = runTest {
        val radio = FakeRadio { pc("ghost", MACBOOK, heardAfter = 100.milliseconds, readable = false) }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(7900.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(200.milliseconds)
        assertEquals(NoPcNearby, session.state.value)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a PC whose first read times out is read again and still gets the link with no tap`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, firstReadTakes = Duration.INFINITE)
        }
        val session = session(radio, timings = ShareTimings(probe = 4.seconds))
        launch { session.run() }

        advanceTimeBy(5500.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        advanceTimeBy(1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `a PC whose first read times out while the picker is up joins it as a row`() = runTest {
        val radio = FakeRadio {
            studio()
            pc("Studio-PC-2", STUDIO_2, rssi = -50, heardAfter = 300.milliseconds, readTakes = 400.milliseconds, firstReadTakes = Duration.INFINITE)
        }
        val session = session(radio, FakeLastPc(), timings = ShareTimings(probe = 4.seconds))
        val run = launch { session.run() }

        advanceTimeBy(4400.milliseconds)
        val alone = listOf(PcRow(studio, mark = null, bars = 2))
        assertEquals(Pick(alone, chosen = STUDIO, stillLooking = false), session.state.value)

        advanceTimeBy(1400.milliseconds)
        val both = listOf(PcRow(studio2, mark = null, bars = 3), PcRow(studio, mark = null, bars = 2))
        assertEquals(Pick(both, chosen = null, stillLooking = false), session.state.value)
        run.cancelAndJoin()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `looking gives up as soon as the last read in flight has failed`() = runTest {
        val radio = FakeRadio {
            pc("ghost", MACBOOK, heardAfter = 5.seconds, readTakes = Duration.INFINITE)
        }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(14900.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(101.milliseconds)
        assertEquals(NoPcNearby, session.state.value)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `sightings that keep arriving cannot hold looking past one probe after its deadline`() = runTest {
        val radio = FakeRadio {
            pc("ghost", MACBOOK, heardAfter = 100.milliseconds, readTakes = Duration.INFINITE)
            pc("ghost 2", STUDIO_2, heardAfter = 7900.milliseconds, readTakes = Duration.INFINITE)
            pc("ghost 3", STUDIO_REINSTALLED, heardAfter = 17800.milliseconds, readTakes = Duration.INFINITE)
        }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(17950.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(51.milliseconds)
        assertEquals(NoPcNearby, session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a scan that dies while the picker is up keeps its rows and they can still be sent to`() = runTest {
        val radio = FakeRadio {
            studio()
            pc("Studio-PC-2", STUDIO_2, rssi = -50, heardAfter = 300.milliseconds)
            scanFails(after = 3.seconds)
        }
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(2.seconds)
        val rows = listOf(PcRow(studio, mark = LastUsed, bars = 2), PcRow(studio2, mark = null, bars = 3))
        assertEquals(Pick(rows, chosen = STUDIO, stillLooking = false), session.state.value)

        advanceTimeBy(30.seconds)
        assertEquals(Pick(rows, chosen = STUDIO, stillLooking = false), session.state.value)

        session.choose(STUDIO_2)
        runCurrent()
        session.send()
        advanceTimeBy(read)
        assertEquals(Sent(studio2), session.state.value)
        assertEquals(mapOf(STUDIO_2 to listOf(LINK)), radio.delivered)
        run.cancelAndJoin()
    }

    @Test fun `a scan that dies before any PC is identified is a failure that Try again can leave`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, heardAfter = 200.milliseconds, readTakes = 3.seconds)
            scanFails(after = 1.seconds)
        }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(1001.milliseconds)
        assertEquals(Failed(Why.CouldNotSend(null)), session.state.value)
        assertEquals(0, radio.openLinks)

        session.retry()
        runCurrent()
        assertEquals(Looking, session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `Bluetooth turned off while the picker is up blocks, since no row can be sent to`() = runTest {
        val radio = studioAlone()
        val session = session(radio, FakeLastPc())
        val run = launch { session.run() }
        advanceTimeBy(read)
        assertTrue(session.state.value is Pick)

        radio.problem = RadioProblem.BluetoothOff
        runCurrent()

        assertEquals(Blocked(RadioProblem.BluetoothOff), session.state.value)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a first-ever PC is suggested in the picker and gets nothing until Send`() = runTest {
        val radio = studioAlone()
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }

        advanceTimeBy(30.seconds)
        assertEquals(
            Pick(listOf(PcRow(studio, mark = null, bars = 2)), chosen = STUDIO, stillLooking = false),
            session.state.value,
        )
        assertTrue(radio.delivered.isEmpty())
        assertNull(last.stored)

        session.send()
        advanceTimeBy(read)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        assertEquals(LastTarget(STUDIO, "Studio-PC"), last.stored)
        run.cancelAndJoin()
    }

    @Test fun `a lone PC whose key is not the last target is not pre-chosen and Send does nothing until its row is tapped`() = runTest {
        val radio = studioAlone()
        val session = session(radio, FakeLastPc(studio2))
        val run = launch { session.run() }

        advanceTimeBy(30.seconds)
        val row = listOf(PcRow(studio, mark = null, bars = 2))
        assertEquals(Pick(row, chosen = null, stillLooking = false), session.state.value)

        session.send()
        advanceTimeBy(30.seconds)
        assertEquals(Pick(row, chosen = null, stillLooking = false), session.state.value)
        assertTrue(radio.delivered.isEmpty())

        session.choose(STUDIO)
        runCurrent()
        assertEquals(Pick(row, chosen = STUDIO, stillLooking = false), session.state.value)
        session.send()
        advanceTimeBy(read)
        assertEquals(Sent(studio), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a PC with the last PC's name and another key is badged, not pre-chosen, and gets nothing without a tap`() = runTest {
        val poser = Pc("Studio-PC", STUDIO_REINSTALLED)
        val radio = FakeRadio { pc("Studio-PC", STUDIO_REINSTALLED, rssi = -40, heardAfter = 200.milliseconds) }
        val last = FakeLastPc(studio)
        val session = session(radio, last)
        val run = launch { session.run() }

        advanceTimeBy(30.seconds)

        assertEquals(
            Pick(listOf(PcRow(poser, mark = DifferentKey, bars = 3)), chosen = null, stillLooking = false),
            session.state.value,
        )
        assertTrue(radio.delivered.isEmpty())
        assertEquals(LastTarget(STUDIO, "Studio-PC"), last.stored)
        run.cancelAndJoin()
    }

    @Test fun `tapping Send twice in the picker sends once`() = runTest {
        val radio = studioAlone(Send.Works(takes = 500.milliseconds))
        val session = session(radio, FakeLastPc())
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.send()
        session.send()
        runCurrent()
        session.send()
        advanceTimeBy(30.seconds)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        run.cancelAndJoin()
    }

    @Test fun `three PCs list the last target first and the text goes to the row that was chosen`() = runTest {
        val radio = FakeRadio {
            pc("Mika's MacBook Air", MACBOOK, rssi = -80, heardAfter = 100.milliseconds)
            pc("Studio-PC-2", STUDIO_2, rssi = -50, heardAfter = 200.milliseconds)
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 300.milliseconds)
        }
        val last = FakeLastPc(studio)
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(1.seconds)

        val rows = listOf(
            PcRow(studio, mark = LastUsed, bars = 2),
            PcRow(studio2, mark = null, bars = 3),
            PcRow(macbook, mark = null, bars = 1),
        )
        assertEquals(Pick(rows, chosen = STUDIO, stillLooking = false), session.state.value)

        session.choose(STUDIO_REINSTALLED)
        runCurrent()
        assertEquals(Pick(rows, chosen = STUDIO, stillLooking = false), session.state.value)

        session.choose(STUDIO_2)
        runCurrent()
        assertEquals(Pick(rows, chosen = STUDIO_2, stillLooking = false), session.state.value)
        assertTrue(radio.delivered.isEmpty())

        session.send()
        runCurrent()
        assertEquals(Sent(studio2), session.state.value)
        assertEquals(mapOf(STUDIO_2 to listOf(LINK)), radio.delivered)
        assertEquals(LastTarget(STUDIO_2, "Studio-PC-2"), last.stored)
        run.cancelAndJoin()
    }

    @Test fun `two sightings with one key are one row`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -80, heardAfter = 100.milliseconds)
            pc("Studio-PC", STUDIO, rssi = -50, heardAfter = 200.milliseconds)
        }
        val session = session(radio, FakeLastPc())
        val run = launch { session.run() }

        advanceTimeBy(1.seconds)

        assertEquals(
            Pick(listOf(PcRow(studio, mark = null, bars = 3)), chosen = STUDIO, stillLooking = false),
            session.state.value,
        )
        run.cancelAndJoin()
    }

    @Test fun `a chosen PC that reconnects with another key is not written to`() = runTest {
        val radio = studioAlone(keyOnReconnect = STUDIO_REINSTALLED)
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.send()
        advanceTimeBy(1.seconds)

        assertEquals(Failed(Why.KeyChanged(studio, STUDIO_REINSTALLED)), session.state.value)
        assertTrue(radio.delivered.isEmpty())
        assertNull(last.stored)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    /** Two photos, and a record of what the session did with each offer it asked for. */
    private class FakeFiles(override val problem: FileProblem? = null, private val failsWith: FileProblem? = null) : SharedFiles {
        override val names = listOf("a.jpg", "b.jpg")
        override val bytes = 2048L
        val fetched = ArrayList<CompletableDeferred<Boolean>>()
        val closed = ArrayList<Int>()
        val told = ArrayList<String>()

        /** Runs as each offer starts. */
        var during: () -> Unit = {}

        /** v3 offers served. False [holds]: the files cannot be held open. */
        var v3Served = 0
        var holds = true

        override suspend fun offerV3(): FileOffer {
            during()
            failsWith?.let { throw FilesException(it) }
            if (!holds) throw FilesException(FileProblem.Unreadable)
            v3Served++
            val n = fetched.size
            val done = CompletableDeferred<Boolean>().also { fetched += it }
            return FileOffer(
                items = names.map { TransferItem(it, 1024, null) },
                at = listOf(TransferLocation("http", "http://192.168.1.9:4000/v3/00")),
                served = { done.await() },
                stop = { closed += n },
                told = { told += it },
                arm = {},
            )
        }
    }

    private fun fileSession(radio: Radio, files: SharedFiles, last: LastPc = FakeLastPc(studio)) =
        ShareSession(radio, last, Shared.Files(files), from = "Pixel 9")

    private fun pairedStudio(answer: String) = FakeRadio {
        pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, v3Files = answer)
    }

    @Test fun `files to a paired PC go over v3 and are Sent once fetched`() = runTest {
        val radio = pairedStudio("queued")
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Offered(studio), session.state.value)
        assertEquals(listOf(listOf("a.jpg", "b.jpg")), radio.offered[STUDIO])
        files.fetched.single().complete(true)
        runCurrent()
        assertEquals(Sent(studio), session.state.value)
        assertEquals(listOf(0), files.closed)
        run.cancelAndJoin()
    }

    @Test fun `a paired PC with no room or busy is said so, and not asked again`() = runTest {
        for ((answer, tooLarge) in listOf("too_large" to true, "busy" to false)) {
            val radio = pairedStudio(answer)
            val files = FakeFiles()
            val session = fileSession(radio, files)
            val run = launch { session.run() }

            advanceTimeBy(read + 1.seconds)
            assertEquals(Failed(Why.Refused(studio, tooLarge)), session.state.value)
            advanceTimeBy(60.seconds)
            assertEquals(Failed(Why.Refused(studio, tooLarge)), session.state.value)
            assertEquals(1, radio.askedV3[STUDIO])
            assertNull(radio.offered[STUDIO])
            assertEquals(listOf(0), files.closed)
            assertEquals(0, radio.openLinks)
            run.cancelAndJoin()
        }
    }

    @Test fun `files a PC answers unsupported say it needs updating, and nothing else is offered`() = runTest {
        val radio = pairedStudio("unsupported")
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Failed(Why.NeedsUpdate(studio)), session.state.value)
        assertEquals(1, radio.askedV3[STUDIO])
        assertNull(radio.offered[STUDIO])
        assertEquals(listOf(0), files.closed)
        run.cancelAndJoin()
    }

    @Test fun `a v3 offer that may have reached the PC is not sent again, over v3 or v1 or v2`() = runTest {
        val radio = pairedStudio("dropped")
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
        advanceTimeBy(60.seconds)
        assertEquals(1, radio.askedV3[STUDIO])
        assertNull(radio.offered[STUDIO])
        assertEquals(listOf(0), files.closed)
        run.cancelAndJoin()
    }

    @Test fun `files that cannot be held open are unreadable, and the PC is not asked`() = runTest {
        val radio = pairedStudio("queued")
        val files = FakeFiles().apply { holds = false }
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Failed(Why.CannotOffer(FileProblem.Unreadable)), session.state.value)
        assertNull(radio.askedV3[STUDIO])
        run.cancelAndJoin()
    }

    @Test fun `files to an unpaired PC go ANON over v3`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, paired = false)
        }
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Offered(studio), session.state.value)
        assertEquals(listOf(listOf("a.jpg", "b.jpg")), radio.offered[STUDIO])
        files.fetched.single().complete(true)
        runCurrent()
        assertEquals(Sent(studio), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a PC with no v3 gets nothing and is said to need updating`() = runTest {
        for (shared in listOf(Shared.Text("https://example.org/a"), Shared.Secret("Tr0ub4dor&3"), Shared.Files(FakeFiles()))) {
            val radio = FakeRadio {
                pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, speaksV3 = false)
            }
            val session = ShareSession(radio, FakeLastPc(studio), shared, from = "Pixel 9")
            val run = launch { session.run() }
            advanceTimeBy(read + 1.seconds)
            assertEquals(Failed(Why.NeedsUpdate(studio)), session.state.value)
            assertTrue(radio.delivered.isEmpty() && radio.secrets.isEmpty() && radio.offered.isEmpty() && radio.pairings.isEmpty())
            run.cancelAndJoin()
        }
    }

    @Test fun `an unpaired phone is told to pair first where only paired devices are taken`() = runTest {
        for (shared in listOf(Shared.Text("https://example.org/a"), Shared.Files(FakeFiles()))) {
            val radio = FakeRadio {
                pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, paired = false, takesUnpaired = false)
            }
            val session = ShareSession(radio, FakeLastPc(studio), shared, from = "Pixel 9")
            val run = launch { session.run() }
            advanceTimeBy(read + 1.seconds)
            assertEquals(Failed(Why.PairFirst(studio)), session.state.value)
            assertTrue(radio.delivered.isEmpty() && radio.offered.isEmpty())
            run.cancelAndJoin()
        }
    }

    @Test fun `an unpaired secret goes with a pairing, never ANON`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, paired = false)
        }
        val session = ShareSession(radio, FakeLastPc(studio), Shared.Secret("Tr0ub4dor&3"), from = "Pixel 9")
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to 1), radio.pairings)
        assertEquals(mapOf(STUDIO to listOf("Tr0ub4dor&3")), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `a cancelled code ends the share, and a failed pairing is not tried again on its own`() = runTest {
        for (pairing in listOf(FakeRadio.Pairing.Cancelled, FakeRadio.Pairing.Fails)) {
            val radio = FakeRadio {
                pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, paired = false, pairing = pairing)
            }
            val session = ShareSession(radio, FakeLastPc(studio), Shared.Secret("Tr0ub4dor&3"), from = "Pixel 9")
            val run = launch { session.run() }
            advanceTimeBy(read + 1.seconds)
            assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
            advanceTimeBy(60.seconds)
            assertEquals(mapOf(STUDIO to 1), radio.pairings)
            assertTrue(radio.secrets.isEmpty())
            run.cancelAndJoin()
        }
    }

    @Test fun `an unpaired secret where pairing is off says so and pairs nothing`() = runTest {
        val radio = FakeRadio {
            pc("Studio-PC", STUDIO, rssi = -70, heardAfter = 200.milliseconds, readTakes = 400.milliseconds, paired = false, takesPairing = false)
        }
        val session = ShareSession(radio, FakeLastPc(studio), Shared.Secret("Tr0ub4dor&3"), from = "Pixel 9")
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds)
        assertEquals(Failed(Why.PairingOff(studio)), session.state.value)
        assertTrue(radio.pairings.isEmpty() && radio.secrets.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `files are offered, and Sent waits for the PC to fetch them`() = runTest {
        val radio = studioAlone()
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Offered(studio), session.state.value)
        assertEquals(listOf(listOf("a.jpg", "b.jpg")), radio.offered[STUDIO])
        assertEquals(SharePreview.Files(listOf("a.jpg", "b.jpg"), 2048), session.card.value.preview)

        advanceTimeBy(40.seconds)
        assertEquals(Offered(studio), session.state.value)
        files.fetched.single().complete(true)
        runCurrent()
        assertEquals(Sent(studio), session.state.value)
        assertEquals(listOf(0), files.closed)
        run.cancelAndJoin()
    }

    @Test fun `files the serving gave up on stop being served, however long that took, and Try again seals them anew`() = runTest {
        val radio = studioAlone()
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds + 500.seconds)
        assertEquals(Offered(studio), session.state.value)
        files.fetched.single().complete(false)
        runCurrent()
        assertEquals(Failed(Why.NotFetched(studio)), session.state.value)
        assertEquals(listOf(0), files.closed)

        session.retry()
        advanceTimeBy(read + 1.seconds)
        assertEquals(Offered(studio), session.state.value)
        assertEquals(2, files.fetched.size)
        run.cancelAndJoin()
    }

    @Test fun `files that cannot be offered never touch the radio`() = runTest {
        val radio = studioAlone()
        val session = fileSession(radio, FakeFiles(problem = FileProblem.NoSpace))
        val run = launch { session.run() }

        advanceTimeBy(10.seconds)
        assertEquals(Failed(Why.CannotOffer(FileProblem.NoSpace)), session.state.value)
        assertTrue(radio.offered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `files that turn out unreadable are a failure and nothing is offered`() = runTest {
        val radio = studioAlone()
        val session = fileSession(radio, FakeFiles(failsWith = FileProblem.Unreadable))
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds)
        assertEquals(Failed(Why.CannotOffer(FileProblem.Unreadable)), session.state.value)
        assertTrue(radio.offered.isEmpty())
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `leaving after the offer keeps the files served`() = runTest {
        val radio = studioAlone()
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds)
        assertEquals(Offered(studio), session.state.value)

        session.close()
        runCurrent()

        assertTrue(run.isCompleted)
        assertEquals(listOf("Studio-PC"), files.told)
        assertTrue(files.closed.isEmpty())
    }

    @Test fun `leaving while the offer is being written lets it finish and keeps the files served`() = runTest {
        val radio = studioAlone(Send.Works(takes = 2.seconds))
        val files = FakeFiles()
        val session = fileSession(radio, files)
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds + 500.milliseconds)
        assertEquals(Sending(studio), session.state.value)

        session.close()
        runCurrent()
        assertFalse(run.isCompleted)
        advanceTimeBy(2.seconds)

        assertTrue(run.isCompleted)
        assertEquals(listOf(listOf("a.jpg", "b.jpg")), radio.offered[STUDIO])
        assertEquals(listOf("Studio-PC"), files.told)
        assertTrue(files.closed.isEmpty())
    }

    @Test fun `nothing heard for 8 seconds shows No PC nearby and Look again finds a PC that has appeared`() = runTest {
        val radio = FakeRadio()
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(7900.milliseconds)
        assertEquals(Looking, session.state.value)
        advanceTimeBy(200.milliseconds)
        assertEquals(NoPcNearby, session.state.value)

        radio.add { studio() }
        session.retry()
        runCurrent()
        assertEquals(Looking, session.state.value)
        advanceTimeBy(read + 1.seconds)
        assertEquals(Sent(studio), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `a missing permission blocks and after the fix a retry looks`() = runTest {
        val radio = studioAlone().apply { problem = RadioProblem.PermissionMissing }
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(30.seconds)
        assertEquals(Blocked(RadioProblem.PermissionMissing), session.state.value)

        session.retry()
        runCurrent()
        assertEquals(Blocked(RadioProblem.PermissionMissing), session.state.value)

        radio.problem = null
        session.retry()
        advanceTimeBy(read)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)
        run.cancelAndJoin()
    }

    @Test fun `Bluetooth turned off while looking blocks and the share survives it`() = runTest {
        val radio = FakeRadio()
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(1.seconds)

        radio.problem = RadioProblem.BluetoothOff
        runCurrent()

        assertEquals(Blocked(RadioProblem.BluetoothOff), session.state.value)
        assertTrue(run.isActive)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a link that drops once is reconnected and the text arrives once`() = runTest {
        val radio = studioAlone(Send.Fails(times = 1))
        val session = session(radio)
        launch { session.run() }

        advanceTimeBy(read + 2.seconds)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        advanceUntilIdle()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `a send that may have arrived is reported and never sent again`() = runTest {
        val radio = studioAlone(Send.ArrivesThenFails)
        val session = session(radio)
        val run = launch { session.run() }

        advanceTimeBy(read + 2.seconds)

        assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a send that keeps failing is reported, forgets nothing, and Try again can work`() = runTest {
        val radio = studioAlone(Send.Fails(times = 2))
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.send()
        advanceTimeBy(2.seconds)
        assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
        assertTrue(radio.delivered.isEmpty())
        assertNull(last.stored)
        assertEquals(0, radio.openLinks)

        session.retry()
        advanceTimeBy(read)
        session.send()
        advanceTimeBy(1.seconds)
        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        assertEquals(LastTarget(STUDIO, "Studio-PC"), last.stored)
        run.cancelAndJoin()
    }

    @Test fun `text the wire refuses fails before anything is looked for`() = runTest {
        val refused = mapOf(
            null to ShareText.Problem.Empty,
            "a".repeat(2001) to ShareText.Problem.TooLong,
            "bell\u0007" to ShareText.Problem.ForbiddenCharacter,
        )
        for ((shared, problem) in refused) {
            val radio = studioAlone()
            val session = session(radio, shared = shared)
            assertEquals(Failed(Why.Unsendable(problem)), session.state.value)
            val run = launch { session.run() }

            advanceTimeBy(30.seconds)
            session.retry()
            session.send()
            advanceTimeBy(30.seconds)

            assertEquals(Failed(Why.Unsendable(problem)), session.state.value)
            assertTrue(radio.delivered.isEmpty())
            session.close()
            runCurrent()
            assertTrue(run.isCompleted)
        }
    }

    @Test fun `closing during the countdown sends nothing`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(read)
        assertEquals(1, radio.openLinks)

        session.close()
        runCurrent()

        assertTrue(run.isCompleted)
        advanceTimeBy(30.seconds)
        assertTrue(radio.delivered.isEmpty())
        assertEquals(0, radio.openLinks)
    }

    @Test fun `closing while still reconnecting for a send leaves at once and sends nothing`() = runTest {
        val radio = studioAlone()
        val session = session(radio, FakeLastPc())
        val run = launch { session.run() }
        advanceTimeBy(read)
        runCurrent()
        session.send()
        runCurrent()
        assertEquals(Sending(studio), session.state.value)

        session.close()
        runCurrent()

        assertTrue(run.isCompleted)
        advanceTimeBy(30.seconds)
        assertTrue(radio.delivered.isEmpty())
        assertEquals(0, radio.openLinks)
    }

    @Test fun `closing while reconnecting after a failed write leaves at once and sends nothing`() = runTest {
        val radio = studioAlone(Send.Fails(times = 1))
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(read)
        runCurrent()
        session.send()
        advanceTimeBy(600.milliseconds)
        assertEquals(Sending(studio), session.state.value)

        session.close()
        runCurrent()

        assertTrue(run.isCompleted)
        advanceTimeBy(30.seconds)
        assertTrue(radio.delivered.isEmpty())
        assertEquals(null, last.stored)
        assertEquals(0, radio.openLinks)
    }

    @Test fun `closing during a write that then fails sends nothing on a new link`() = runTest {
        val radio = studioAlone(Send.Fails(times = 1, after = 2.seconds))
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(read)
        session.send()
        advanceTimeBy(1.seconds)
        assertEquals(Sending(studio), session.state.value)

        session.close()
        advanceTimeBy(30.seconds)

        assertTrue(run.isCompleted)
        assertTrue(radio.delivered.isEmpty())
        assertEquals(null, last.stored)
        assertEquals(0, radio.openLinks)
    }

    @Test fun `closing while sending still finishes the write and remembers the PC`() = runTest {
        val radio = studioAlone(Send.Works(takes = 2.seconds))
        val last = FakeLastPc()
        val session = session(radio, last)
        val run = launch { session.run() }
        advanceTimeBy(read)
        session.send()
        advanceTimeBy(1.seconds)
        assertEquals(Sending(studio), session.state.value)

        session.close()
        runCurrent()
        assertFalse(run.isCompleted)
        advanceTimeBy(2.seconds)

        assertTrue(run.isCompleted)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
        assertEquals(LastTarget(STUDIO, "Studio-PC"), last.stored)
        assertEquals(0, radio.openLinks)
    }

    @Test fun `cancelling the share closes the link it was holding`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        val run = launch { session.run() }
        advanceTimeBy(read)
        assertEquals(1, radio.openLinks)

        run.cancelAndJoin()

        assertEquals(0, radio.openLinks)
        assertTrue(radio.delivered.isEmpty())
    }

    @Test fun `a session cannot be run twice`() = runTest {
        val radio = studioAlone()
        val session = session(radio)
        launch { session.run() }
        advanceUntilIdle()

        var refused = false
        try {
            session.run()
        } catch (e: IllegalStateException) {
            refused = true
        }
        assertTrue(refused)
        assertEquals(mapOf(STUDIO to listOf(LINK)), radio.delivered)
    }

    private val secret = "hunter2 \uD83D\uDD11\n"

    private fun secretSession(radio: Radio, shared: CharSequence? = secret, last: LastPc = FakeLastPc(studio)) =
        ShareSession(radio, last, Shared.Secret(shared), from = "Pixel 9")

    @Test fun `a secret goes out as a secret, as it was copied, and never as text`() = runTest {
        val radio = studioAlone()
        val last = FakeLastPc()
        val session = secretSession(radio, last = last)
        val run = launch { session.run() }
        advanceTimeBy(read)

        session.send()
        advanceTimeBy(read)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(secret)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        assertEquals(LastTarget(STUDIO, "Studio-PC"), last.stored)
        run.cancelAndJoin()
        assertEquals(0, radio.openLinks)
    }

    @Test fun `the preview of a secret is its length in characters and holds none of it`() = runTest {
        val session = secretSession(studioAlone())

        assertEquals(SharePreview.Secret(10), session.card.value.preview)
        assertFalse(session.card.value.preview.toString().contains("hunter2"))
    }

    @Test fun `a secret that cannot be sent is refused before the radio is touched and is not sent as text`() = runTest {
        val refused = mapOf(
            null to ShareText.Problem.Empty,
            "" to ShareText.Problem.Empty,
            "pass\u0007word" to ShareText.Problem.ForbiddenCharacter,
            "a".repeat(2001) to ShareText.Problem.TooLong,
        )
        for ((shared, problem) in refused) {
            val radio = studioAlone()
            val session = secretSession(radio, shared)
            val run = launch { session.run() }

            advanceTimeBy(30.seconds)

            assertEquals(Failed(Why.Unsendable(problem)), session.state.value)
            assertTrue(radio.secrets.isEmpty())
            assertTrue(radio.delivered.isEmpty())
            assertEquals(0, radio.openLinks)
            run.cancelAndJoin()
        }
    }

    @Test fun `a secret the PC never takes fails after one try and does not stay on Sending`() = runTest {
        val radio = studioAlone(Send.NeverFinishes)
        val session = secretSession(radio)
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds + 10.seconds)
        assertEquals(Sending(studio), session.state.value)

        advanceTimeBy(55.seconds)

        assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
        assertTrue(radio.secrets.isEmpty())
        assertEquals(0, radio.openLinks)
        run.cancelAndJoin()
    }

    @Test fun `a secret whose link drops is sent once on a new link`() = runTest {
        val radio = studioAlone(Send.Fails(times = 1))
        val session = secretSession(radio)
        val run = launch { session.run() }

        advanceTimeBy(read + 1.seconds + read)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(secret)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    private val password = "Tr0ub4dor&3"

    private fun flips(session: ShareSession) = session.card.value.flips

    @Test fun `text that can go both ways opens as it was handed over and says it flips`() = runTest {
        assertEquals(ShareCard(SharePreview.Text("see you at 8"), flips = true), session(studioAlone(), shared = "see you at 8").card.value)
        assertEquals(ShareCard(SharePreview.Secret(11), flips = true), secretSession(studioAlone(), password).card.value)
    }

    @Test fun `flipped to a secret while looking, the text goes out as a secret and never as text`() = runTest {
        val radio = studioAlone()
        val session = session(radio, shared = password)
        val run = launch { session.run() }
        assertEquals(Looking, session.state.value)

        session.sendAsSecret(true)
        assertEquals(ShareCard(SharePreview.Secret(11), flips = true), session.card.value)
        assertFalse(session.card.value.toString().contains(password))
        advanceTimeBy(read + 1.seconds)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(password)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `flipped to text while looking, a guessed secret goes out as text`() = runTest {
        val radio = studioAlone()
        val session = secretSession(radio, password)
        val run = launch { session.run() }

        session.sendAsSecret(false)
        assertEquals(ShareCard(SharePreview.Text(password), flips = true), session.card.value)
        advanceTimeBy(read + 1.seconds)

        assertEquals(mapOf(STUDIO to listOf(password)), radio.delivered)
        assertTrue(radio.secrets.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `a flip during the countdown starts the cancel window over`() = runTest {
        val radio = studioAlone()
        val session = session(radio, shared = password)
        val run = launch { session.run() }
        advanceTimeBy(read + 900.milliseconds)
        assertEquals(Countdown(studio, 1.seconds), session.state.value)

        session.sendAsSecret(true)
        runCurrent()
        assertEquals(Countdown(studio, 1.seconds, restarts = 1), session.state.value)
        advanceTimeBy(900.milliseconds)
        assertEquals(Countdown(studio, 1.seconds, restarts = 1), session.state.value)
        assertTrue(radio.secrets.isEmpty())
        advanceTimeBy(101.milliseconds)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(password)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `setting the kind it already has does not start the cancel window over`() = runTest {
        val radio = studioAlone()
        val session = session(radio, shared = password)
        val run = launch { session.run() }
        advanceTimeBy(read + 900.milliseconds)

        session.sendAsSecret(false)
        advanceTimeBy(101.milliseconds)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(password)), radio.delivered)
        run.cancelAndJoin()
    }

    @Test fun `flipped in the picker, the chosen PC gets a secret`() = runTest {
        val radio = studioAlone()
        val session = session(radio, FakeLastPc(), shared = password)
        val run = launch { session.run() }
        advanceTimeBy(read)
        assertTrue(session.state.value is Pick)

        session.sendAsSecret(true)
        session.send()
        advanceTimeBy(read)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(mapOf(STUDIO to listOf(password)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `flipped while nothing is nearby or Bluetooth is off, the next look sends a secret`() = runTest {
        for (blocked in listOf(false, true)) {
            val radio = FakeRadio()
            if (blocked) radio.problem = RadioProblem.BluetoothOff
            val session = session(radio, shared = password)
            val run = launch { session.run() }
            advanceTimeBy(30.seconds)
            assertEquals(if (blocked) Blocked(RadioProblem.BluetoothOff) else NoPcNearby, session.state.value)

            session.sendAsSecret(true)
            assertEquals(ShareCard(SharePreview.Secret(11), flips = true), session.card.value)
            radio.problem = null
            radio.add { studio() }
            session.retry()
            advanceTimeBy(read + 1.seconds)

            assertEquals(Sent(studio), session.state.value)
            assertEquals(mapOf(STUDIO to listOf(password)), radio.secrets)
            assertTrue(radio.delivered.isEmpty())
            run.cancelAndJoin()
        }
    }

    @Test fun `once sending has begun a flip changes nothing, through a retry too`() = runTest {
        val radio = studioAlone(Send.Fails(times = 2))
        val session = secretSession(radio, password)
        val run = launch { session.run() }
        advanceTimeBy(read + 1.seconds)
        assertEquals(Sending(studio), session.state.value)
        assertEquals(ShareCard(SharePreview.Secret(11)), session.card.value)

        session.sendAsSecret(false)
        advanceTimeBy(read)
        assertEquals(Failed(Why.CouldNotSend(studio)), session.state.value)
        session.sendAsSecret(false)
        session.retry()
        runCurrent()
        assertEquals(Looking, session.state.value)
        session.sendAsSecret(false)
        advanceTimeBy(read + 1.seconds + read)

        assertEquals(Sent(studio), session.state.value)
        assertEquals(ShareCard(SharePreview.Secret(11)), session.card.value)
        assertEquals(mapOf(STUDIO to listOf(password)), radio.secrets)
        assertTrue(radio.delivered.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `text only one envelope takes does not flip`() = runTest {
        val padded = password + " ".repeat(1995)
        val classicalOnly = session(studioAlone(), shared = padded)
        assertEquals(ShareCard(SharePreview.Text(password)), classicalOnly.card.value)
        classicalOnly.sendAsSecret(true)
        assertEquals(ShareCard(SharePreview.Text(password)), classicalOnly.card.value)

        val secretOnly = secretSession(studioAlone(), "   ")
        assertEquals(ShareCard(SharePreview.Secret(3)), secretOnly.card.value)
        secretOnly.sendAsSecret(false)
        assertEquals(ShareCard(SharePreview.Secret(3)), secretOnly.card.value)
    }

    @Test fun `a secret the secret envelope refuses does not flip to text and stays refused`() = runTest {
        val radio = studioAlone()
        val session = secretSession(radio, password + " ".repeat(1995))
        val run = launch { session.run() }

        session.sendAsSecret(false)
        advanceTimeBy(30.seconds)

        assertEquals(Failed(Why.Unsendable(ShareText.Problem.TooLong)), session.state.value)
        assertEquals(ShareCard(SharePreview.Secret(2006)), session.card.value)
        assertTrue(radio.delivered.isEmpty())
        assertTrue(radio.secrets.isEmpty())
        run.cancelAndJoin()
    }

    @Test fun `files do not flip`() = runTest {
        val session = fileSession(studioAlone(), FakeFiles())

        session.sendAsSecret(true)

        assertFalse(flips(session))
        assertTrue(session.card.value.preview is SharePreview.Files)
    }
}
