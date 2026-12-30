package org.bledrop.share

import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import org.bledrop.TransferItem
import org.bledrop.TransferLocation
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.channelFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * A scripted radio. All waiting is `delay`, so tests step it with virtual time and the
 * emulator plays it in real time.
 *
 *   FakeRadio {
 *       pc("Studio-PC", key = FakePcs.STUDIO, rssi = -48, heardAfter = 200.milliseconds)
 *       pc("Studio-PC-2", key = FakePcs.STUDIO_2, heardAfter = 900.milliseconds)
 *   }
 */
class FakeRadio(script: Script.() -> Unit = {}) : Radio {
    private val script = Script().apply(script)
    private val trouble = MutableStateFlow<RadioProblem?>(null)
    private val written = LinkedHashMap<PcKey, MutableList<String>>()

    /** Set mid-scan to model Bluetooth turned off: the running scan fails. */
    var problem: RadioProblem?
        get() = trouble.value
        set(value) {
            trouble.value = value
        }

    /** File offers each PC queued, as the names offered, in order. */
    val offered = LinkedHashMap<PcKey, MutableList<List<String>>>()

    /** How many files offers each PC was asked, whatever it answered. */
    val askedV3 = LinkedHashMap<PcKey, Int>()

    /** What reached each PC through [PcLink.send]: key to bodies written, in order. */
    val delivered: Map<PcKey, List<String>> get() = written

    /** What reached each PC as a secret, PAIRED or with a pairing: key to bodies, in order. */
    val secrets = LinkedHashMap<PcKey, MutableList<String>>()

    /** Pairings started, each one a code on the PC's screen. */
    val pairings = LinkedHashMap<PcKey, Int>()

    /** Links open right now. */
    var openLinks: Int = 0
        private set

    /** More PCs, heard by scans that start after this call. */
    fun add(more: Script.() -> Unit) {
        script.more()
    }

    override fun problem(): RadioProblem? = problem

    override fun scan(): Flow<Sighting> = channelFlow {
        launch {
            val why = trouble.first { it != null }
            close(RadioException("scan stopped: $why"))
        }
        script.scanFailsAfter?.let {
            launch {
                delay(it)
                close(RadioException("scan failed"))
            }
        }
        var at = Duration.ZERO
        script.pcs.sortedBy { it.heardAfter }.forEachIndexed { i, pc ->
            delay(pc.heardAfter - at)
            at = pc.heardAfter
            send(FakeSighting("fake-$i", pc))
        }
        awaitClose()
    }

    class Script {
        internal val pcs = ArrayList<FakePc>()
        internal var scanFailsAfter: Duration? = null

        /** Every scan dies this long after it starts, with no [problem] to explain it. */
        fun scanFails(after: Duration) {
            scanFailsAfter = after
        }

        fun pc(
            name: String,
            key: PcKey,
            rssi: Int = -50,
            heardAfter: Duration = Duration.ZERO,
            readTakes: Duration = Duration.ZERO,
            /** How long the first open takes, when that differs from the ones after it. */
            firstReadTakes: Duration = readTakes,
            /** false: open() throws once [readTakes] has passed. */
            readable: Boolean = true,
            /** The first this many opens throw, as a refused connect does. Later ones work. */
            readFails: Int = 0,
            send: Send = Send.Works(),
            /** The `device_id` every open after the first answers with. */
            keyOnReconnect: PcKey? = null,
            /** This phone is paired with the PC: everything goes PAIRED. */
            paired: Boolean = true,
            /**
             * What the PC answers a files offer: "queued", "unsupported", "too_large" or "busy";
             * anything else is a link that dropped once the offer may have gone out.
             */
            v3Files: String = "queued",
            /** The PC serves INFO. Without it, it needs a newer Sidepass. */
            speaksV3: Boolean = true,
            /** INFO's UNPAIRED and PAIRING. */
            takesUnpaired: Boolean = true,
            takesPairing: Boolean = true,
            /** How a pairing for an unpaired secret ends. */
            pairing: Pairing = Pairing.Works,
        ) {
            pcs += FakePc(name, key, rssi, heardAfter, readTakes, firstReadTakes, readable, readFails, send, keyOnReconnect, paired, v3Files, speaksV3, takesUnpaired, takesPairing, pairing)
        }
    }

    enum class Pairing {
        Works,

        /** The user cancels the code. */
        Cancelled,

        /** A wrong code, or a decline on the PC. */
        Fails,
    }

    sealed interface Send {
        data class Works(val takes: Duration = Duration.ZERO) : Send

        /** The first [times] writes fail, each [after] that long on the air. Later ones work. */
        data class Fails(val times: Int = Int.MAX_VALUE, val after: Duration = Duration.ZERO) : Send

        data object NeverFinishes : Send

        /** The text reaches the PC, and the write fails after: the sender cannot tell it arrived. */
        data object ArrivesThenFails : Send
    }

    internal class FakePc(
        val name: String,
        val key: PcKey,
        val rssi: Int,
        val heardAfter: Duration,
        val readTakes: Duration,
        val firstReadTakes: Duration,
        val readable: Boolean,
        val readFails: Int,
        val send: Send,
        val keyOnReconnect: PcKey?,
        val paired: Boolean,
        val v3Files: String,
        val speaksV3: Boolean,
        val takesUnpaired: Boolean,
        val takesPairing: Boolean,
        val pairing: Pairing,
    ) {
        var tries = 0
        var opens = 0
        var failedWrites = 0
    }

    private inner class FakeSighting(override val id: String, private val script: FakePc) : Sighting {
        override val rssi: Int get() = script.rssi

        override suspend fun open(): PcLink {
            val nth = ++script.tries
            delay(if (nth == 1) script.firstReadTakes else script.readTakes)
            if (!script.readable || nth <= script.readFails) throw RadioException("${script.name} did not answer")
            val key = script.keyOnReconnect?.takeIf { script.opens > 0 } ?: script.key
            script.opens++
            openLinks++
            return FakeLink(Pc(script.name, key), script)
        }
    }

    private inner class FakeLink(override val pc: Pc, private val script: FakePc) : PcLink {
        private var open = true

        override suspend fun send(text: ShareText) {
            write()
            written.getOrPut(pc.key) { ArrayList() } += text.body
            if (script.send == Send.ArrivesThenFails) throw MaybeSentException("the link to ${pc.name} dropped after the message")
        }

        override suspend fun secret(secret: ShareSecret) {
            check(script.paired) { "a secret goes PAIRED only" }
            write()
            secrets.getOrPut(pc.key) { ArrayList() } += secret.body
        }

        override val paired: Boolean get() = script.paired
        override val speaksV3: Boolean get() = script.speaksV3
        override val takesUnpaired: Boolean get() = script.takesUnpaired
        override val takesPairing: Boolean get() = script.takesPairing


        /** As [BleRadio]: answers as the PC's ACK does. */
        override suspend fun offerV3(files: FileOffer, from: String): Boolean {
            askedV3[pc.key] = (askedV3[pc.key] ?: 0) + 1
            write()
            return when (val answer = script.v3Files) {
                "queued" -> true.also { offered.getOrPut(pc.key) { ArrayList() } += files.items.map { it.name } }
                "unsupported" -> false
                "too_large" -> throw PcRefusedException(tooLarge = true)
                "busy" -> throw PcRefusedException(tooLarge = false)
                else -> throw MaybeSentException("the receiver answered $answer", null)
            }
        }

        override suspend fun pairAndSend(secret: ShareSecret, left: () -> Boolean): Boolean {
            pairings[pc.key] = (pairings[pc.key] ?: 0) + 1
            if (left()) throw CodeCancelledException()
            when (script.pairing) {
                Pairing.Works -> secrets.getOrPut(pc.key) { ArrayList() } += secret.body
                Pairing.Cancelled -> throw CodeCancelledException()
                Pairing.Fails -> throw IllegalStateException("the code didn't match")
            }
            return true
        }

        private suspend fun write() {
            when (val send = script.send) {
                is Send.Works -> delay(send.takes)
                is Send.Fails ->
                    if (script.failedWrites < send.times) {
                        delay(send.after)
                        script.failedWrites++
                        throw RadioException("the link to ${pc.name} dropped")
                    }
                Send.NeverFinishes -> awaitCancellation()
                Send.ArrivesThenFails -> {}
            }
        }

        override fun close() {
            if (open) openLinks--
            open = false
        }
    }
}

/** A last target held in memory. */
class FakeLastPc(var stored: LastTarget? = null) : LastPc {
    constructor(pc: Pc) : this(LastTarget(pc.key, pc.name))

    override fun load(): LastTarget? = stored

    override fun save(pc: Pc) {
        stored = LastTarget(pc.key, pc.name)
    }
}

/** `device_id`s, as INFO carries them: the same as the iPhone's `FakePcs`, so fingerprints match. */
object FakePcs {
    val STUDIO = key("68f53e51da51e02cac2fcf149f90d086")
    val STUDIO_2 = key("23385f21a89e2ca951a05914ccfa417e")
    val MACBOOK = key("0c66d39a0c87577a23c70a75c8fce40e")
    val STUDIO_REINSTALLED = key("f7be4be7b7dd3634dceebcb955e288df")
    val DEN = key("d2040c551f58e52b0444b12fa3ea8254")
    val WORKSHOP = key("6d348f74ce5adea666efcb12081b8ee9")
    val LAB = key("be8f0d7044f4e84001b6475ea8669451")
    val ATTIC = key("55286479e0876d6c41e820d0d1843d34")

    private fun key(hex: String): PcKey = checkNotNull(PcKey.parseHex(hex))
}

/**
 * The states of the sheet, each reachable with no Bluetooth and no tap: a debug build reads
 * the name from the `sidepass_demo` intent extra. Each entry is a script, a last target and
 * timings that hold its state on screen.
 */
@Suppress("EnumEntryName")
enum class Demo(val shows: (ShareUiState) -> Boolean) {
    looking({ it is ShareUiState.Looking }),
    countdown({ it is ShareUiState.Countdown }),
    secret_guess({ it is ShareUiState.Countdown }),
    pick({ it is ShareUiState.Pick && it.rows.size == 3 }),
    pick_first({ it is ShareUiState.Pick && it.rows.size == 1 && it.chosen != null }),
    many({ it is ShareUiState.Pick && it.rows.size == 8 }),
    different_key({ it is ShareUiState.Pick && it.chosen == null && it.rows.any { row -> row.mark == PcRow.Mark.DifferentKey } }),
    sending({ it is ShareUiState.Sending }),
    sent({ it is ShareUiState.Sent }),
    none({ it is ShareUiState.NoPcNearby }),
    bt_off({ it == ShareUiState.Blocked(RadioProblem.BluetoothOff) }),
    no_permission({ it == ShareUiState.Blocked(RadioProblem.PermissionMissing) }),
    no_permission_settings({ it == ShareUiState.Blocked(RadioProblem.PermissionRefused) }),
    location_off({ it == ShareUiState.Blocked(RadioProblem.LocationOff) }),
    failed({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.CouldNotSend }),
    key_changed({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.KeyChanged }),
    too_long({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.Unsendable }),
    files_offered({ it is ShareUiState.Offered }),
    files_not_fetched({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.NotFetched }),
    files_refused({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.CannotOffer }),
    needs_update({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.NeedsUpdate }),
    pair_first({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.PairFirst }),
    pairing_off({ (it as? ShareUiState.Failed)?.why is ShareUiState.Failed.Why.PairingOff }),
    files_no_room({ ((it as? ShareUiState.Failed)?.why as? ShareUiState.Failed.Why.Refused)?.tooLarge == true }),
    files_busy({ ((it as? ShareUiState.Failed)?.why as? ShareUiState.Failed.Why.Refused)?.tooLarge == false }),
    ;

    /** What the demo shares: what the intent carried, unless the demo is about what is shared. */
    fun shared(fromIntent: Shared): Shared = when (this) {
        too_long -> Shared.Text("a".repeat(2001))
        files_offered, files_no_room, files_busy -> Shared.Files(DemoFiles(null, fetched = null))
        files_not_fetched -> Shared.Files(DemoFiles(null, fetched = false))
        files_refused -> Shared.Files(DemoFiles(FileProblem.NoSpace, fetched = null))
        pairing_off -> Shared.Secret("correct horse battery staple")
        secret_guess -> Shared.text("Tr0ub4dor&3", flaggedSensitive = false)
        else -> fromIntent
    }

    fun radio(): FakeRadio = when (this) {
        looking, none, too_long, files_refused -> FakeRadio()
        countdown, secret_guess, pick_first, sent, files_offered, files_not_fetched -> FakeRadio { studio() }
        pick -> FakeRadio {
            studio()
            pc("Studio-PC-2", FakePcs.STUDIO_2, rssi = -58, heardAfter = 350.milliseconds, readTakes = 300.milliseconds)
            pc("Mika's MacBook Air", FakePcs.MACBOOK, rssi = -72, heardAfter = 500.milliseconds, readTakes = 300.milliseconds)
        }
        many -> FakeRadio {
            studio()
            val more = listOf(
                "Studio-PC-2" to FakePcs.STUDIO_2,
                "Mika's MacBook Air" to FakePcs.MACBOOK,
                "Den-Linux" to FakePcs.DEN,
                "Workshop-Mini" to FakePcs.WORKSHOP,
                "Lab-ThinkPad" to FakePcs.LAB,
                "Attic-Server" to FakePcs.ATTIC,
                "Front-Desk" to FakePcs.STUDIO_REINSTALLED,
            )
            more.forEachIndexed { i, (name, key) ->
                pc(name, key, rssi = -55 - 5 * i, heardAfter = (300 + 50 * i).milliseconds, readTakes = 300.milliseconds)
            }
        }
        different_key -> FakeRadio {
            pc("Studio-PC", FakePcs.STUDIO_REINSTALLED, rssi = -52, heardAfter = 200.milliseconds, readTakes = 300.milliseconds)
            pc("Mika's MacBook Air", FakePcs.MACBOOK, rssi = -72, heardAfter = 350.milliseconds, readTakes = 300.milliseconds)
        }
        sending -> FakeRadio { studio(FakeRadio.Send.NeverFinishes) }
        failed -> FakeRadio { studio(FakeRadio.Send.Fails()) }
        key_changed -> FakeRadio { studio(FakeRadio.Send.Fails(), keyOnReconnect = FakePcs.STUDIO_REINSTALLED) }
        needs_update -> FakeRadio { studio(speaksV3 = false) }
        pair_first -> FakeRadio { studio(paired = false, takesUnpaired = false) }
        pairing_off -> FakeRadio { studio(paired = false, takesPairing = false) }
        // The PC's ACK says why it will not take the files.
        files_no_room -> FakeRadio { studio(v3Files = "too_large") }
        files_busy -> FakeRadio { studio(v3Files = "busy") }
        bt_off -> FakeRadio().apply { problem = RadioProblem.BluetoothOff }
        no_permission -> FakeRadio().apply { problem = RadioProblem.PermissionMissing }
        no_permission_settings -> FakeRadio().apply { problem = RadioProblem.PermissionRefused }
        location_off -> FakeRadio().apply { problem = RadioProblem.LocationOff }
    }

    fun lastPc(): LastPc = if (this == pick_first) FakeLastPc() else FakeLastPc(Pc("Studio-PC", FakePcs.STUDIO))

    fun timings(): ShareTimings = when (this) {
        looking -> ShareTimings(lookFor = Duration.INFINITE)
        // Finite, because the sheet speaks the window and closes a ring over it.
        countdown, secret_guess -> ShareTimings(cancelWindow = 60.seconds)
        sent -> ShareTimings(sentLinger = Duration.INFINITE)
        none -> ShareTimings(lookFor = 1.seconds)
        sending -> ShareTimings(write = Duration.INFINITE)
        else -> ShareTimings()
    }

    private fun FakeRadio.Script.studio(
        send: FakeRadio.Send = FakeRadio.Send.Works(),
        keyOnReconnect: PcKey? = null,
        v3Files: String = "queued",
        paired: Boolean = true,
        speaksV3: Boolean = true,
        takesUnpaired: Boolean = true,
        takesPairing: Boolean = true,
    ) =
        pc(
            "Studio-PC",
            FakePcs.STUDIO,
            rssi = -52,
            heardAfter = 200.milliseconds,
            readTakes = 300.milliseconds,
            send = send,
            keyOnReconnect = keyOnReconnect,
            v3Files = v3Files,
            paired = paired,
            speaksV3 = speaksV3,
            takesUnpaired = takesUnpaired,
            takesPairing = takesPairing,
        )
}

/** Three files. [fetched] is how the serving ends, or null when it never does. */
private class DemoFiles(override val problem: FileProblem?, private val fetched: Boolean?) : SharedFiles {
    override val names = listOf("Trip plan.pdf", "IMG_2041.jpg", "IMG_2042.jpg")
    override val bytes = 5_340_000L

    override suspend fun offerV3() = FileOffer(
        items = names.map { TransferItem(it, bytes / 3, null) },
        at = listOf(TransferLocation("http", "http://192.168.1.9:4000/v3/demo")),
        served = { fetched ?: awaitCancellation() },
        stop = {},
        told = {},
        arm = {},
    )
}
