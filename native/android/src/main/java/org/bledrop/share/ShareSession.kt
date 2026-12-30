package org.bledrop.share

import kotlin.coroutines.cancellation.CancellationException
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import org.bledrop.share.PcRow.Mark
import org.bledrop.share.ShareUiState.Failed.Why
import org.bledrop.urlAuthority

/**
 * A PC's INFO `device_id` (`SPEC.md` §3): 16 random bytes made once per install.
 * The identity of a PC everywhere in this package: the auto-send rule, picker rows, the last
 * target. Never a name, never a BLE address. It is not secret and proves nothing: a PAIRED
 * session authenticates the PC, and an ANON one trusts nothing.
 */
class PcKey private constructor(private val bytes: ByteArray) {
    /** The first 8 lowercase hex digits: what the sheet shows beside the name. */
    val fingerprint: String get() = toHex().take(8)

    fun toHex(): String = bytes.joinToString("") { "%02x".format(it) }

    fun toBytes(): ByteArray = bytes.copyOf()

    override fun equals(other: Any?): Boolean = other is PcKey && bytes.contentEquals(other.bytes)
    override fun hashCode(): Int = bytes.contentHashCode()
    override fun toString(): String = "PcKey($fingerprint)"

    companion object {
        const val LENGTH = 16

        /** Null unless [bytes] is 16 bytes long. A P-256 key kept from before v3 is no `device_id`. */
        fun parse(bytes: ByteArray): PcKey? = if (bytes.size == LENGTH) PcKey(bytes.copyOf()) else null

        fun parseHex(hex: String): PcKey? {
            if (hex.length % 2 != 0) return null
            val bytes = hex.chunked(2).map { it.toIntOrNull(16)?.toByte() ?: return null }
            return parse(bytes.toByteArray())
        }
    }
}

/** A PC whose key the phone has read over a connection. A scan hit alone is never a Pc. */
data class Pc(val name: String, val key: PcKey)

/** One picker row. Every row has a key because every row is a [Pc]. [bars] is 1..3. */
data class PcRow(val pc: Pc, val mark: Mark?, val bars: Int) {
    enum class Mark {
        /** The last target, by key. */
        LastUsed,

        /** The last target's name under another key: a reinstall, or someone posing as it. */
        DifferentKey,
    }
}

/** What the card at the top of the sheet says is shared. */
sealed interface SharePreview {
    data class Link(val host: String, val url: String) : SharePreview
    data class Text(val text: String) : SharePreview
    data class Files(val names: List<String>, val bytes: Long) : SharePreview

    /** A secret is never shown, so this holds its length in code points and nothing else. */
    data class Secret(val chars: Int) : SharePreview

    companion object {
        fun of(shared: CharSequence?): SharePreview {
            val body = sharedBody(shared)
            return urlAuthority(body)?.let { Link(it, body) } ?: Text(body)
        }
    }
}

/**
 * The card at the top of the sheet. With [flips] set the user can still turn the text into a
 * secret or back, and [preview] follows: it is [SharePreview.Secret] exactly while the text
 * goes as a secret.
 */
data class ShareCard(val preview: SharePreview, val flips: Boolean = false)

/**
 * What one share carries, as the sharing app handed it over. Text arrives as what the sheet
 * takes it for. The user can flip it until the first write, when it can be sent both ways.
 */
sealed interface Shared {
    /** A link or short text. It goes out under the classical envelope, or a link signed to a PC that takes one. */
    class Text(val text: CharSequence?) : Shared

    /**
     * Text that opens as a secret: no screen shows it, and it goes out under the version 0x02
     * secret envelope. If that envelope refuses it the share is refused. Nothing but the
     * user's own flip sends it under the classical one.
     */
    class Secret(val text: CharSequence?) : Shared

    class Files(val files: SharedFiles) : Shared

    companion object {
        /** Text as [guessKind] takes it. */
        fun text(text: CharSequence?, flaggedSensitive: Boolean): Shared =
            if (guessKind(text, flaggedSensitive) == TextKind.Secret) Secret(text) else Text(text)
    }
}

/** The PC the last share went to. [name] is null when it was stored before names were kept. */
data class LastTarget(val key: PcKey, val name: String?)

/** Where the last target lives. */
interface LastPc {
    /** Null when nothing is stored or the stored bytes are not a key. */
    fun load(): LastTarget?
    fun save(pc: Pc)
}

/**
 * The defaults come from a real phone (Android 16) against the Linux receiver. The LE connect
 * alone took 1.29, 1.29, 1.32, 2.58, 3.85, 3.87 and over 3.9 seconds across seven tries:
 * multiples of the PC's 1.28 second advertising interval. A whole open, which is the
 * connect, service discovery and five reads, took about 2.6 seconds when the connect was fast.
 */
data class ShareTimings(
    /**
     * With no sighting heard by then, looking gives up with "No PC nearby". A sighting that
     * was heard is never given up on mid-read: looking waits for reads in flight, for at most
     * [probe] more.
     */
    val lookFor: Duration = 8.seconds,
    /**
     * One open: the connect, discovery and the key and name reads. It covers a connect that
     * lands on the fourth advertisement or later, because cutting a slow connect off and
     * starting over costs another 1.3 to 3.9 seconds and may be just as slow.
     */
    val probe: Duration = 10.seconds,
    /** The pause before a sighting whose read failed is read again. */
    val probeAgainAfter: Duration = 1.seconds,
    /** The cancel window before an auto-send. */
    val cancelWindow: Duration = 1.seconds,
    /**
     * One write: the frames of a link or text, or for a secret or a file offer the new link
     * and key exchange as well. A secret took about 3.5 seconds on a real phone, and a first
     * one to a PC on a poor link may need many times that. Past this the PC is taken for gone,
     * so "Sending" cannot stay up for minutes with nothing to tap.
     */
    val write: Duration = 60.seconds,
    /** How long "Sent" stays up before the sheet goes away. */
    val sentLinger: Duration = 1500.milliseconds,
)

/**
 * Everything the sheet can show, and nothing the phone cannot observe. [Sent] means frames
 * were written. Whether the PC's user kept the message is not knowable here.
 */
sealed interface ShareUiState {
    data object Looking : ShareUiState

    /**
     * Emitted once per window, not per tick. The view animates over [window] itself. [restarts]
     * counts the times the window began again, so a window that starts over is a new state.
     */
    data class Countdown(val pc: Pc, val window: Duration, val restarts: Int = 0) : ShareUiState

    /**
     * [rows] has the last target first, then strongest first. [chosen] is one of [rows], or
     * null until the user taps one. [stillLooking] is true while a sighting is still being read.
     */
    data class Pick(val rows: List<PcRow>, val chosen: PcKey?, val stillLooking: Boolean) : ShareUiState

    /** [preparing] is true only while files are read and sealed before they can be offered. */
    data class Sending(val pc: Pc, val preparing: Boolean = false) : ShareUiState

    /** Files only: the offer was written, and the PC has not fetched them yet. */
    data class Offered(val pc: Pc) : ShareUiState

    /** For text and a secret, the PC took it. For files, the PC fetched all of them. */
    data class Sent(val pc: Pc) : ShareUiState

    data object NoPcNearby : ShareUiState

    data class Blocked(val problem: RadioProblem) : ShareUiState

    data class Failed(val why: Why) : ShareUiState {
        sealed interface Why {
            /** Refused before the radio was touched. Retrying cannot help. */
            data class Unsendable(val reason: ShareText.Problem) : Why

            /** Files that cannot be offered as they are, or from where the phone is. */
            data class CannotOffer(val problem: FileProblem) : Why

            /** The offer reached [pc] and the files were not fetched: ignored there, another network, or cancelled. */
            data class NotFetched(val pc: Pc) : Why

            /** The scan died ([pc] is null), or the link dropped and one reconnect did not help. */
            data class CouldNotSend(val pc: Pc?) : Why

            /** The PC the sheet named answered a reconnect with another `device_id`. Nothing was written to it. */
            data class KeyChanged(val chosen: Pc, val now: PcKey) : Why

            /** [pc] speaks no v3, or answered `unsupported`: it needs a newer Sidepass. */
            data class NeedsUpdate(val pc: Pc) : Why

            /** [pc] takes messages only from paired devices now, and this phone is not paired. */
            data class PairFirst(val pc: Pc) : Why

            /** A secret to a PC this phone is not paired with goes with a pairing, and [pc] takes none now. */
            data class PairingOff(val pc: Pc) : Why

            /** [pc] answered the files offer: no room for them ([tooLarge]), or busy with others. */
            data class Refused(val pc: Pc, val tooLarge: Boolean) : Why
        }
    }
}

/**
 * One share, start to finish. Single-use: build one per share intent.
 *
 * Every field is touched only from the context [run] is called in, so there are no locks.
 * Time is only `delay` and `withTimeout`, so a test's virtual clock drives it.
 */
class ShareSession(
    private val radio: Radio,
    private val lastPc: LastPc,
    shared: Shared,
    /** Shown on the PC prompt as the sender. Characters the wire forbids are dropped. */
    from: String,
    private val timings: ShareTimings = ShareTimings(),
) {
    private val from = senderName(from)

    /** Decided before the radio is touched. A secret that cannot go out as one is refused, never sent as text. */
    private val load: Load = when (shared) {
        is Shared.Text -> Load.of(classical(shared.text, this.from), secret(shared.text, this.from))
        is Shared.Secret -> Load.of(secret(shared.text, this.from), classical(shared.text, this.from))
        is Shared.Files -> when (val problem = shared.files.problem) {
            null -> Load.Ready(Cargo.Files(shared.files), other = null)
            else -> Load.Refused(Why.CannotOffer(problem), Cargo.Files(shared.files).preview)
        }
    }
    private val _state = MutableStateFlow<ShareUiState>(
        if (load is Load.Refused) ShareUiState.Failed(load.why) else ShareUiState.Looking,
    )
    private val _card = MutableStateFlow(
        when (load) {
            is Load.Ready -> ShareCard(load.cargo.preview, flips = load.other != null)
            is Load.Refused -> ShareCard(load.preview)
        },
    )

    val state: StateFlow<ShareUiState> = _state.asStateFlow()

    val card: StateFlow<ShareCard> = _card.asStateFlow()

    // Rendezvous: a tap reaches only the phase suspended on its channel. A stale or double
    // tap finds no receiver and is dropped.
    private val sendTaps = Channel<Unit>(Channel.RENDEZVOUS)
    private val changeTaps = Channel<Unit>(Channel.RENDEZVOUS)
    private val retryTaps = Channel<Unit>(Channel.RENDEZVOUS)
    private val flips = Channel<Unit>(Channel.RENDEZVOUS)
    private val chosen = MutableStateFlow<PcKey?>(null)

    private var started = false
    private var leaving = false

    /** Frames are on the air. Only then does leaving wait: a half-written message helps nobody. */
    private var writing = false
    private var lap: Job? = null

    /** The link that read the first PC, held so a zero-tap send to it needs no second connection. */
    private var kept: PcLink? = null

    /**
     * Runs the share. Returns when the sheet should go away: after Sent has lingered, or
     * after [close]. Cancelling the caller aborts hard, and every link closes on the way out.
     * A second call throws, which is the guard against sending twice.
     */
    suspend fun run() {
        check(!started) { "a ShareSession runs once" }
        started = true
        if (leaving) return
        coroutineScope {
            lap = launch {
                val load = load as? Load.Ready ?: awaitCancellation()
                while (true) {
                    val rest = attempt(load)
                    _state.value = rest
                    if (leaving) break
                    if (rest is ShareUiState.Sent) {
                        delay(timings.sentLinger)
                        break
                    }
                    retryTaps.receive()
                }
            }
        }
    }

    /** Countdown: send now. Pick: send to the chosen row, when one is chosen. */
    fun send() {
        sendTaps.trySend(Unit)
    }

    /** Countdown only: stop the timer and show the picker. */
    fun changePc() {
        changeTaps.trySend(Unit)
    }

    /** Pick only: highlight a row. Ignored unless [key] is a row on screen. Does not send. */
    fun choose(key: PcKey) {
        val pick = _state.value as? ShareUiState.Pick ?: return
        if (pick.rows.any { it.pc.key == key }) chosen.value = key
    }

    /**
     * Sends the text as a secret, or as the link or text it otherwise is. It works while
     * [card] says it flips, which ends for good when the first write begins. During a
     * countdown the cancel window starts over, so the new kind gets all of it. Idempotent.
     */
    fun sendAsSecret(on: Boolean) {
        val load = load as? Load.Ready ?: return
        val next = load.other ?: return
        if ((load.cargo is Cargo.Secret) == on) return
        load.other = load.cargo
        load.cargo = next
        _card.value = ShareCard(next.preview, flips = true)
        flips.trySend(Unit)
    }

    /** NoPcNearby, Blocked and the retryable failures: start over from Looking. */
    fun retry() {
        retryTaps.trySend(Unit)
    }

    /**
     * The user is leaving. [run] returns at once, except while frames are being written:
     * then the write finishes and the target is remembered first. Files that were offered
     * and not fetched yet stay served. Idempotent.
     */
    fun close() {
        leaving = true
        if (!writing) lap?.cancel()
    }

    /** One lap from Looking to the state to rest on. Leaves the radio idle however it ends. */
    private suspend fun attempt(load: Load.Ready): ShareUiState {
        radio.problem()?.let { return ShareUiState.Blocked(it) }
        _state.value = ShareUiState.Looking
        chosen.value = null
        val last = lastPc.load()
        val nearby = MutableStateFlow(Nearby())
        // The catch sits outside coroutineScope: a scan that fails cancels the scope, and the
        // scope rethrows the scan's own exception only once it has unwound.
        return try {
            coroutineScope {
                val scan = launch { watch(nearby) }
                try {
                    val first = withTimeoutOrNull(timings.lookFor) {
                        nearby.map { decide(it, last) }.first { it != Decision.Wait }
                    } ?: run {
                        // Time is up, but a sighting that was heard is not given up on mid-read.
                        withTimeoutOrNull(timings.probe) {
                            nearby.first { decide(it, last) != Decision.Wait || it.unread + it.rereading == 0 }
                        }
                        decide(nearby.value, last)
                    }
                    if (nearby.value.pcs.isEmpty()) return@coroutineScope ShareUiState.NoPcNearby
                    val target =
                        if (first is Decision.AutoSend && countdown(first.pc, nearby, last)) {
                            first.pc
                        } else {
                            dropKept()
                            pick(nearby, last)
                        }
                    scan.cancelAndJoin()
                    deliver(nearby.value.pcs.getValue(target.key), load)
                } finally {
                    scan.cancel()
                }
            }
        } catch (e: RadioException) {
            radio.problem()?.let { ShareUiState.Blocked(it) } ?: ShareUiState.Failed(Why.CouldNotSend(null))
        } finally {
            dropKept()
        }
    }

    /**
     * Collects the scan and reads each new sighting, reads overlapping. A sighting counts as
     * unread from the moment it is heard, so the rule sees a possible second PC at once.
     *
     * A sighting whose read failed is read again until [ShareTimings.lookFor] has passed: a
     * first connect is often refused, and the PC is still there. A read that used its whole
     * [ShareTimings.probe] ends after that point with the default timings, so it is not read
     * again: the long budget is what lets a slow connect finish. Only the first read counts as
     * unread. If the later ones did, one stale peer would hold the rule in Wait for good.
     *
     * A scan that dies once a PC is identified is not rethrown. The PCs on screen can still be
     * sent to, unless the radio itself now has a problem to show.
     */
    private suspend fun watch(nearby: MutableStateFlow<Nearby>): Unit = coroutineScope {
        val heard = HashSet<String>()
        var rereads = true
        launch {
            delay(timings.lookFor)
            rereads = false
        }

        suspend fun read(sighting: Sighting, done: Nearby.() -> Nearby): Boolean {
            val link = open(sighting)
            if (link != null && heard.size == 1 && kept == null) kept = link else link?.close()
            nearby.update { it.done().copy(pcs = it.pcs.with(link?.pc, sighting)) }
            return link != null
        }

        try {
            radio.scan().collect { sighting ->
                if (!heard.add(sighting.id)) return@collect
                nearby.update { it.copy(unread = it.unread + 1) }
                launch {
                    var read = read(sighting) { copy(unread = unread - 1) }
                    while (!read) {
                        delay(timings.probeAgainAfter)
                        if (!rereads) break
                        nearby.update { it.copy(rereading = it.rereading + 1) }
                        read = read(sighting) { copy(rereading = rereading - 1) }
                    }
                }
            }
        } catch (e: RadioException) {
            if (nearby.value.pcs.isEmpty() || radio.problem() != null) throw e
        }
    }

    private fun Map<PcKey, Seen>.with(pc: Pc?, sighting: Sighting): Map<PcKey, Seen> {
        if (pc == null) return this
        val known = this[pc.key]
        return if (known != null && known.sighting.rssi >= sighting.rssi) this else this + (pc.key to Seen(pc, sighting))
    }

    /** Connects and reads the key, one retry inside the probe budget. Null: not read this time. */
    private suspend fun open(sighting: Sighting): PcLink? {
        // Assigned inside the timeout block so a link that opens just as the budget runs out
        // is still seen here and not leaked.
        var link: PcLink? = null
        try {
            withTimeoutOrNull(timings.probe) {
                link = try {
                    sighting.open()
                } catch (e: RadioException) {
                    sighting.open()
                }
            }
        } catch (e: RadioException) {
            return null
        } catch (e: CancellationException) {
            link?.close()
            throw e
        }
        return link
    }

    private fun dropKept() {
        kept?.close()
        kept = null
    }

    /**
     * The cancel window. True: send to [pc]. False: show the picker. It holds exactly as long
     * as [decide] keeps answering AutoSend for [pc], so the rule is not restated here. A flip
     * of what is sent starts the window over.
     */
    private suspend fun countdown(pc: Pc, nearby: StateFlow<Nearby>, last: LastTarget?): Boolean = coroutineScope {
        val changed = async { nearby.first { decide(it, last) != Decision.AutoSend(pc) } }
        try {
            var restarts = 0
            var ends: Window
            do {
                _state.value = ShareUiState.Countdown(pc, timings.cancelWindow, restarts++)
                ends = withTimeoutOrNull(timings.cancelWindow) {
                    select {
                        sendTaps.onReceive { Window.Send }
                        changeTaps.onReceive { Window.Pick }
                        changed.onAwait { Window.Pick }
                        flips.onReceive { Window.Again }
                    }
                } ?: Window.Send
            } while (ends == Window.Again)
            ends == Window.Send
        } finally {
            changed.cancel()
        }
    }

    /** The picker. Rows keep arriving while it is up. Returns the PC the user sent to. */
    private suspend fun pick(nearby: StateFlow<Nearby>, last: LastTarget?): Pc = coroutineScope {
        fun picker(around: Nearby, tapped: PcKey?): ShareUiState.Pick {
            val ask = ask(around, last)
            val key = (tapped ?: ask.suggested)?.takeIf { k -> ask.rows.any { it.pc.key == k } }
            return ShareUiState.Pick(ask.rows, key, stillLooking = around.unread > 0)
        }
        _state.value = picker(nearby.value, chosen.value)
        val paint = launch { combine(nearby, chosen, ::picker).collect { _state.value = it } }
        try {
            sentTo()
        } finally {
            paint.cancel()
        }
    }

    private suspend fun sentTo(): Pc {
        while (true) {
            sendTaps.receive()
            val pick = _state.value as? ShareUiState.Pick ?: continue
            pick.rows.firstOrNull { it.pc.key == pick.chosen }?.let { return it.pc }
        }
    }

    /**
     * False when [write] took longer than [ShareTimings.write]. Such a write is not tried
     * again: its frames may have arrived all the same, and a second try would show twice on the PC.
     */
    private suspend fun onAir(write: suspend () -> Unit): Boolean = withTimeoutOrNull(timings.write) { write() } != null

    /**
     * Writes the message and remembers the target, which happens nowhere else. A link
     * encrypts to the key it read at open, and a reconnect is compared to the key on screen
     * before anything is written, so the key shown is the key encrypted to.
     */
    private suspend fun deliver(seen: Seen, load: Load.Ready): ShareUiState {
        val pc = seen.pc
        // Taken once, and the flip ends here: every frame and every retry carries this one cargo.
        val cargo = load.cargo
        load.other = null
        _card.value = ShareCard(cargo.preview)
        _state.value = ShareUiState.Sending(pc)
        var link = kept
        kept = null
        // Sealed for this one delivery. A later try seals again: its one-time key may then
        // go to another PC, and must not be the one this PC was told.
        var offer: FileOffer? = null
        try {
            repeat(2) {
                val open = link ?: open(seen.sighting).also { link = it } ?: return@repeat
                if (open.pc.key != pc.key) return ShareUiState.Failed(Why.KeyChanged(pc, open.pc.key))
                // v3 only (`SPEC.md`): PAIRED to a paired PC, else ANON when its INFO takes
                // unpaired devices. A secret never goes ANON: unpaired, it goes with a pairing (§5.4).
                if (!open.speaksV3) return ShareUiState.Failed(Why.NeedsUpdate(pc))
                if (!open.paired) {
                    if (cargo is Cargo.Secret && !open.takesPairing) return ShareUiState.Failed(Why.PairingOff(pc))
                    if (cargo !is Cargo.Secret && !open.takesUnpaired) return ShareUiState.Failed(Why.PairFirst(pc))
                }
                try {
                    when (cargo) {
                        is Cargo.Text -> {
                            writing = true
                            if (!onAir { open.send(cargo.text) }) return ShareUiState.Failed(Why.CouldNotSend(pc))
                            lastPc.save(pc)
                            return ShareUiState.Sent(pc)
                        }
                        is Cargo.Secret -> {
                            writing = true
                            if (!open.paired) {
                                // Never paired again on its own: a second pairing would ask the
                                // PC's user again, with a new code. Retry is the user's. No onAir
                                // limit: the user types the code.
                                val sent =
                                    try {
                                        open.pairAndSend(cargo.secret) { leaving }
                                    } catch (e: CancellationException) {
                                        throw e
                                    } catch (e: CodeCancelledException) {
                                        // Cancel on the code is the user leaving.
                                        leaving = true
                                        return ShareUiState.Failed(Why.CouldNotSend(pc))
                                    } catch (e: Exception) {
                                        return ShareUiState.Failed(Why.CouldNotSend(pc))
                                    }
                                if (!sent) return ShareUiState.Failed(Why.CouldNotSend(pc))
                                lastPc.save(pc)
                                return ShareUiState.Sent(pc)
                            }
                            if (!onAir { open.secret(cargo.secret) }) return ShareUiState.Failed(Why.CouldNotSend(pc))
                            lastPc.save(pc)
                            return ShareUiState.Sent(pc)
                        }
                        is Cargo.Files -> {
                            // One session, no signature, no sealed copy (SPEC.md §8).
                            val ready = offer ?: cargo.files.offerV3().also { offer = it }
                            writing = true
                            var queued = false
                            val done =
                                try {
                                    onAir { queued = open.offerV3(ready, from) }
                                } catch (e: Exception) {
                                    // Not this offer again: a retry makes another, under a key of its own.
                                    ready.close()
                                    offer = null
                                    throw e
                                }
                            writing = false
                            if (!done) return ShareUiState.Failed(Why.CouldNotSend(pc))
                            if (!queued) return ShareUiState.Failed(Why.NeedsUpdate(pc))
                            lastPc.save(pc)
                            ready.offeredTo(pc)
                            _state.value = ShareUiState.Offered(pc)
                            // The offer is with the PC's user now. Leaving must not take the files away.
                            if (leaving) {
                                offer = null
                                return ShareUiState.Offered(pc)
                            }
                            val fetched = try {
                                ready.fetched()
                            } catch (e: CancellationException) {
                                if (leaving) offer = null
                                throw e
                            }
                            return if (fetched) ShareUiState.Sent(pc) else ShareUiState.Failed(Why.NotFetched(pc))
                        }
                    }
                } catch (e: FilesException) {
                    return ShareUiState.Failed(Why.CannotOffer(e.problem))
                } catch (e: KeyChangedException) {
                    return ShareUiState.Failed(Why.KeyChanged(pc, e.now))
                } catch (e: PcRefusedException) {
                    return ShareUiState.Failed(Why.Refused(pc, e.tooLarge))
                } catch (e: MaybeSentException) {
                    // The PC may have it already: sending it again could deliver it twice.
                    return ShareUiState.Failed(Why.CouldNotSend(pc))
                } catch (e: RadioException) {
                    writing = false
                    open.close()
                    link = null
                    // The user left during the write that just failed. Nothing goes out behind their back.
                    if (leaving) return ShareUiState.Failed(Why.CouldNotSend(pc))
                }
            }
            return ShareUiState.Failed(Why.CouldNotSend(pc))
        } finally {
            writing = false
            link?.close()
            offer?.close()
        }
    }
}

/**
 * One thing a link can write. Text and a secret are different types all the way down to
 * [PcLink], so a secret has no path to the classical write. [preview] is drawn from the cargo
 * itself, so the card cannot say one kind while another goes out.
 */
private sealed interface Cargo {
    val preview: SharePreview

    class Text(val text: ShareText) : Cargo {
        override val preview get() = SharePreview.of(text.body)
    }

    class Secret(val secret: ShareSecret) : Cargo {
        override val preview get() = SharePreview.Secret(secretChars(secret.body))
    }

    class Files(val files: SharedFiles) : Cargo {
        override val preview get() = SharePreview.Files(files.names, files.bytes)
    }
}

/** What a session holds, parsed once. */
private sealed interface Load {
    class Refused(val why: Why, val preview: SharePreview) : Load

    /**
     * [cargo] is what goes out. [other] is the same text in its other envelope while the user
     * may still flip to it, and null for files, for text only one envelope takes, and from
     * the first write on.
     */
    class Ready(var cargo: Cargo, var other: Cargo?) : Load

    companion object {
        /** A share that opens as [first]. When [first] is refused the share is, whatever [second] would take. */
        fun of(first: Load, second: Load): Load =
            if (first is Ready) Ready(first.cargo, (second as? Ready)?.cargo) else first
    }
}

private fun classical(text: CharSequence?, from: String): Load = when (val parsed = ShareText.parse(text, from)) {
    is ShareText.Parsed.Ok -> Load.Ready(Cargo.Text(parsed.text), other = null)
    is ShareText.Parsed.Bad -> Load.Refused(Why.Unsendable(parsed.problem), SharePreview.of(text))
}

private fun secret(text: CharSequence?, from: String): Load = when (val parsed = ShareSecret.parse(text, from)) {
    is ShareSecret.Parsed.Ok -> Load.Ready(Cargo.Secret(parsed.secret), other = null)
    is ShareSecret.Parsed.Bad -> Load.Refused(Why.Unsendable(parsed.problem), SharePreview.Secret(secretChars(text)))
}

private enum class Window { Send, Pick, Again }

/** What the phone knows is around right now. */
internal data class Nearby(
    /** Sightings not yet read. Each one might be a second PC. */
    val unread: Int = 0,
    /** Identified PCs by key, in arrival order. Two addresses with one key are one PC. */
    val pcs: Map<PcKey, Seen> = emptyMap(),
    /** Second and later reads in flight. The rule ignores them. Giving up waits for them. */
    val rereading: Int = 0,
)

internal data class Seen(val pc: Pc, val sighting: Sighting)

internal sealed interface Decision {
    data object Wait : Decision
    data class AutoSend(val pc: Pc) : Decision
    data class Ask(val rows: List<PcRow>, val suggested: PcKey?) : Decision
}

/**
 * The product rule. Stricter than linux `plan()`: a PC that is not the last target is never
 * sent to without a tap. Only the key decides. The stored name never does.
 *
 *   nothing identified                              -> Wait
 *   one PC, it is the last target, nothing unread   -> AutoSend
 *   one PC, it is the last target, something unread -> Wait
 *   otherwise                                       -> Ask
 *
 * Two or more PCs in range always ask, with the last target as the chosen row.
 *
 * The third row exists because stale peers often answer the scan. Asking at once would put
 * up the picker for good whenever a ghost is heard before the target is read. Waiting costs
 * at most one probe budget, and during a countdown the same row ends the auto-send.
 */
internal fun decide(nearby: Nearby, last: LastTarget?): Decision {
    val only = nearby.pcs.values.singleOrNull()
    return when {
        nearby.pcs.isEmpty() -> Decision.Wait
        only != null && only.pc.key == last?.key ->
            if (nearby.unread == 0) Decision.AutoSend(only.pc) else Decision.Wait
        else -> ask(nearby, last)
    }
}

/**
 * The picker's rows and default. A row is pre-chosen only when it is the last target, or when
 * it is the lone row and no last target is stored. With a last target stored, any other PC
 * costs a deliberate tap on its row, so a PC posing under the familiar name is one tap further
 * away than the real one ever was.
 */
internal fun ask(nearby: Nearby, last: LastTarget?): Decision.Ask {
    val rows = nearby.pcs.values
        .sortedWith(compareByDescending<Seen> { it.pc.key == last?.key }.thenByDescending { it.sighting.rssi })
        .map { PcRow(it.pc, mark(it.pc, last), signalBars(it.sighting.rssi)) }
    val suggested = rows.firstOrNull { it.mark == Mark.LastUsed } ?: rows.singleOrNull().takeIf { last == null }
    return Decision.Ask(rows, suggested?.pc?.key)
}

private fun mark(pc: Pc, last: LastTarget?): Mark? = when {
    pc.key == last?.key -> Mark.LastUsed
    last?.name != null && pc.name == last.name -> Mark.DifferentKey
    else -> null
}

internal fun signalBars(rssi: Int): Int = when {
    rssi >= -60 -> 3
    rssi >= -75 -> 2
    else -> 1
}
