package org.bledrop.app

import android.os.Build

/** The name this phone receives as. A v3 receiver keeps no key of its own here: its pairs hold them. */
object ReceiverIdentity {
    fun name(): String = shortName(Build.MODEL ?: "phone")

    /** GATT ADV local name budget is tight; keep ≤8 bytes when possible. */
    fun shortName(raw: String): String {
        val trimmed = raw.trim().ifEmpty { "phone" }
        return if (trimmed.length <= 8) trimmed else trimmed.take(8)
    }
}
