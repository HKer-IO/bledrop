package org.bledrop.app

import kotlin.time.Duration
import org.bledrop.share.FileProblem
import org.bledrop.share.Pc
import org.bledrop.share.PcKey
import org.bledrop.share.PcRow
import org.bledrop.share.RadioProblem
import org.bledrop.share.ShareCard
import org.bledrop.share.SharePreview
import org.bledrop.share.ShareText
import org.bledrop.share.ShareUiState
import org.bledrop.share.ShareUiState.Failed.Why
import org.bledrop.share.UNNAMED_PC

/** Every word and button of one sheet. The Activity only binds it to Views. */
data class Screen(
    val header: Header? = null,
    val title: String? = null,
    /**
     * What a screen reader hears where the words on screen do not say it: the title together
     * with what only the drawing shows, or the name of a screen that has no title.
     */
    val spoken: String? = null,
    val keyLine: Key? = null,
    val link: Link? = null,
    val body: String? = null,
    val facts: List<Fact> = emptyList(),
    val rows: List<Row> = emptyList(),
    val moreComing: String? = null,
    val rowsNote: String? = null,
    val secondary: Button? = null,
    val primary: Button? = null,
    val footnote: String? = null,
    val haptic: Haptic? = null,
    /** Nothing is left to do here, so a tap anywhere closes the sheet. */
    val tapCloses: Boolean = false,
) {
    /** [lock] is the switch between a secret and plain text, or null when the share cannot change. */
    data class Header(val kind: Kind, val title: String, val detail: String, val lock: Lock? = null) {
        enum class Kind { Link, Text, Files, Secret }
    }

    data class Lock(val on: Boolean, val spoken: String)

    sealed interface Link {
        data object Looking : Link

        /** [restarts] differs when the window began again, so the ring is drawn from the start. */
        data class Countdown(val pc: Face, val window: Duration, val restarts: Int = 0) : Link
        data class Sending(val pc: Face) : Link

        data class Waiting(val pc: Face) : Link
        data class Sent(val pc: Face) : Link

        /** Drawn in the warning colour, so the PC's own colour is not carried. */
        data class Failed(val initial: String) : Link
    }

    /** [hue] is in degrees. */
    data class Face(val initial: String, val hue: Int)

    /** A key as printed, and [spoken] letter by letter for a screen reader, which would say the hex as a word. */
    data class Key(val shown: String, val spoken: String)

    data class Fact(val label: String, val value: String)

    data class Row(
        val key: PcKey,
        val face: Face,
        val name: String,
        val keyLine: String,
        val warning: String?,
        val chosen: Boolean,
        /** The whole row for a screen reader: name, key letter by letter, signal, mark. */
        val spoken: String,
    )

    data class Button(val label: String, val tap: Tap, val enabled: Boolean = true)

    enum class Tap { Send, ChangePc, Retry, Fix, Close }
}

enum class Haptic { Tap, Confirm, Reject }

/**
 * With [reader] set, a screen reader explores by touch: Sent then keeps its Done button and
 * waits for it, because a sheet that closes itself would close mid-sentence.
 */
fun present(words: Words, state: ShareUiState, card: ShareCard, reader: Boolean = false): Screen {
    val preview = card.preview
    val close = Screen.Button(words.text(R.string.close), Screen.Tap.Close)
    val screen = when (state) {
        ShareUiState.Looking -> Screen(
            title = words.text(R.string.looking_title),
            secondary = Screen.Button(words.text(R.string.cancel), Screen.Tap.Close),
        )
        is ShareUiState.Countdown -> {
            val pc = shownName(words, state.pc.name)
            val seconds = state.window.inWholeSeconds.coerceAtLeast(1)
            Screen(
                title = words.text(R.string.sending_to, pc),
                spoken = words.count(R.plurals.countdown_spoken, seconds, pc, seconds),
                keyLine = key(words, state.pc.key),
                secondary = Screen.Button(words.text(R.string.change_pc), Screen.Tap.ChangePc),
                primary = Screen.Button(words.text(R.string.send_now), Screen.Tap.Send),
                footnote = words.text(R.string.asks_first, pc),
            )
        }
        is ShareUiState.Pick -> Screen(
            spoken = words.text(R.string.choose_pc),
            rows = state.rows.map {
                val fingerprint = it.pc.key.fingerprint
                val name = shownName(words, it.pc.name)
                Screen.Row(
                    key = it.pc.key,
                    face = face(it.pc),
                    name = name,
                    keyLine = if (it.mark == PcRow.Mark.LastUsed) words.text(R.string.key_last_used, fingerprint) else fingerprint,
                    warning = words.text(R.string.different_key).takeIf { _ -> it.mark == PcRow.Mark.DifferentKey },
                    chosen = it.pc.key == state.chosen,
                    spoken = words.text(
                        when (it.mark) {
                            PcRow.Mark.LastUsed -> R.string.row_spoken_last_used
                            PcRow.Mark.DifferentKey -> R.string.row_spoken_different_key
                            null -> R.string.row_spoken
                        },
                        name,
                        key(words, it.pc.key).spoken,
                        words.text(signal(it.bars)),
                    ),
                )
            },
            moreComing = words.text(R.string.looking_for_more).takeIf { state.stillLooking },
            rowsNote = words.text(R.string.keys_note).takeIf { keysNeedChecking(state.rows) },
            primary = state.rows.firstOrNull { it.pc.key == state.chosen }
                ?.let { Screen.Button(words.text(R.string.send_to, shownName(words, it.pc.name)), Screen.Tap.Send) }
                ?: Screen.Button(words.text(R.string.choose_pc), Screen.Tap.Send, enabled = false),
            footnote = words.text(R.string.pc_missing),
        )
        is ShareUiState.Sending -> {
            val pc = shownName(words, state.pc.name)
            Screen(
                title = words.text(R.string.sending_to, pc),
                keyLine = key(words, state.pc.key),
                body = words.text(R.string.preparing_body, pc).takeIf { state.preparing && preview is SharePreview.Files },
                footnote = words.text(R.string.asks_first, pc),
            )
        }
        is ShareUiState.Offered -> {
            val pc = shownName(words, state.pc.name)
            Screen(
                title = words.text(R.string.accept_on, pc),
                keyLine = key(words, state.pc.key),
                body = words.text(R.string.offered_body, pc),
                secondary = close,
                footnote = words.text(R.string.offered_footnote),
            )
        }
        is ShareUiState.Sent -> {
            val pc = shownName(words, state.pc.name)
            Screen(
                title = words.text(R.string.sent_to, pc),
                keyLine = key(words, state.pc.key),
                body = when (preview) {
                    is SharePreview.Files -> words.text(R.string.fetched_them, pc)
                    is SharePreview.Link, is SharePreview.Text, is SharePreview.Secret -> words.text(R.string.asks_first, pc)
                },
                primary = Screen.Button(words.text(R.string.done), Screen.Tap.Close).takeIf { reader },
                haptic = Haptic.Confirm,
                tapCloses = !reader,
            )
        }
        ShareUiState.NoPcNearby -> Screen(
            title = words.text(R.string.no_pc_title),
            body = words.text(R.string.no_pc_body),
            secondary = close,
            primary = Screen.Button(words.text(R.string.look_again), Screen.Tap.Retry),
        )
        is ShareUiState.Blocked -> when (state.problem) {
            RadioProblem.BluetoothOff -> Screen(
                title = words.text(R.string.bluetooth_off_title),
                body = words.text(R.string.bluetooth_off_body),
                secondary = close,
                primary = Screen.Button(words.text(R.string.turn_on), Screen.Tap.Fix),
            )
            RadioProblem.PermissionMissing -> Screen(
                title = words.text(R.string.permission_title),
                body = words.text(R.string.permission_body),
                secondary = close,
                primary = Screen.Button(words.text(R.string.allow), Screen.Tap.Fix),
            )
            RadioProblem.PermissionRefused -> Screen(
                title = words.text(R.string.permission_title),
                body = words.text(R.string.permission_refused_body),
                secondary = close,
                primary = Screen.Button(words.text(R.string.open_settings), Screen.Tap.Fix),
            )
            RadioProblem.LocationOff -> Screen(
                title = words.text(R.string.location_off_title),
                body = words.text(R.string.location_off_body),
                secondary = close,
                primary = Screen.Button(words.text(R.string.open_settings), Screen.Tap.Fix),
            )
        }
        is ShareUiState.Failed -> failed(words, state.why, preview is SharePreview.Secret).copy(haptic = Haptic.Reject)
    }
    return screen.copy(header = header(words, card), link = link(state))
}

private fun link(state: ShareUiState): Screen.Link? = when (state) {
    ShareUiState.Looking -> Screen.Link.Looking
    is ShareUiState.Countdown -> Screen.Link.Countdown(face(state.pc), state.window, state.restarts)
    is ShareUiState.Sending -> Screen.Link.Sending(face(state.pc))
    is ShareUiState.Offered -> Screen.Link.Waiting(face(state.pc))
    is ShareUiState.Sent -> Screen.Link.Sent(face(state.pc))
    is ShareUiState.Failed -> when (val why = state.why) {
        is Why.NotFetched -> why.pc
        is Why.CouldNotSend -> why.pc
        is Why.KeyChanged -> why.chosen
        is Why.NeedsUpdate -> why.pc
        is Why.PairFirst -> why.pc
        is Why.PairingOff -> why.pc
        is Why.Refused -> why.pc
        is Why.Unsendable, is Why.CannotOffer -> null
    }?.let { Screen.Link.Failed(initial(it.name)) }
    is ShareUiState.Pick, ShareUiState.NoPcNearby, is ShareUiState.Blocked -> null
}

fun face(pc: Pc) = Screen.Face(initial(pc.name), hue(pc.key.fingerprint))

/**
 * The hue of a PC, in degrees, from the 8 hex of its key. The same key gives the same colour
 * wherever the PC is drawn, and a PC that shows a known name under another key looks different.
 */
fun hue(fingerprint: String): Int = fingerprint.take(4).toInt(16) % 360

private fun initial(name: String): String {
    val trimmed = name.trim()
    if (trimmed.isEmpty()) return ""
    return trimmed.substring(0, trimmed.offsetByCodePoints(0, 1)).uppercase()
}

/**
 * A PC that sent no name the sheet may show is called [UNNAMED_PC] by the session, which
 * stores and compares that name. It is put into the user's language only where it is shown.
 */
fun shownName(words: Words, name: String): String = if (name == UNNAMED_PC) words.text(R.string.unnamed_pc) else name

/** [secret]: what was shared is a secret, and a share refused as it is says so. Otherwise it is called text. */
private fun failed(words: Words, why: Why, secret: Boolean): Screen {
    val close = Screen.Button(words.text(R.string.close), Screen.Tap.Close)
    val tryAgain = Screen.Button(words.text(R.string.try_again), Screen.Tap.Retry)
    fun notice(title: Int, body: Int) = Screen(title = words.text(title), body = words.text(body), primary = close)
    return when (why) {
        is Why.Unsendable -> when (why.reason) {
            ShareText.Problem.Empty ->
                notice(R.string.nothing_to_send, if (secret) R.string.no_secret_shared else R.string.no_text_shared)
            ShareText.Problem.TooLong ->
                notice(R.string.too_long_title, if (secret) R.string.secret_too_long else R.string.text_too_long)
            ShareText.Problem.ForbiddenCharacter ->
                notice(if (secret) R.string.cant_send_secret else R.string.cant_send_text, R.string.control_characters)
        }
        is Why.CannotOffer -> when (why.problem) {
            FileProblem.Empty -> notice(R.string.nothing_to_send, R.string.no_files_shared)
            FileProblem.NoSpace -> notice(R.string.no_space_title, R.string.no_space_body)
            FileProblem.TooMany -> notice(R.string.too_many_title, R.string.too_many_body)
            FileProblem.Unreadable -> notice(R.string.unreadable_title, R.string.unreadable_body)
            FileProblem.Cancelled -> notice(R.string.cancelled_title, R.string.nothing_was_sent)
            FileProblem.NoWifi -> Screen(
                title = words.text(R.string.wifi_needed_title),
                body = words.text(R.string.wifi_needed_body),
                secondary = close,
                primary = tryAgain,
            )
        }
        is Why.NotFetched -> Screen(
            title = words.text(R.string.not_taken_title, shownName(words, why.pc.name)),
            keyLine = key(words, why.pc.key),
            body = words.text(R.string.not_taken_body),
            secondary = close,
            primary = tryAgain,
        )
        is Why.CouldNotSend -> when (val pc = why.pc) {
            null -> Screen(
                title = words.text(R.string.cant_look_title),
                body = words.text(R.string.cant_look_body),
                secondary = close,
                primary = tryAgain,
            )
            else -> Screen(
                title = words.text(R.string.couldnt_send_to, shownName(words, pc.name)),
                keyLine = key(words, pc.key),
                body = words.text(R.string.dropped_body),
                secondary = close,
                primary = tryAgain,
            )
        }
        is Why.KeyChanged -> Screen(
            title = words.text(R.string.new_key_title, shownName(words, why.chosen.name)),
            body = words.text(R.string.new_key_body),
            facts = listOf(
                Screen.Fact(words.text(R.string.key_expected), why.chosen.key.fingerprint),
                Screen.Fact(words.text(R.string.key_now), why.now.fingerprint),
            ),
            secondary = close,
            primary = Screen.Button(words.text(R.string.look_again), Screen.Tap.Retry),
        )
        // A PC with no v3, or one that takes no files (SPEC.md §8.1).
        is Why.NeedsUpdate -> Screen(
            title = words.text(R.string.cant_send_to, shownName(words, why.pc.name)),
            keyLine = key(words, why.pc.key),
            body = words.text(R.string.needs_update_body),
            primary = close,
        )
        is Why.PairFirst -> Screen(
            title = words.text(R.string.cant_send_to, shownName(words, why.pc.name)),
            keyLine = key(words, why.pc.key),
            body = words.text(R.string.pair_first_body),
            primary = close,
        )
        is Why.PairingOff -> Screen(
            title = words.text(R.string.cant_send_to, shownName(words, why.pc.name)),
            keyLine = key(words, why.pc.key),
            body = words.text(R.string.pairing_off_body),
            secondary = close,
            primary = tryAgain,
        )
        is Why.Refused -> Screen(
            title = words.text(if (why.tooLarge) R.string.refused_room_title else R.string.refused_busy_title, shownName(words, why.pc.name)),
            keyLine = key(words, why.pc.key),
            body = words.text(if (why.tooLarge) R.string.refused_room_body else R.string.refused_busy_body),
            secondary = close,
            primary = tryAgain,
        )
    }
}

/**
 * Whether a tap on the header opens what is shared for editing. Never files, and never once
 * frames may be on the air: an edit then would send a second message beside the first.
 */
fun canEdit(state: ShareUiState, preview: SharePreview): Boolean = preview !is SharePreview.Files && when (state) {
    ShareUiState.Looking, is ShareUiState.Countdown, is ShareUiState.Pick, ShareUiState.NoPcNearby,
    is ShareUiState.Blocked, is ShareUiState.Failed -> true
    is ShareUiState.Sending, is ShareUiState.Offered, is ShareUiState.Sent -> false
}

private fun header(words: Words, card: ShareCard): Screen.Header? {
    val secret = card.preview is SharePreview.Secret
    val lock = Screen.Lock(secret, words.text(if (secret) R.string.lock_on else R.string.lock_off)).takeIf { card.flips }
    return header(words, card.preview)?.copy(lock = lock)
}

private fun header(words: Words, preview: SharePreview): Screen.Header? = when (preview) {
    is SharePreview.Link -> Screen.Header(Screen.Header.Kind.Link, preview.host, preview.url)
    is SharePreview.Text ->
        preview.text.takeIf { it.isNotEmpty() }
            ?.let { Screen.Header(Screen.Header.Kind.Text, words.text(R.string.header_text), it) }
    is SharePreview.Files -> preview.names.takeIf { it.isNotEmpty() }?.let { names ->
        val count = if (preview.bytes > 0) {
            words.count(R.plurals.files_count_size, names.size, names.size, bytes(preview.bytes))
        } else {
            words.count(R.plurals.files_count, names.size, names.size)
        }
        Screen.Header(
            Screen.Header.Kind.Files,
            if (names.size == 1) names[0] else count,
            if (names.size == 1) count else names.joinToString(", "),
        )
    }
    is SharePreview.Secret -> preview.chars.takeIf { it > 0 }?.let {
        Screen.Header(Screen.Header.Kind.Secret, words.text(R.string.header_secret), words.count(R.plurals.secret_hidden, it, it))
    }
}

internal fun key(words: Words, key: PcKey) = Screen.Key(
    words.text(R.string.key_line, key.fingerprint),
    words.text(R.string.key_line, key.fingerprint.toList().joinToString(" ")),
)

private fun keysNeedChecking(rows: List<PcRow>): Boolean =
    rows.any { it.mark == PcRow.Mark.DifferentKey } || rows.map { it.pc.name }.let { it.toSet().size < it.size }

private fun signal(bars: Int) = when (bars) {
    3 -> R.string.signal_strong
    2 -> R.string.signal_fair
    else -> R.string.signal_weak
}

/** What a tap on Paste does with what was copied. */
sealed interface Paste {
    /** [sensitive]: the app it was copied from flagged it. Not a data class, so what was copied never prints. */
    class Copied(val text: String, val sensitive: Boolean) : Paste

    /** Nothing to send. The home offers a field to type it instead. */
    data object Empty : Paste
}

fun paste(copied: CharSequence?, sensitive: Boolean): Paste =
    if (copied.isNullOrBlank()) Paste.Empty else Paste.Copied(copied.take(PASTE_MOST).toString().dropLastWhile { it.isHighSurrogate() }, sensitive)

/**
 * Far past what any envelope takes, so the sheet still says "too long", and far under what
 * one activity can hand another, so a copied book does not crash the hand-over.
 */
const val PASTE_MOST = 20_000
