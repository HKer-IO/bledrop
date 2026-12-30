package org.bledrop.app

import android.content.Context
import androidx.annotation.PluralsRes
import androidx.annotation.StringRes

/**
 * The text of the app in the user's language. The models that word a screen or a notification
 * take one, so they run off the phone against the same strings.xml the phone reads.
 */
interface Words {
    fun text(@StringRes id: Int, vararg args: Any): String

    /** The form of [id] for [n] things. [n] is not printed unless it is also among [args]. */
    fun count(@PluralsRes id: Int, n: Int, vararg args: Any): String
}

class AndroidWords(private val context: Context) : Words {
    override fun text(id: Int, vararg args: Any): String =
        if (args.isEmpty()) context.getString(id) else context.getString(id, *args)

    override fun count(id: Int, n: Int, vararg args: Any): String =
        context.resources.getQuantityString(id, n, *args)
}

/** A count too large for an Int still picks the form of a large number. */
fun Words.count(@PluralsRes id: Int, n: Long, vararg args: Any): String =
    count(id, n.coerceIn(0, Int.MAX_VALUE.toLong()).toInt(), *args)
