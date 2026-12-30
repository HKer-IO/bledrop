package org.bledrop.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.annotation.PluralsRes
import androidx.annotation.StringRes
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.io.Closeable
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What the notification of a send shows right now. Pure, so the wording is tested off the phone. */
data class SendNote(val title: String, val text: String, val permille: Int?)

/** What one send carries, as its notification names it: a lone file by its name, several by their number. */
sealed interface Outbound {
    data class One(val name: String) : Outbound
    data class Many(val count: Int) : Outbound
}

fun outbound(names: List<String>): Outbound = names.singleOrNull()?.let(Outbound::One) ?: Outbound.Many(names.size)

/** One sentence about [what]: [one] takes the file's name first, [many] the number of files, and both then take [more]. */
fun Words.about(what: Outbound, @StringRes one: Int, @PluralsRes many: Int, vararg more: Any): String = when (what) {
    is Outbound.One -> text(one, what.name, *more)
    is Outbound.Many -> count(many, what.count, what.count, *more)
}

/**
 * [preparing] is the bytes sealed so far while the sealed copy is still being made. [pc] is
 * null until the offer has been written. [sent] is null until the PC starts fetching.
 */
fun sendNote(words: Words, what: Outbound, pc: String?, sent: Long?, total: Long, preparing: Long? = null): SendNote = when {
    preparing != null -> SendNote(
        words.about(what, R.string.preparing_file, R.plurals.preparing_files),
        if (total > 0) words.text(R.string.progress_of, bytes(preparing), bytes(total)) else bytes(preparing),
        if (total > 0) (preparing * 1000 / total).toInt().coerceIn(0, 1000) else null,
    )
    pc == null -> SendNote(
        words.about(what, R.string.sending_file, R.plurals.sending_files),
        words.text(R.string.asking_pc),
        null,
    )
    sent == null -> SendNote(
        words.about(what, R.string.sending_file_to, R.plurals.sending_files_to, pc),
        words.text(R.string.waiting_accept, pc),
        null,
    )
    else -> SendNote(
        words.about(what, R.string.sending_file_to, R.plurals.sending_files_to, pc),
        words.text(R.string.progress_of, bytes(sent), bytes(total)),
        if (total > 0) (sent * 1000 / total).toInt().coerceIn(0, 1000) else null,
    )
}

/**
 * Serves shared files to the PC and is the one place that says how a send went, the way a
 * browser shows a download: a notification with progress and Cancel while it runs, replaced
 * by "Sent" or by why it stopped. The share sheet may be long gone: the PC gives its user a
 * minute to accept, and a large transfer takes as long as it takes.
 *
 * One send at a time. A new one replaces the old.
 */
class SendService : Service() {
    /**
     * One send. Touched on the main thread only, except [outcome] and [prepared]. [sealsFirst]
     * is false for a send that seals as it is fetched: it has nothing to prepare.
     */
    class Serving(val what: Outbound, val expected: Long, private val sealsFirst: Boolean = true) {
        /** Bytes read and sealed so far. */
        @Volatile var prepared = 0L

        /** Null while the sealed copy is still being made, and for a moment before any send is served. */
        @Volatile var server: BulkHttpServer? = null
        var file: File? = null

        /** The shared files, held open while they are served unsealed. */
        var held: Closeable? = null
        var plain = 0L
        var pc: String? = null
        var offeredAt = 0L

        /** How long the offer is served before an Accept: a v3 sender holds 90 s (SPEC.md §8.4). */
        var acceptWithinMs = ACCEPT_WITHIN_MS

        /** True once the PC has the whole of it. False when the send ended any other way. */
        val outcome = CompletableDeferred<Boolean>()

        /** What the notification counts while the sealed copy is being made, and null at any other time. */
        val preparing: Long? get() = prepared.takeIf { sealsFirst && server == null }

        /** Stops serving and lets go of what was served. */
        fun drop() {
            server?.stop()
            file?.delete()
            runCatching { held?.close() }
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var awake: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null
    private val words: Words by lazy { AndroidWords(this) }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        getSystemService(NotificationManager::class.java).apply {
            // Default importance keeps the progress and Cancel in the main list, where a
            // browser's download sits. Low would fold it away under "Silent". It never makes a sound.
            deleteNotificationChannel("sending")
            createNotificationChannel(
                NotificationChannel(CHANNEL_SERVING, getString(R.string.channel_sending), NotificationManager.IMPORTANCE_DEFAULT).apply {
                    setSound(null, null)
                    enableVibration(false)
                },
            )
            createNotificationChannel(NotificationChannel(CHANNEL_RESULT, getString(R.string.channel_sent), NotificationManager.IMPORTANCE_DEFAULT))
        }
        // A foreground service alone does not keep the CPU or Wi-Fi up once the screen is off.
        awake = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "sidepass:send")?.apply { setReferenceCounted(false) }
        @Suppress("DEPRECATION")
        wifi = (applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
            ?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "sidepass:send")?.apply { setReferenceCounted(false) }
        live = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val serving = current
        if (intent?.action == ACTION_CANCEL) {
            Log.i(TAG, "cancelled by the user")
            if (serving != null) end(serving, fetched = false, report = false) else stopSelf()
            return START_NOT_STICKY
        }
        val type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        try {
            ServiceCompat.startForeground(this, SERVING_ID, ongoing(serving, null), type)
        } catch (e: Exception) {
            // Without the foreground the files are still served for as long as the process lives.
            Log.w(TAG, "cannot run in the foreground: $e")
        }
        if (serving == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        runCatching {
            awake?.acquire(MAX_AWAKE_MS)
            wifi?.acquire()
        }
        scope.launch { watch(serving) }
        return START_NOT_STICKY
    }

    /**
     * Follows one send to its end. Waiting for Accept has a deadline. A fetch has none, only
     * a limit on how long it may stand still, so a large transfer is never cut off for being large.
     */
    private suspend fun watch(serving: Serving) {
        var shown: SendNote? = null
        var lastSent = -1L
        var movedAt = SystemClock.elapsedRealtime()
        while (current === serving) {
            val now = SystemClock.elapsedRealtime()
            val server = serving.server
            if (server == null) {
                val note = sendNote(words, serving.what, null, null, serving.expected, preparing = serving.preparing)
                if (note != shown) {
                    shown = note
                    runCatching { getSystemService(NotificationManager::class.java).notify(SERVING_ID, ongoing(serving, note)) }
                }
                delay(TICK_MS)
                continue
            }
            if (server.fetched.isCompleted) {
                end(serving, fetched = true, report = true)
                return
            }
            if (!server.requested) {
                if (serving.pc != null && now - serving.offeredAt > serving.acceptWithinMs) {
                    end(serving, fetched = false, report = true)
                    return
                }
            } else {
                if (server.sent != lastSent) {
                    lastSent = server.sent
                    movedAt = now
                } else if (now - movedAt > STALLED_AFTER_MS) {
                    end(serving, fetched = false, report = true)
                    return
                }
            }
            val note = sendNote(words, serving.what, serving.pc, server.sent.takeIf { server.requested }, server.length)
            if (note != shown) {
                shown = note
                runCatching { getSystemService(NotificationManager::class.java).notify(SERVING_ID, ongoing(serving, note)) }
            }
            delay(TICK_MS)
        }
    }

    override fun onDestroy() {
        scope.cancel()
        runCatching {
            awake?.release()
            wifi?.release()
        }
        if (live === this) live = null
        super.onDestroy()
    }

    private fun ongoing(serving: Serving?, note: SendNote?): Notification {
        val shown = note
            ?: serving?.let { sendNote(words, it.what, it.pc, null, it.expected, preparing = it.preparing) }
            ?: SendNote(getString(R.string.sending_files_title), getString(R.string.asking_pc), null)
        val cancel = PendingIntent.getService(
            this,
            1,
            Intent(this, SendService::class.java).setAction(ACTION_CANCEL),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_SERVING)
            // The system's own upload icon: it animates while the notification is up.
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(shown.title)
            .setContentText(shown.text)
            .setProgress(1000, shown.permille ?: 0, shown.permille == null)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            // Its own group, so Android does not fold it into the "receiving" notification.
            .setGroup("send")
            .addAction(0, getString(R.string.cancel), cancel)
            .build()
    }

    /** Ends [serving] every way it can end. [report] posts the outcome, unless the PC was never told. */
    private fun end(serving: Serving, fetched: Boolean, report: Boolean) {
        val started = serving.server?.requested == true
        serving.drop()
        serving.outcome.complete(fetched)
        Log.i(TAG, "ended fetched=$fetched started=$started sent=${serving.server?.sent} of ${serving.server?.length}")
        val pc = serving.pc
        if (report && pc != null) {
            val note = NotificationCompat.Builder(this, CHANNEL_RESULT)
                .setAutoCancel(true)
                // As quiet as a finished download: it shows, and makes no sound.
                .setSilent(true)
                .setGroup("sent")
                .apply {
                    when {
                        fetched -> {
                            setSmallIcon(android.R.drawable.stat_sys_upload_done)
                            setContentTitle(words.about(serving.what, R.string.sent_file_to, R.plurals.sent_files_to, pc))
                            setContentText(bytes(serving.plain))
                        }
                        started -> {
                            setSmallIcon(android.R.drawable.stat_notify_error)
                            setContentTitle(words.about(serving.what, R.string.stopped_file_to, R.plurals.stopped_files_to, pc))
                            setContentText(getString(R.string.stopped_body, pc))
                        }
                        else -> {
                            setSmallIcon(android.R.drawable.stat_notify_error)
                            setContentTitle(words.about(serving.what, R.string.pc_refused_file, R.plurals.pc_refused_files, pc))
                            setContentText(getString(R.string.pc_refused_body))
                        }
                    }
                }
                .build()
            runCatching { getSystemService(NotificationManager::class.java).notify(RESULT_ID, note) }
        }
        if (current !== serving) return
        current = null
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    companion object {
        private const val TAG = "SidepassSend"
        private const val ACTION_CANCEL = "org.bledrop.app.CANCEL_SEND"
        private const val CHANNEL_SERVING = "transfers"
        private const val CHANNEL_RESULT = "sent"
        private const val SERVING_ID = 11
        private const val RESULT_ID = 12
        private const val TICK_MS = 500L

        /** The PC's prompt gives its user a minute. The rest is for a slow link either way. */
        const val ACCEPT_WITHIN_MS = 150_000L
        private const val STALLED_AFTER_MS = 60_000L
        private const val MAX_AWAKE_MS = 6 * 60 * 60 * 1000L

        private val main = Handler(Looper.getMainLooper())

        @Volatile private var current: Serving? = null
        private var live: SendService? = null

        /** The sealed copy being served right now, if any. */
        fun serving(): File? = current?.file

        /**
         * Starts a send in the foreground. With [sealsFirst] its sealed copy does not exist
         * yet: the notification shows the preparing, and [expected] is the size the sharing
         * app reported, or 0. Call while the app is on screen.
         */
        fun begin(context: Context, what: Outbound, expected: Long, sealsFirst: Boolean = true): Serving {
            val serving = Serving(what, expected, sealsFirst)
            val app = context.applicationContext
            main.post {
                current?.let { old -> live?.end(old, fetched = false, report = false) ?: old.drop() }
                current = serving
                runCatching { ContextCompat.startForegroundService(app, Intent(app, SendService::class.java)) }
                    .onFailure { Log.w(TAG, "cannot start: $it") }
            }
            return serving
        }

        /** [server] serves the send: the sealed copy in [file], or the files in [held], sealed as they are fetched. */
        fun ready(serving: Serving, server: BulkHttpServer, plain: Long, file: File? = null, held: Closeable? = null) {
            serving.file = file
            serving.held = held
            serving.plain = plain
            serving.server = server
            // Cancelled in the moment between the last sealed byte and here.
            if (serving.outcome.isCompleted) serving.drop()
        }

        /** The offer was written to [pc]: the wait for Accept starts now. */
        fun offeredTo(serving: Serving, pc: String) {
            main.post {
                serving.pc = pc
                serving.offeredAt = SystemClock.elapsedRealtime()
            }
        }

        /** The sheet gives [serving] up: it was never offered, or the offer failed. No-op once it has ended. */
        fun stop(serving: Serving) {
            main.post {
                if (serving.outcome.isCompleted) return@post
                val service = live
                if (service != null && current === serving) {
                    service.end(serving, fetched = false, report = false)
                } else {
                    serving.drop()
                    serving.outcome.complete(false)
                    if (current === serving) current = null
                }
            }
        }
    }
}
