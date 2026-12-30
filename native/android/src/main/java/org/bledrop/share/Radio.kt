package org.bledrop.share

import java.io.Closeable
import kotlinx.coroutines.flow.Flow
import org.bledrop.Message
import org.bledrop.NAME_MAX
import org.bledrop.ProtocolException
import org.bledrop.ProtocolException.Reason
import org.bledrop.SecretRules
import org.bledrop.TransferItem
import org.bledrop.TransferLocation
import org.bledrop.forbiddenInFrom
import org.bledrop.payloadFor
import org.bledrop.sealable

enum class RadioProblem {
    BluetoothOff,

    /** The app can still ask for the permission. */
    PermissionMissing,

    /** The system no longer shows the permission dialog. Only the app's settings page can allow it. */
    PermissionRefused,

    /** Android 11 and older report no scan results while Location is off. */
    LocationOff,
}

class RadioException(message: String, cause: Throwable? = null) : Exception(message, cause)

/** The PC answered with [now], not the `device_id` the sheet showed. Nothing was written to it. */
class KeyChangedException(val now: PcKey) : Exception("the PC answered with another device_id")

/**
 * A write that failed after the message went out: the PC may have it. Never retried, so
 * nothing reaches the PC twice.
 */
class MaybeSentException(message: String, cause: Throwable? = null) : Exception(message, cause)

/**
 * A paired PC answered a v3 files offer with no room for them ([tooLarge]), or busy with
 * others. Nothing will be fetched; offering again at once would be refused again.
 */
class PcRefusedException(val tooLarge: Boolean) : Exception(if (tooLarge) "no room" else "busy")

/** The user cancelled the pairing code. Nothing was written to the PC. */
class CodeCancelledException : Exception("the user cancelled the pairing code")

/** What the share sheet needs from Bluetooth. No android.* type crosses it. */
interface Radio {
    /** Why the radio cannot be used right now, or null. Cheap. Asked at the start of each lap. */
    fun problem(): RadioProblem?

    /** Nearby Sidepass receivers as they are heard. Cold. Scanning stops with the collector. */
    fun scan(): Flow<Sighting>
}

/** One advertisement source. Tells you nothing about who it is until opened. */
interface Sighting {
    /** Stable for the scan and opaque. Only for de-duplication. */
    val id: String
    val rssi: Int

    /** Connects and reads the name and INFO. Throws [RadioException]. */
    suspend fun open(): PcLink
}

/**
 * An open connection to a PC whose name and INFO have been read. Everything goes over v3
 * (`SPEC.md`): PAIRED when [paired], else ANON. The session sends only what the
 * PC takes: it checks [speaksV3], [takesUnpaired] and [takesPairing] first.
 */
interface PcLink : Closeable {
    val pc: Pc

    /**
     * Sends [text] to [pc], PAIRED or ANON. Returning means the PC queued it. Throws
     * [MaybeSentException] once it may have it, and [RadioException] when nothing went out.
     * After a failure, send again on a new link.
     */
    suspend fun send(text: ShareText)

    /** Sends [secret] PAIRED: only to a [paired] PC. Throws as [send] does. */
    suspend fun secret(secret: ShareSecret)

    /**
     * Offers [files], served for v3 (`SPEC.md` §8), PAIRED or ANON. True once the PC
     * queued it; false, with nothing offered, when it answered `unsupported`. Throws
     * [PcRefusedException] for no room or busy, and as [send] does otherwise.
     */
    suspend fun offerV3(files: FileOffer, from: String): Boolean

    /** Whether this phone is paired with [pc]. */
    val paired: Boolean

    /** Whether [pc] serves INFO. Without it, it needs a newer Sidepass. */
    val speaksV3: Boolean

    /** INFO's UNPAIRED: [pc] takes ANON messages and files from devices it is not paired with. */
    val takesUnpaired: Boolean

    /** INFO's PAIRING: [pc] takes a pairing now, which an unpaired secret goes with. */
    val takesPairing: Boolean

    /**
     * Pairs with [pc] and sends [secret] with the pairing (`SPEC.md` §6): for a PC
     * this phone is not paired with, as a secret never goes ANON (§5.4). True once paired and
     * sent; false when this link cannot. Throws [CodeCancelledException] when the user
     * cancelled the code, or once [left] is true, and another exception when the pairing
     * failed. No code is asked for once [left] is true.
     */
    suspend fun pairAndSend(secret: ShareSecret, left: () -> Boolean): Boolean
}

/** Why shared files cannot be offered. Retrying the Bluetooth part cannot help. */
enum class FileProblem {
    /** Nothing was shared, or none of it has content. */
    Empty,

    /** The phone has no room for what it must keep to serve them. */
    NoSpace,

    /** More files than one offer lists. */
    TooMany,

    /** The sharing app took the files back, or they could not be read. */
    Unreadable,

    /** The PC fetches over the local network, and this phone is on none. */
    NoWifi,

    /** The user cancelled while the files were being prepared. */
    Cancelled,
}

class FilesException(val problem: FileProblem) : Exception(problem.name)

/**
 * Files as the sharing app handed them over, before anything is read. [names] and [bytes]
 * are for the card at the top of the sheet. [problem] is what is already known to stop them.
 */
interface SharedFiles {
    val names: List<String>
    val bytes: Long
    val problem: FileProblem?

    /**
     * Starts serving the files for a v3 offer: held open, sealed as they are fetched once the
     * offer's key arms them. Throws [FilesException]: [FileProblem.Unreadable] when a file
     * cannot be held open, [FileProblem.TooMany] for what one offer cannot carry (§8.1).
     */
    suspend fun offerV3(): FileOffer
}

/**
 * Files being served, and everything the setup message says about them. [offeredTo]
 * tells whoever serves which PC was told about them. [fetched] suspends until that PC has
 * taken the whole of it (true) or the serving gave up (false). [close] stops serving. A
 * sheet that goes away after the offer does not close it: serving goes on without the sheet.
 */
class FileOffer(
    val items: List<TransferItem>,
    val at: List<TransferLocation>,
    private val served: suspend () -> Boolean,
    private val stop: () -> Unit,
    private val told: (pcName: String) -> Unit,
    /** Gives the server the bulk key the session made. */
    val arm: ((ByteArray) -> Unit)? = null,
    /** For a v3 offer that names its CoC (`SPEC.md` §8.6): the body for a FETCH there. */
    val coc: org.bledrop.V3CocBody? = null,
) : Closeable {
    suspend fun fetched(): Boolean = served()

    fun offeredTo(pc: Pc) = told(pc.name)

    override fun close() = stop()
}

/**
 * Text the wire accepts, with the sender name it will carry. The only constructor is
 * [parse], so a [PcLink] cannot be handed anything `encrypt` would refuse.
 */
class ShareText private constructor(val body: String, val from: String) {
    enum class Problem { Empty, TooLong, ForbiddenCharacter }

    sealed interface Parsed {
        data class Ok(val text: ShareText) : Parsed
        data class Bad(val problem: Problem) : Parsed
    }

    companion object {
        fun parse(shared: CharSequence?, from: String): Parsed {
            val body = sharedBody(shared)
            if (body.isEmpty()) return Parsed.Bad(Problem.Empty)
            val sender = senderName(from)
            return try {
                sealable(Message(sender, payloadFor(body)))
                Parsed.Ok(ShareText(body, sender))
            } catch (e: ProtocolException) {
                when (e.reason) {
                    Reason.FORBIDDEN_CHARACTER -> Parsed.Bad(Problem.ForbiddenCharacter)
                    Reason.BAD_LENGTH, Reason.TOO_LARGE -> Parsed.Bad(Problem.TooLong)
                    else -> throw e
                }
            }
        }
    }
}

/**
 * A secret the version 0x02 envelope accepts, with the sender name it will carry. The only
 * constructor is [parse]. It is a different type from [ShareText] so that [PcLink.send], the
 * classical path, cannot be handed one. The body is sent as it was copied, untrimmed, as the
 * desk apps send theirs.
 */
class ShareSecret private constructor(val body: String, val from: String) {
    sealed interface Parsed {
        class Ok(val secret: ShareSecret) : Parsed
        data class Bad(val problem: ShareText.Problem) : Parsed
    }

    companion object {
        fun parse(shared: CharSequence?, from: String): Parsed {
            val body = shared?.toString().orEmpty()
            if (body.isEmpty()) return Parsed.Bad(ShareText.Problem.Empty)
            val sender = senderName(from)
            return try {
                SecretRules.checkSecretFields(sender, body)
                Parsed.Ok(ShareSecret(body, sender))
            } catch (e: ProtocolException) {
                when (e.reason) {
                    Reason.FORBIDDEN_CHARACTER -> Parsed.Bad(ShareText.Problem.ForbiddenCharacter)
                    Reason.BAD_LENGTH -> Parsed.Bad(ShareText.Problem.TooLong)
                    else -> throw e
                }
            }
        }
    }
}

internal fun secretChars(shared: CharSequence?): Int = shared?.let { Character.codePointCount(it, 0, it.length) } ?: 0

/**
 * A PC's name as the sheet may show it. The name is whatever the other device sent, so
 * anything that could reorder, hide or break a line is gone before it becomes a [Pc]. Format
 * characters go too: a zero-width one would let a copy of the last PC's name compare unequal
 * to it while looking the same.
 */
fun pcName(raw: String): String {
    val kept = StringBuilder()
    raw.codePoints().forEach { c ->
        when {
            Character.isWhitespace(c) || Character.isSpaceChar(c) -> kept.append(' ')
            forbiddenInFrom(c) || Character.getType(c) == Character.FORMAT.toInt() -> Unit
            else -> kept.appendCodePoint(c)
        }
    }
    val words = kept.split(' ').filter { it.isNotEmpty() }.joinToString(" ")
    val end = words.offsetByCodePoints(0, minOf(NAME_MAX, words.codePointCount(0, words.length)))
    return words.substring(0, end).trim().ifEmpty { UNNAMED_PC }
}

/** What [pcName] calls a PC that sent no name the sheet may show. An app may word it for its user where it shows it. */
const val UNNAMED_PC = "Unnamed PC"

internal fun sharedBody(shared: CharSequence?): String = shared?.toString()?.trim().orEmpty()

internal fun senderName(from: String): String {
    val kept = StringBuilder()
    from.codePoints().filter { !forbiddenInFrom(it) }.forEach(kept::appendCodePoint)
    return kept.trim().ifEmpty { "Phone" }.toString()
}
