package org.bledrop.app

import android.app.Activity
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.RemoteViews

/** The home screen switch for receiving in the background. */
class ReceiveWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) = refresh(context)

    companion object {
        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, ReceiveWidget::class.java))
            if (ids.isEmpty()) return
            val on = ReceivePrefs(context).background
            // What the switch alone would give, whether or not the app is in front right now.
            val runs = on && ReceiveService.mode(context, background = true) == ReceiveMode.On
            val views = RemoteViews(context.packageName, R.layout.widget_receive)
            views.setTextViewText(
                R.id.widgetState,
                context.getString(if (runs) R.string.widget_receiving else if (on) R.string.widget_needs_permission else R.string.widget_off),
            )
            views.setInt(R.id.widgetRoot, "setBackgroundResource", if (runs) R.drawable.widget_on else R.drawable.widget_off)
            val ink = context.getColor(if (runs) R.color.sheet_on_blue else R.color.sheet_ink)
            views.setTextColor(R.id.widgetTitle, ink)
            views.setTextColor(R.id.widgetState, ink)
            views.setOnClickPendingIntent(
                R.id.widgetRoot,
                PendingIntent.getActivity(
                    context,
                    0,
                    Intent(context, ReceiveToggleActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            manager.updateAppWidget(ids, views)
        }
    }
}

/**
 * The widget's tap. It is an activity with nothing to show because Android lets an app in
 * front start a foreground service, and refuses one that only got a broadcast.
 */
class ReceiveToggleActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val prefs = ReceivePrefs(this)
        val turnOn = !prefs.background
        if (turnOn && ReceiveService.mode(this, background = true) != ReceiveMode.On) {
            // Something has to be allowed first, and only a screen can ask.
            prefs.askedToKeep = true
            startActivity(Intent(this, HomeActivity::class.java))
        } else {
            prefs.background = turnOn
            ReceiveService.sync(this)
        }
        finish()
    }
}

/** Open on a link prompt. The browser starts from here because a service may not start one. */
class OpenLinkActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ReceiveService.takeLink(intent.getIntExtra(ReceiveService.EXTRA_ID, -1))?.let {
            try {
                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(it)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (e: ActivityNotFoundException) {
                // No browser: the prompt is answered and nothing opens.
            }
        }
        finish()
    }
}

/** Background receiving survives a restart of the phone. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) ReceiveService.sync(context)
    }
}
