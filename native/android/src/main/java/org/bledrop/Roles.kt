package org.bledrop

import java.util.UUID

/** One connected receiver, as the sender's BLE stack exposes it. */
interface GattLink {
    suspend fun read(characteristic: UUID): ByteArray

    /** One ATT Write Request. Returns after the write response arrives. */
    suspend fun write(characteristic: UUID, value: ByteArray)
}

/**
 * One decrypted delivery with its TOFU metadata bound to the same value.
 * Apps must not read "latest secret" globals across a prompt queue.
 */
sealed class Incoming {
    abstract val message: Message

    data class Classical(override val message: Message) : Incoming()

    data class Secret(val meta: SecretDecrypt) : Incoming() {
        override val message: Message get() = meta.message
    }

    data class Transfer(val offer: TransferOffer) : Incoming() {
        override val message: Message get() = offer.message
    }

    /** A `"url"` from a PAIRED sender (`SPEC.md` §7.2). */
    data class Link(val link: PairedLink) : Incoming() {
        override val message: Message get() = link.message
    }
}

internal fun truncatedName(name: String): ByteArray {
    val b = name.toByteArray(Charsets.UTF_8)
    if (b.size <= NAME_MAX) return b
    var n = NAME_MAX
    while (n > 0 && (b[n].toInt() and 0xC0) == 0x80) n--
    return b.copyOf(n)
}
