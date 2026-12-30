package org.bledrop

/**
 * A `"url"` from a PAIRED sender (`SPEC.md` §7.2): the session authenticated it, so its prompt
 * may say trusted and open it under the trusted-sender allowlist. An ANON link is [Incoming.Classical].
 */
class PairedLink(val message: Message, senderId: ByteArray) {
    private val id = senderId.copyOf()

    /** The pair's device id. */
    val senderId: ByteArray get() = id.copyOf()
}
