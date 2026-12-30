package org.bledrop

import org.bledrop.ProtocolException.Reason

/** A secret as a prompt shows it. [senderId] is the paired sender's device id, empty when the sender is not paired. */
data class SecretDecrypt(
    val message: Message,
    val senderId: ByteArray,
)

/** The text rules a secret meets before it goes out. */
object SecretRules {
    internal fun checkSecretFields(from: String, secret: String) {
        if (from.codePoints().anyMatch(::forbiddenInFrom)) fail(Reason.FORBIDDEN_CHARACTER)
        if (secret.codePoints().anyMatch(::forbiddenInText)) fail(Reason.FORBIDDEN_CHARACTER)
        if (secret.codePointCount(0, secret.length) !in 1..MAX_PAYLOAD_CODE_POINTS) fail(Reason.BAD_LENGTH)
    }
}
