package org.bledrop.app

import org.bledrop.Message
import org.bledrop.Payload
import org.bledrop.Reach
import org.bledrop.isOpenableUrl
import org.bledrop.opensOnlyWhenTrusted
import org.bledrop.trustedOpen
import org.bledrop.urlAuthority

/** The first gate that keeps this phone from receiving, in this order. */
enum class ReceiveMode { Off, NeedsPermission, NeedsNotifications, On }

/**
 * Receiving is wanted while the home screen is in front or the background switch is on.
 * It never runs without a way to prompt: a sender would report as sent what nobody sees.
 */
fun receiveMode(background: Boolean, inFront: Boolean, permitted: Boolean, canNotify: Boolean): ReceiveMode = when {
    !background && !inFront -> ReceiveMode.Off
    !permitted -> ReceiveMode.NeedsPermission
    !canNotify -> ReceiveMode.NeedsNotifications
    else -> ReceiveMode.On
}

sealed interface ReceivePanel {
    /** [identity] is null until this phone's key is known. */
    data class Receiving(val identity: Identity?) : ReceivePanel

    data class NotReceiving(val reason: String?, val fix: String?) : ReceivePanel

    /** [spoken] has the key letter by letter, because a screen reader would say the hex as a word. */
    data class Identity(val shown: String, val spoken: String)
}

fun presentReceive(words: Words, mode: ReceiveMode, name: String?, key: String?): ReceivePanel = when (mode) {
    ReceiveMode.On -> ReceivePanel.Receiving(
        if (name != null && key != null) {
            ReceivePanel.Identity(
                words.text(R.string.receive_identity, name, key),
                words.text(R.string.receive_identity, name, key.toList().joinToString(" ")),
            )
        } else {
            null
        },
    )
    ReceiveMode.Off -> ReceivePanel.NotReceiving(reason = null, fix = null)
    ReceiveMode.NeedsPermission -> ReceivePanel.NotReceiving(
        reason = words.text(R.string.receive_needs_permission),
        fix = words.text(R.string.allow),
    )
    ReceiveMode.NeedsNotifications -> ReceivePanel.NotReceiving(
        reason = words.text(R.string.receive_needs_notifications),
        fix = words.text(R.string.allow),
    )
}

/** What arrived, as far as the prompt needs to know. */
sealed interface Arrival {
    val from: String

    /** [paired]: from a paired sender, whose text the prompt titles as such. */
    data class Text(override val from: String, val body: String, val paired: Boolean = false) : Arrival
    /**
     * [senderKey] is set only for a link signed by a pinned sender key (`SPEC.md` §7.2). An
     * unpinned or changed key leaves it null: such a link is no more than an unsigned one.
     * [reach] is set for a trusted link that opens only because its sender is trusted.
     */
    data class Link(
        override val from: String,
        val url: String,
        val authority: String,
        val senderKey: String? = null,
        val reach: Reach? = null,
    ) : Arrival
    data class Secret(
        override val from: String,
        val length: Int,
        /** Null for an ANON secret: no pair vouches for the sender. */
        val senderKey: String?,
    ) : Arrival

    /** An offer to fetch files or a secret. Nothing is fetched before the user accepts. */
    data class Transfer(
        override val from: String,
        val items: List<Item>,
        val source: Source,
        /** Null for files from a device that is not paired: nothing vouches for the sender. */
        val senderKey: String?,
    ) : Arrival {
        data class Item(val name: String, val size: Long)

        /** Where the bulk would come from. Only a fetch this phone can make safely can be accepted. */
        sealed interface Source {
            data class LocalNetwork(val url: String) : Source

            /** A v3 offer with no URL this phone can fetch, but its own CoC (`SPEC.md` §8.6). */
            data object Bluetooth : Source

            /** No HTTP location, or one this phone refuses, such as a loopback address. */
            data object Unusable : Source
        }
    }
}

/** Only a web link opens. Anything else that parses as a URL is text to copy. */
fun opensInBrowser(url: String): Boolean =
    url.startsWith("https://", ignoreCase = true) || url.startsWith("http://", ignoreCase = true)

/**
 * A link or text as the prompt takes it. [trustedKey] is the key of a signed link, and only
 * when that key is pinned: anything else passes null, so it looks exactly as an unsigned link.
 */
/** How a paired sender is shown: the first 8 hex of its `device_id`, as its own panel shows it. */
fun shownId(deviceId: ByteArray): String = deviceId.take(4).joinToString("") { "%02x".format(it) }

fun linkOrText(message: Message, trustedKey: ByteArray?): Arrival {
    val body = message.payload.body
    val authority = urlAuthority(body).takeIf { message.payload is Payload.Url && opensInBrowser(body) }
        ?: return Arrival.Text(message.from, body, paired = trustedKey != null)
    if (trustedKey == null) return Arrival.Link(message.from, body, authority)
    return Arrival.Link(
        message.from,
        body,
        authority,
        senderKey = shownId(trustedKey),
        reach = if (opensOnlyWhenTrusted(body)) trustedOpen(body) else null,
    )
}

/** Every word and button of one incoming prompt. Ignore is always offered and is what no answer means. */
data class Prompt(
    val title: String,
    val lines: List<String>,
    val canCopy: Boolean,
    val canOpen: Boolean,
    /** A transfer the user may accept: accepting fetches it. */
    val canAccept: Boolean = false,
    /**
     * The link opens only because its sender is trusted (`SPEC.md` §7.2): Open takes its own
     * button, and a tap on the prompt's body copies it instead (§7).
     */
    val openExplicit: Boolean = false,
)

const val PREVIEW_CHARS = 240

/** A sender's name as every string that names a sender takes it: what it sent, made visible, in quotation marks. */
fun quoted(from: String): String = "\"${visible(from)}\""

fun presentPrompt(words: Words, arrival: Arrival): Prompt {
    val from = quoted(arrival.from)
    return when (arrival) {
        is Arrival.Text -> Prompt(
            words.text(if (arrival.paired) R.string.prompt_text_title_trusted else R.string.prompt_text_title, from),
            preview(words, arrival.body),
            canCopy = true,
            canOpen = false,
        )
        // In the order of the desktops' prompt: site, why it differs, sender key, the link.
        is Arrival.Link -> Prompt(
            words.text(if (arrival.senderKey != null) R.string.prompt_link_title_trusted else R.string.prompt_link_title, from),
            buildList {
                add(visible(arrival.authority))
                if (arrival.reach?.plainHttp == true) add(words.text(R.string.link_not_encrypted))
                if (arrival.reach?.local == true) add(words.text(R.string.link_local_network))
                arrival.senderKey?.let { add(words.text(R.string.sender_key, it)) }
                addAll(preview(words, arrival.url))
            },
            canCopy = true,
            // Open only where the standard allowlist lets it, or the trusted one for a pinned sender (§5.3).
            canOpen = isOpenableUrl(arrival.url) || arrival.reach != null,
            openExplicit = arrival.reach != null,
        )
        is Arrival.Secret -> Prompt(
            words.text(if (arrival.senderKey == null) R.string.prompt_secret_title_unverified else R.string.prompt_secret_title_trusted, from),
            buildList {
                add(words.count(R.plurals.prompt_secret_hidden, arrival.length, arrival.length))
                arrival.senderKey?.let { add(words.text(R.string.sender_key, it)) }
            },
            canCopy = true,
            canOpen = false,
        )
        is Arrival.Transfer -> Prompt(
            words.text(if (arrival.senderKey == null) R.string.prompt_files_title_unverified else R.string.prompt_files_title_trusted, from),
            buildList {
                val count = arrival.items.size
                add(words.count(R.plurals.files_count_size, count, count, bytes(arrival.items.sumOf { it.size })))
                arrival.items.forEach { add(words.text(R.string.file_with_size, visible(it.name), bytes(it.size))) }
                when (val source = arrival.source) {
                    is Arrival.Transfer.Source.LocalNetwork -> add(words.text(R.string.fetch_local))
                    Arrival.Transfer.Source.Bluetooth -> add(words.text(R.string.fetch_bluetooth))
                    Arrival.Transfer.Source.Unusable -> add(words.text(R.string.fetch_unusable))
                }
                arrival.senderKey?.let { add(words.text(R.string.sender_key, it)) }
            },
            canCopy = false,
            canOpen = false,
            canAccept = arrival.source != Arrival.Transfer.Source.Unusable,
        )
    }
}

private fun preview(words: Words, body: String): List<String> {
    val count = body.codePointCount(0, body.length)
    if (count <= PREVIEW_CHARS) return listOf(visible(body))
    val cut = body.substring(0, body.offsetByCodePoints(0, PREVIEW_CHARS))
    val lines = body.count { it == '\n' } + 1
    return listOf(visible(cut) + "…", words.count(R.plurals.cut_short, lines, count, lines))
}

/** Characters that reorder or hide text are shown as their code point, so a preview cannot lie. */
fun visible(text: String): String = buildString {
    for (c in text) {
        val hidden = c in '​'..'‏' || c in '‪'..'‮' || c in '⁦'..'⁩' || c == '\uFEFF'
        if (hidden) append("[U+%04X]".format(c.code)) else append(c)
    }
}

fun bytes(size: Long): String = when {
    size < 1024 -> "$size B"
    size < 1024 * 1024 -> "%.1f KB".format(size / 1024.0)
    size < 1024L * 1024 * 1024 -> "%.1f MB".format(size / (1024.0 * 1024.0))
    else -> "%.2f GB".format(size / (1024.0 * 1024.0 * 1024.0))
}

/**
 * A sender's file name as one safe path component, or null to refuse the whole transfer.
 * A name that tries to leave the folder is refused, never repaired: repairing it would save
 * a file under a name the prompt did not show.
 */
fun reducedName(name: String): String? {
    if (name.isEmpty() || name == "." || name.contains("..")) return null
    if (name.any { it == '/' || it == '\\' || it.code < 0x20 || it.code == 0x7F }) return null
    if (visible(name) != name) return null
    return name
}

/** What the receiving service does when what decides [ReceiveMode] changes. */
enum class RadioStep { Run, Quiet, Leave, Again }

/**
 * Receiving is [on] or not; a prompt or a fetch is [busy]; the radio was taken off the air
 * for one ([off]). Off and idle, the service ends. Off but busy, the radio goes quiet while
 * the prompt keeps its minute, so no message is taken that nothing will ask about. On again
 * after that, the radio comes back.
 */
fun radioStep(on: Boolean, busy: Boolean, off: Boolean): RadioStep = when {
    !on && !busy -> RadioStep.Leave
    !on -> RadioStep.Quiet
    off -> RadioStep.Again
    else -> RadioStep.Run
}

