package org.bledrop.app

import android.content.Context
import org.bledrop.share.LastPc
import org.bledrop.share.LastTarget
import org.bledrop.share.Pc
import org.bledrop.share.PcKey

/** The last PC a share was sent to: the hex of its full key, and the name it had then. */
class PrefsLastPc(context: Context) : LastPc {
    private val prefs = context.applicationContext.getSharedPreferences("sidepass_share", Context.MODE_PRIVATE)

    // An install from before names were stored has only the key, and keeps its last PC.
    override fun load(): LastTarget? =
        prefs.getString(KEY, null)?.let(PcKey::parseHex)?.let { LastTarget(it, prefs.getString(NAME, null)) }

    override fun save(pc: Pc) {
        prefs.edit().putString(KEY, pc.key.toHex()).putString(NAME, pc.name).apply()
    }

    private companion object {
        const val KEY = "last_pc_key"
        const val NAME = "last_pc_name"
    }
}
