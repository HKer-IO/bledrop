package org.bledrop.app

import android.content.Context

/** Whether this phone keeps receiving with the app out of sight. The widget and the home screen both flip it. */
class ReceivePrefs(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("sidepass_receive", Context.MODE_PRIVATE)

    var background: Boolean
        get() = prefs.getBoolean(BACKGROUND, false)
        set(value) = prefs.edit().putBoolean(BACKGROUND, value).apply()

    /**
     * The widget was tapped on and the home screen has to ask for a permission first. A flag
     * here, not an intent extra: any app can start the home screen with an extra.
     */
    var askedToKeep: Boolean
        get() = prefs.getBoolean(ASKED, false)
        set(value) = prefs.edit().putBoolean(ASKED, value).apply()

    private companion object {
        const val BACKGROUND = "background"
        const val ASKED = "asked_to_keep"
    }
}
