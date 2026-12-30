package org.bledrop

import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import org.bledrop.ProtocolException.Reason

object Gatt {
    val SERVICE: UUID = UUID.fromString("b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01")
    val NAME: UUID = UUID.fromString("b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01")
}

const val MAX_PAYLOAD_CODE_POINTS = 2000

internal const val NAME_MAX = 20
internal const val ADVERTISED_NAME_MAX = 8
/** The longest plaintext JSON a message may be: what fit one 4096-byte envelope before v3. */
private const val MAX_PLAINTEXT_JSON = 4096 - (1 + 65 + 12 + 16)
private const val FROM_DISPLAY_MAX = 40

class ProtocolException(val reason: Reason) : Exception(reason.name) {
    enum class Reason {
        FORBIDDEN_CHARACTER,
        BAD_LENGTH,
        NOT_URL,
        TOO_LARGE,
        INVALID_ENVELOPE,
        /** The text rules do not take a secret: it has its own ([SecretRules.checkSecretFields]). */
        SECRET_NOT_IMPLEMENTED,
    }
}

internal fun fail(reason: Reason): Nothing = throw ProtocolException(reason)

sealed class Payload(val type: String) {
    abstract val body: String

    data class Text(override val body: String) : Payload("text")

    data class Url(override val body: String) : Payload("url")

    data class Secret(override val body: String) : Payload("secret")

    data class Transfer(override val body: String) : Payload("transfer")
}

data class Message(val from: String, val payload: Payload)

fun fingerprint(publicKey: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(publicKey).take(4).joinToString("") { "%02x".format(it) }

private const val URL_FORBIDDEN = "\"<>\\^`{|}"

fun isUrl(s: String): Boolean = urlAuthority(s) != null

/** The authority of [url] when it passes the SPEC section 7.2 URL rule, else null. */
fun urlAuthority(url: String): String? {
    val rest = when {
        url.startsWith("https://") -> url.substring(8)
        url.startsWith("http://") -> url.substring(7)
        else -> return null
    }
    if (url.any { it <= ' ' || it >= '\u007f' || it in URL_FORBIDDEN }) return null
    return rest.takeWhile { it !in "/?#" }.takeIf { it.isNotEmpty() && '@' !in it }
}

/** SPEC Open allowlist: https public DNS name (not IP / localhost / private). */
fun isOpenableUrl(s: String): Boolean {
    if (!s.startsWith("https://")) return false
    val authority = urlAuthority(s) ?: return false
    if (authority.length > 64) return false
    val host = when {
        authority.startsWith("[") -> {
            val end = authority.indexOf(']')
            if (end > 0) authority.substring(1, end).lowercase() else authority.lowercase()
        }
        authority.count { it == ':' } == 1 -> authority.substringBefore(':').lowercase()
        else -> authority.lowercase()
    }
    if (host.isEmpty() || ':' in host) return false
    if (host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local")) return false
    // A browser reads `127.1`, `0x7f.1` and `127.0.0.1.` as loopback, and decodes a
    // percent-encoded host: only a plain public DNS name opens for any sender.
    if ('%' in host || host.split('.').any { it.isEmpty() }) return false
    if (numericLabel(host.substringAfterLast('.'))) return false
    return '.' in host
}

/**
 * Why a link passes only the trusted-sender Open allowlist (`SPEC.md` §7.2), for the lines a
 * prompt shows about it. [plainHttp]: the page is not encrypted on its way. [local]: a private,
 * link-local, shared or unique-local address, a single-label name, or a `.local` name.
 */
data class Reach(val plainHttp: Boolean, val local: Boolean)

/**
 * The trusted-sender Open allowlist (`SPEC.md` §7.2): whether a link from a sender whose key is
 * pinned may be opened, and why it differs from an ordinary `https://` link. Null when it may
 * not be opened at all.
 */
fun trustedOpen(s: String): Reach? {
    val authority = urlAuthority(s) ?: return null
    if (authority.length > 64) return null
    var host = hostOf(authority).lowercase(Locale.ROOT)
    // A browser decodes a percent-encoded host, and drops one trailing dot.
    if ('%' in host) return null
    host = host.removeSuffix(".")
    if (host.isEmpty()) return null
    val ip: ByteArray? =
        when {
            authority.startsWith("[") -> parseIpv6(host) ?: return null
            ':' in host || authority.count { it == ':' } > 1 -> return null
            // A browser reads a host whose last label is a number as an IPv4 address, in forms
            // (`2130706433`, `0x7f.1`, `010.0.0.1`) that would slip past the checks below.
            // Only the plain dotted quad is taken.
            numericLabel(host.substringAfterLast('.')) -> strictDottedQuad(host) ?: return null
            else -> null
        }
    val local =
        if (ip != null) {
            ipReach(ip) ?: return null
        } else {
            if (host == "localhost" || host.endsWith(".localhost")) return null
            '.' !in host || host.endsWith(".local")
        }
    return Reach(plainHttp = s.startsWith("http://"), local = local)
}

/** Whether the trusted-sender allowlist lets a link open where the standard one does not. */
fun opensOnlyWhenTrusted(s: String): Boolean = !isOpenableUrl(s) && trustedOpen(s) != null

/** The host of a URL authority: inside its brackets, or before a lone port colon. */
private fun hostOf(authority: String): String =
    when {
        authority.startsWith("[") -> {
            val end = authority.indexOf(']')
            if (end > 0) authority.substring(1, end) else authority
        }
        authority.count { it == ':' } == 1 -> authority.substringBeforeLast(':')
        else -> authority.substringBefore(':')
    }

private fun isHexDigit(c: Char) = c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F'

private fun numericLabel(label: String): Boolean =
    if (label.startsWith("0x") || label.startsWith("0X")) {
        label.substring(2).all(::isHexDigit)
    } else {
        label.isNotEmpty() && label.all { it in '0'..'9' }
    }

/** Four decimal octets, none above 255, none with a leading zero. */
private fun strictDottedQuad(host: String): ByteArray? {
    val parts = host.split('.')
    if (parts.size != 4) return null
    val out = ByteArray(4)
    for ((i, p) in parts.withIndex()) {
        if (p.isEmpty() || p.length > 3 || !p.all { it in '0'..'9' } || (p.length > 1 && p[0] == '0')) return null
        val n = p.toInt()
        if (n > 255) return null
        out[i] = n.toByte()
    }
    return out
}

/**
 * An IPv6 literal as 16 bytes, by the grammar Rust's `Ipv6Addr` parses: groups of one to four
 * hex digits, at most one `::`, and an optional dotted quad in the last 32 bits. No zone.
 */
private fun parseIpv6(s: String): ByteArray? {
    var i = 0

    fun hexGroup(): Int? {
        var n = 0
        var digits = 0
        while (i < s.length && digits < 4 && isHexDigit(s[i])) {
            n = n * 16 + Character.digit(s[i], 16)
            digits++
            i++
        }
        return if (digits == 0) null else n
    }

    // Fills [into] from the left. Returns how many groups it read, and whether the last two
    // came from a dotted quad, after which nothing may follow.
    fun groups(into: IntArray): Pair<Int, Boolean> {
        for (g in into.indices) {
            val start = i
            if (g > 0) {
                if (i >= s.length || s[i] != ':') return g to false
                i++
            }
            if (g < into.size - 1) {
                var end = i
                while (end < s.length && (s[end] in '0'..'9' || s[end] == '.')) end++
                val quad = strictDottedQuad(s.substring(i, end))
                if (quad != null) {
                    i = end
                    into[g] = ((quad[0].toInt() and 0xff) shl 8) or (quad[1].toInt() and 0xff)
                    into[g + 1] = ((quad[2].toInt() and 0xff) shl 8) or (quad[3].toInt() and 0xff)
                    return g + 2 to true
                }
            }
            val n = hexGroup()
            if (n == null) {
                i = start
                return g to false
            }
            into[g] = n
        }
        return into.size to false
    }

    val head = IntArray(8)
    val (headSize, headQuad) = groups(head)
    val words =
        if (headSize == 8) {
            head
        } else {
            if (headQuad || !s.startsWith("::", i)) return null
            i += 2
            val tail = IntArray(8 - (headSize + 1))
            val (tailSize, _) = groups(tail)
            IntArray(8).also { out ->
                head.copyInto(out, 0, 0, headSize)
                tail.copyInto(out, 8 - tailSize, 0, tailSize)
            }
        }
    if (i != s.length) return null
    return ByteArray(16) { (words[it / 2] shr (if (it % 2 == 0) 8 else 0)).toByte() }
}

/** Whether an address a trusted link may name is local, or null for one it may not name. */
private fun ipReach(ip: ByteArray): Boolean? {
    val b = IntArray(ip.size) { ip[it].toInt() and 0xff }
    if (b.size == 4) return v4Reach(b)
    // ::ffff:a.b.c.d
    if ((0 until 10).all { b[it] == 0 } && b[10] == 0xff && b[11] == 0xff) return v4Reach(b.copyOfRange(12, 16))
    val loopback = (0 until 15).all { b[it] == 0 } && b[15] == 1
    val unspecified = b.all { it == 0 }
    if (loopback || unspecified || b[0] == 0xff) return null
    // fd00:ec2::254, a cloud metadata address.
    if (ip.contentEquals(FD00_EC2_254)) return null
    val uniqueLocal = (b[0] and 0xfe) == 0xfc
    val linkLocal = b[0] == 0xfe && (b[1] and 0xc0) == 0x80
    return uniqueLocal || linkLocal
}

private val FD00_EC2_254: ByteArray = ByteArray(16).also {
    it[0] = 0xfd.toByte()
    it[2] = 0x0e
    it[3] = 0xc2.toByte()
    it[14] = 0x02
    it[15] = 0x54
}

private fun v4Reach(o: IntArray): Boolean? {
    // 0.0.0.0/8 holds the unspecified address, 224.0.0.0/4 is multicast.
    if (o[0] == 127 || o[0] == 0 || o[0] in 224..239 || o.all { it == 255 }) return null
    // 169.254.169.254, a cloud metadata address.
    if (o[0] == 169 && o[1] == 254 && o[2] == 169 && o[3] == 254) return null
    val privateUse = o[0] == 10 || (o[0] == 172 && (o[1] and 0xf0) == 16) || (o[0] == 192 && o[1] == 168)
    val linkLocal = o[0] == 169 && o[1] == 254
    val shared = o[0] == 100 && (o[1] and 0xc0) == 64
    return privateUse || linkLocal || shared
}

private const val TRIM = "\t\n\u000B\u000C\r "

fun payloadFor(input: String): Payload {
    val trimmed = input.trim { it in TRIM }
    return if (isUrl(trimmed)) Payload.Url(trimmed) else Payload.Text(input)
}

internal fun forbiddenInFrom(c: Int) =
    c <= 0x1f || c in 0x7f..0x9f || c == 0x61c || c == 0x200e || c == 0x200f ||
        c in 0x2028..0x202e || c in 0x2066..0x2069 || c in 0xd800..0xdfff

internal fun forbiddenInText(c: Int) =
    c in 0..0x08 || c == 0x0b || c == 0x0c || c in 0x0e..0x1f || c in 0x7f..0x9f || c in 0xd800..0xdfff

internal fun check(message: Message) {
    if (message.payload is Payload.Secret) fail(Reason.SECRET_NOT_IMPLEMENTED)
    val body = message.payload.body
    if (message.from.codePoints().anyMatch(::forbiddenInFrom)) fail(Reason.FORBIDDEN_CHARACTER)
    when (message.payload) {
        is Payload.Text ->
            if (body.codePoints().anyMatch(::forbiddenInText)) fail(Reason.FORBIDDEN_CHARACTER)
        is Payload.Url -> if (!isUrl(body)) fail(Reason.NOT_URL)
        // Secret was refused above. Transfer is summary text; wire validation lives in decryptTransfer.
        is Payload.Secret, is Payload.Transfer -> Unit
    }
    if (body.codePointCount(0, body.length) !in 1..MAX_PAYLOAD_CODE_POINTS) fail(Reason.BAD_LENGTH)
}

/** The plaintext JSON of [message], when it meets every rule. Throws for one that breaks a rule. */
internal fun sealable(message: Message): ByteArray {
    check(message)
    val plain = plaintext(message)
    if (plain.size > MAX_PLAINTEXT_JSON) fail(Reason.TOO_LARGE)
    return plain
}

/** A sender name cut to the 40 code points a prompt shows. */
internal fun shownFrom(from: String): String =
    from.substring(0, from.offsetByCodePoints(0, minOf(FROM_DISPLAY_MAX, from.codePointCount(0, from.length))))
