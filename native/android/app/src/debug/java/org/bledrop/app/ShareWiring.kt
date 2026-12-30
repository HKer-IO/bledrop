package org.bledrop.app

import android.app.Activity
import android.content.Intent
import org.bledrop.share.Demo

/** Debug builds only: `--es sidepass_demo <name>` plays a [Demo] in place of Bluetooth. */
fun shareWiring(activity: Activity, intent: Intent): ShareWiring {
    val wanted = intent.getStringExtra("sidepass_demo")
    val demo = Demo.entries.firstOrNull { it.name == wanted } ?: return bluetoothWiring(activity, intent)
    return ShareWiring(demo.radio(), demo.lastPc(), demo.timings(), demo.shared(shared(activity, intent)))
}
