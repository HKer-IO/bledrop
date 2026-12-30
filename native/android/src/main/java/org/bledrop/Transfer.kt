package org.bledrop

import java.net.InetAddress

/** Where an offer's body can be fetched: `"http"` with its URL, or `"l2cap"`, the offer's CoC. */
data class TransferLocation(
    val via: String,
    val url: String? = null,
)

/** Item entry when `kind` is `"files"`. [sha256] is null when the sender left it out (SPEC.md §8.1). */
data class TransferItem(
    val name: String,
    val size: Long,
    val sha256: ByteArray?,
)

enum class BulkUrlDecision(val wire: String) {
    REJECT("reject"),
    LOCAL_CONFIRM("local_confirm"),
}

/** Where a files offer's body may be fetched from (`SPEC.md` §8.7). */
object BulkUrls {
    /**
     * Classify a transfer `"http"` location URL (SPEC.md §8.7).
     * Only an address literal on the local network is fetched from. A host name is refused
     * unresolved: a name would let anyone in radio range point the receiver at any server.
     */
    fun classifyBulkHttpUrl(url: String): BulkUrlDecision {
        val authority = urlAuthority(url) ?: return BulkUrlDecision.REJECT

        val host =
            when {
                authority.startsWith("[") -> {
                    val end = authority.indexOf(']')
                    if (end <= 1) return BulkUrlDecision.REJECT
                    authority.substring(1, end)
                }
                authority.count { it == ':' } == 1 -> authority.substringBeforeLast(':')
                else -> authority
            }
        if (host.isEmpty()) return BulkUrlDecision.REJECT

        return classifyIpLiteral(host) ?: BulkUrlDecision.REJECT
    }

    /** Decision for IP literals; null if [host] is not an IP literal. */
    internal fun classifyIpLiteral(host: String): BulkUrlDecision? {
        if (!isTextualIp(host)) return null
        if (isRefusedIp(host)) return BulkUrlDecision.REJECT
        val addr =
            try {
                // Safe: [host] is a textual IP, so getByName does not perform DNS.
                InetAddress.getByName(host)
            } catch (_: Exception) {
                return null
            }
        val bytes = addr.address
        // For IPv6, isSiteLocalAddress means the deprecated fec0::/10, not unique local fc00::/7.
        val private =
            if (bytes.size == 4) addr.isSiteLocalAddress else (bytes[0].toInt() and 0xfe) == 0xfc
        if (private || addr.isLinkLocalAddress || isSharedAddressSpace(bytes)) {
            return BulkUrlDecision.LOCAL_CONFIRM
        }
        return BulkUrlDecision.REJECT
    }

    internal fun isRefusedIp(host: String): Boolean {
        val addr =
            try {
                if (!isTextualIp(host)) return false
                InetAddress.getByName(host)
            } catch (_: Exception) {
                return false
            }
        val bytes = addr.address
        if (addr.isLoopbackAddress || isUnspecified(bytes) || addr.isMulticastAddress) return true
        return bytes.contentEquals(CLOUD_METADATA_V4) || bytes.contentEquals(CLOUD_METADATA_V6)
    }

    private fun isTextualIp(host: String): Boolean {
        if (host.contains(':')) return true
        val labels = host.split('.')
        return labels.size == 4 && labels.all { it.toIntOrNull()?.let { n -> n in 0..255 } == true }
    }

    private fun isUnspecified(bytes: ByteArray): Boolean = bytes.all { it == 0.toByte() }

    // Compared as parsed bytes so every spelling matches, IPv4-mapped forms included.
    private val CLOUD_METADATA_V4 = InetAddress.getByName("169.254.169.254").address
    private val CLOUD_METADATA_V6 = InetAddress.getByName("fd00:ec2::254").address

    private fun isSharedAddressSpace(bytes: ByteArray): Boolean {
        if (bytes.size != 4) return false
        val a = bytes[0].toInt() and 0xff
        val b = bytes[1].toInt() and 0xff
        return a == 100 && b in 64..127
    }
}

/** A v3 files offer as the prompts show it (`SPEC.md` §8). Nothing is fetched before Accept. */
data class TransferOffer(
    val message: Message,
    /** The paired sender's device id; empty when the offer came ANON. */
    val senderId: ByteArray,
    val at: List<TransferLocation>,
    val items: List<TransferItem>,
    val v3: V3FilesOffer,
)

fun transferOfferSummary(items: List<TransferItem>, at: List<TransferLocation>, total: Long): String {
    val locs = at.joinToString(", ") { loc -> loc.via + if (loc.via == "http") " ${loc.url.orEmpty()}" else "" }
    val names = items.joinToString(", ") { "${it.name} (${it.size})" }
    return "files transfer [$names] ($total bytes) via $locs"
}
