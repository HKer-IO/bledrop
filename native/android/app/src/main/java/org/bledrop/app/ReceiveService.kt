package org.bledrop.app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.net.Uri
import android.os.Environment
import android.os.IBinder
import android.os.PersistableBundle
import android.os.SystemClock
import android.os.PowerManager
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.io.OutputStream
import java.net.URL
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.bledrop.BulkUrlDecision
import org.bledrop.FileSink
import org.bledrop.Incoming
import org.bledrop.acceptV3Files
import org.bledrop.TransferItem
import org.bledrop.BulkUrls
import org.bledrop.ble.V3Peripheral

/**
 * This phone as a receiver, with the app in front or out of sight. It is the one owner of
 * the advertisement and the GATT service, and it asks about each arrival with a notification.
 */
class ReceiveService : Service() {
    enum class Tap { Ignore, Copy, Open }

    private class Waiting(val id: Int, val arrival: Arrival, val answer: CompletableDeferred<Tap>)

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var receiving: Job? = null
    private var waiting: Waiting? = null
    private var asked = 0
    private val words: Words by lazy { AndroidWords(this) }
    private val pairs by lazy { org.bledrop.V3Pairs(this) }

    /** An accepted transfer is being fetched. Leaving now would drop what the user just accepted. */
    private var fetching = 0

    private val bluetooth = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
            if (state != BluetoothAdapter.STATE_ON && state != BluetoothAdapter.STATE_OFF) return
            if (receiving == null) return
            receiving?.cancel()
            receiving = scope.launch { receive() }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        live = this
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_STATE, getString(R.string.channel_receiving), NotificationManager.IMPORTANCE_LOW),
        )
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ASK, getString(R.string.channel_incoming), NotificationManager.IMPORTANCE_HIGH),
        )
        registerReceiver(bluetooth, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
    }

    override fun onDestroy() {
        unregisterReceiver(bluetooth)
        scope.cancel()
        NotificationManagerCompat.from(this).cancel(ASK_ID)
        live = null
        receiver = null
        changed?.invoke()
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_ANSWER -> answer(
                intent.getIntExtra(EXTRA_ID, -1),
                if (intent.getBooleanExtra(EXTRA_COPY, false)) Tap.Copy else Tap.Ignore,
            )
            ACTION_V3_DECLINE -> {
                val link = intent.getLongExtra(EXTRA_ID, -1)
                pairCodes.remove(link)?.invoke()
                NotificationManagerCompat.from(this).cancel(pairId(link))
            }
            ACTION_TURN_OFF -> {
                ReceivePrefs(this).background = false
                ReceiveWidget.refresh(this)
            }
        }
        settle()
        return START_STICKY
    }

    /** Pairings showing a code: the channel's id and how to decline it. */
    private val pairCodes = java.util.concurrent.ConcurrentHashMap<Long, () -> Unit>()

    /** v3 pairing (`SPEC.md` §6): the code stays up until the pairing ends. */
    private fun onV3(event: org.bledrop.V3Event) {
        when (event) {
            is org.bledrop.V3Event.PairCode -> {
                pairCodes[event.link] = event.decline
                val text = getString(R.string.v3_pair_body, event.code, event.from)
                show(
                    pairId(event.link),
                    NotificationCompat.Builder(this, CHANNEL_ASK)
                        .setSmallIcon(R.drawable.ic_sidepass)
                        .setContentTitle(getString(R.string.v3_pair_title, event.from))
                        .setContentText(text)
                        .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                        .setOngoing(true)
                        .setTimeoutAfter(120_000)
                        .addAction(0, getString(android.R.string.cancel), toService(pairId(event.link), Intent(ACTION_V3_DECLINE).putExtra(EXTRA_ID, event.link)))
                        .build(),
                )
            }
            is org.bledrop.V3Event.PairEnded -> {
                pairCodes.remove(event.link)
                NotificationManagerCompat.from(this).cancel(pairId(event.link))
                show(
                    NOTE_ID,
                    note(
                        getString(if (event.paired) R.string.v3_paired_title else R.string.v3_pair_failed_title, event.from),
                        getString(if (event.paired) R.string.v3_paired_body else R.string.v3_pair_failed_body),
                    ),
                )
            }
        }
    }

    /** The receiver while it runs, and whether [quiet] wants it off the air for now. */
    @Volatile private var radio: V3Peripheral? = null
    @Volatile private var radioOff = false

    /** Radio changes one at a time, in order: a stop never lands inside a start. */
    private val radioLock = Mutex()

    /** Whether the radio is on the air. Changed only holding [radioLock]. */
    private var radioLive = false

    /** Runs while [mode] says so, and stops itself the moment it does not. */
    private fun settle() {
        // A prompt on screen is a message its sender was told arrived. It keeps its minute,
        // and ask() comes back here when it is answered.
        if (!settleRadio()) return
        try {
            val type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            ServiceCompat.startForeground(this, STATE_ID, state(getString(R.string.receive_starting)), type)
        } catch (e: Exception) {
            // Android refuses a foreground start it did not expect, such as a restart in the background.
            Log.w(TAG, "cannot run in the foreground: $e")
            leave()
            return
        }
        if (receiving == null) receiving = scope.launch { receive() }
        changed?.invoke()
    }

    /**
     * The radio's part of [settle]: off the air, back on, or receiving ended. False when
     * receiving is not wanted now, so there is nothing more to settle.
     */
    private fun settleRadio(): Boolean =
        when (radioStep(on = mode(this) == ReceiveMode.On, busy = waiting != null || fetching > 0, off = radioOff)) {
            RadioStep.Leave -> { leave(); false }
            RadioStep.Quiet -> { quiet(); false }
            // Back in time for a prompt still up: the phone is found and takes messages again.
            RadioStep.Again -> { loud(); true }
            RadioStep.Run -> true
        }

    /**
     * Receiving is off but a prompt or a fetch still runs: the phone stops being found and
     * stops taking messages now, not when they end. A message taken then would be told it
     * arrived, and even opened, and then go unseen, since nothing is asked once they end.
     */
    private fun quiet() {
        radioOff = true
        applyRadio()
    }

    private fun loud() {
        radioOff = false
        applyRadio()
    }

    /**
     * Brings the radio to what [radioOff] says now, under [radioLock], so changes made in
     * quick succession end in the last one. A start that fails says so, as Bluetooth off.
     */
    private fun applyRadio() {
        val recv = radio ?: return
        scope.launch {
            radioLock.withLock {
                if (radio !== recv) return@withLock
                val want = !radioOff
                if (want == radioLive) return@withLock
                val text = if (want) {
                    try {
                        withContext(Dispatchers.IO) { recv.start() }
                        radioLive = true
                        receiver?.let { getString(R.string.receive_as, it.first, it.second) }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Log.w(TAG, "could not receive again: $e")
                        radioOff = true
                        getString(R.string.receive_bluetooth_off)
                    }
                } else {
                    try {
                        withContext(Dispatchers.IO) { recv.stop() }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        // Off the air or not, the next start begins with a stop of its own.
                        Log.w(TAG, "could not pause receiving: $e")
                    }
                    radioLive = false
                    getString(R.string.receive_paused)
                }
                // The service may have ended meanwhile: its notification is gone and stays gone.
                if (radio !== recv) return@withLock
                if (text != null) show(STATE_ID, state(text))
                changed?.invoke()
            }
        }
    }

    private fun leave() {
        receiving?.cancel()
        receiving = null
        radioOff = false
        waiting?.answer?.complete(Tap.Ignore)
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private suspend fun receive() {
        var recv: V3Peripheral? = null
        try {
            val name = ReceiverIdentity.name()
            recv = V3Peripheral(this, name, pairs, ::onV3)
            radioLock.withLock {
                withContext(Dispatchers.IO) { recv.start() }
                radio = recv
                radioLive = true
            }
            // What it should be now, not what an earlier receiver was left at: a pause asked
            // for while it started, or one left by a failed restart before Bluetooth came back.
            // Only the radio: the service is in the foreground already, and asking again from
            // the background could be refused.
            settleRadio()
            // It may have ended the service: then nothing more is shown.
            currentCoroutineContext().ensureActive()
            // What senders name this phone by: the first 8 hex of INFO's `device_id`.
            val shown = pairs.deviceId.take(8)
            receiver = name to shown
            changed?.invoke()
            show(STATE_ID, state(getString(R.string.receive_as, name, shown)))
            for (incoming in recv.messages) {
                try {
                    ask(incoming)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // One bad message never stops the receiver.
                    Log.w(TAG, "dropped one arrival: $e")
                }
                if (mode(this@ReceiveService) != ReceiveMode.On) settle()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "not receiving: $e")
            receiver = null
            changed?.invoke()
            show(STATE_ID, state(getString(R.string.receive_bluetooth_off)))
        } finally {
            // Under the lock, so a start in flight finishes first and is then undone, not after.
            withContext(NonCancellable) {
                radioLock.withLock {
                    radio = null
                    radioLive = false
                    recv?.stop()
                }
            }
        }
    }

    /**
     * One arrival at a time. The receiver's channel holds two more and drops the rest, so at
     * most three wait for an answer. No answer in a minute is Ignore.
     */
    private suspend fun ask(incoming: Incoming) {
        // A v3 offer not handed to a fetch lets its CoC go (`SPEC.md` §8.6).
        var fetches = false
        try {
            askOnce(incoming) { fetches = true }
        } finally {
            if (!fetches) (incoming as? Incoming.Transfer)?.offer?.v3?.coc?.close()
        }
    }

    private suspend fun askOnce(incoming: Incoming, handedOff: () -> Unit) {
        // A v3 offer that waited behind other prompts until its sender stopped serving it has
        // nothing left to fetch.
        if (incoming is Incoming.Transfer && incoming.offer.v3.expired) {
            Log.i(TAG, "v3 files offer waited too long; not shown")
            return
        }
        val arrival = arrival(incoming)
        val prompt = presentPrompt(words, arrival)
        if (arrival is Arrival.Transfer && !prompt.canAccept) {
            show(NOTE_ID, note(prompt.title, prompt.lines.joinToString("\n")))
            return
        }
        val auto = (incoming as? Incoming.Transfer)?.offer?.v3?.let { pairs.autoAccepts(it.senderId) }
        val tap = if (prompt.canAccept && auto != null) {
            // Auto-accept (SPEC.md §8.5): no prompt, as a tap on Accept. Saved says so.
            Log.i(TAG, "auto-accept files from $auto")
            Tap.Copy
        } else {
            val wait = Waiting(++asked, arrival, CompletableDeferred())
            waiting = wait
            show(ASK_ID, asking(prompt, wait.id))
            try {
                withTimeoutOrNull(ASK_FOR_MS) { wait.answer.await() } ?: Tap.Ignore
            } finally {
                waiting = null
                NotificationManagerCompat.from(this).cancel(ASK_ID)
            }
        }
        if (tap != Tap.Copy) return
        if (incoming is Incoming.Transfer) {
            // On its own, so a fetch that takes minutes does not hold up the next arrival's prompt.
            fetching++
            handedOff()
            scope.launch {
                try {
                    accept(incoming, arrival as Arrival.Transfer)
                } finally {
                    // However it ended, the offer's CoC is let go.
                    incoming.offer.v3.coc?.close()
                    fetching--
                    settle()
                }
            }
            return
        }
        val clip = ClipData.newPlainText("Sidepass", incoming.message.payload.body)
        if (incoming is Incoming.Secret) {
            // Android 13 and later show what was copied unless the clip says it is sensitive.
            clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        }
        getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
        val copied = if (incoming is Incoming.Secret) R.string.copied_secret else R.string.copied
        show(NOTE_ID, note(getString(copied), getString(R.string.from_sender, quoted(arrival.from))))
    }

    /** Accept on a v3 files offer: fetch, check, then save. */
    private suspend fun accept(incoming: Incoming.Transfer, arrival: Arrival.Transfer) {
        val offer = incoming.offer
        val v3 = offer.v3
        val from = quoted(arrival.from)
        show(NOTE_ID, fetching(from, null))
        // A long fetch must not stall when the screen goes off.
        val awake = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "sidepass:receive")?.apply { setReferenceCounted(false) }
        try {
            runCatching { awake?.acquire(6 * 60 * 60 * 1000L) }
            if (v3.expired) {
                show(NOTE_ID, note(getString(R.string.transfer_failed), getString(R.string.offer_expired, from)))
                return
            }
            val names = offer.items.map { reducedName(it.name) }
            if (names.isEmpty() || names.any { it == null } || names.toSet().size != names.size) {
                show(NOTE_ID, note(getString(R.string.transfer_refused), getString(R.string.unsafe_name, from)))
                return
            }
            val sink = DownloadsSink(names.filterNotNull())
            var shownAt = 0L
            val progress = { done: Long, total: Long ->
                val now = SystemClock.elapsedRealtime()
                if (now - shownAt >= 500) {
                    shownAt = now
                    show(NOTE_ID, fetching(from, done to total))
                }
            }
            withContext(Dispatchers.IO) { acceptV3Files(v3, sink, progress) }
            val count = names.size
            show(NOTE_ID, note(resources.getQuantityString(R.plurals.saved_files, count, count), getString(R.string.saved_in, sink.folder, from)))
        } catch (e: CancellationException) {
            // The service is going away: an ongoing "Receiving" must not stay behind it.
            NotificationManagerCompat.from(this).cancel(NOTE_ID)
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "transfer failed: $e")
            show(NOTE_ID, note(getString(R.string.transfer_failed), getString(R.string.transfer_failed_body)))
        } finally {
            runCatching { awake?.release() }
        }
    }

    /**
     * Files on their way in. On Android 10 and later that is Downloads/Sidepass through
     * MediaStore: each file is written as pending, which hides it, and published only once
     * the whole transfer has checked out. MediaStore alone picks the path, so a name cannot
     * leave the folder or follow a link out of it. Older versions get the app's own
     * Downloads folder, written under temporary names first.
     */
    private inner class DownloadsSink(private val names: List<String>) : FileSink {
        private val pending = ArrayList<Uri>()
        val folder: String = "Downloads/Sidepass"

        override fun open(index: Int, item: TransferItem): OutputStream {
            val name = names[index]
            val type = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, type ?: "application/octet-stream")
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/Sidepass")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: error("cannot create $name")
            pending += uri
            return contentResolver.openOutputStream(uri) ?: error("cannot write $name")
        }

        override fun publish() {
            for (uri in pending) {
                contentResolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
            }
            pending.clear()
        }

        override fun discard() {
            pending.forEach { runCatching { contentResolver.delete(it, null, null) } }
        }
    }

    private fun arrival(incoming: Incoming): Arrival {
        val message = incoming.message
        val body = message.payload.body
        return when (incoming) {
            is Incoming.Transfer -> {
                val offer = incoming.offer
                val url = offer.at.firstOrNull { it.via == "http" && !it.url.isNullOrEmpty() }?.url
                Arrival.Transfer(
                    from = message.from,
                    items = offer.items.map { Arrival.Transfer.Item(it.name, it.size) },
                    source = when (url?.let(BulkUrls::classifyBulkHttpUrl)) {
                        BulkUrlDecision.LOCAL_CONFIRM -> Arrival.Transfer.Source.LocalNetwork(url)
                        else -> if (offer.v3.coc != null) Arrival.Transfer.Source.Bluetooth else Arrival.Transfer.Source.Unusable
                    },
                    // An offer that came ANON carries no key.
                    senderKey = offer.senderId.takeIf { it.isNotEmpty() }?.let(::shownId),
                )
            }
            is Incoming.Secret -> Arrival.Secret(
                from = message.from,
                length = body.codePointCount(0, body.length),
                senderKey = incoming.meta.senderId.takeIf { it.isNotEmpty() }?.let(::shownId),
            )
            is Incoming.Classical -> linkOrText(message, trustedKey = null)
            is Incoming.Link -> linkOrText(message, incoming.link.senderId)
        }
    }

    private fun answer(id: Int, tap: Tap) {
        waiting?.takeIf { it.id == id }?.answer?.complete(tap)
    }

    /** The link the prompt [id] is about, once: asking for it answers the prompt with Open. */
    private fun takeLink(id: Int): String? {
        val wait = waiting?.takeIf { it.id == id } ?: return null
        val link = wait.arrival as? Arrival.Link ?: return null
        return link.url.takeIf { wait.answer.complete(Tap.Open) }
    }

    private fun show(id: Int, notification: Notification) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED && Build.VERSION.SDK_INT >= 33
        ) {
            return
        }
        NotificationManagerCompat.from(this).notify(id, notification)
    }

    private fun state(text: String): Notification =
        NotificationCompat.Builder(this, CHANNEL_STATE)
            .setSmallIcon(R.drawable.ic_sidepass)
            .setContentTitle(getString(R.string.receive_title))
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(
                PendingIntent.getActivity(this, 0, Intent(this, HomeActivity::class.java), PendingIntent.FLAG_IMMUTABLE),
            )
            .apply {
                if (ReceivePrefs(this@ReceiveService).background) {
                    addAction(0, getString(R.string.turn_off), toService(1, Intent(ACTION_TURN_OFF)))
                }
            }
            .build()

    /** An accepted transfer arriving, [from] a sender [quoted]. [progress] is (fetched, total), or null before the first byte. */
    private fun fetching(from: String, progress: Pair<Long, Long>?): Notification =
        NotificationCompat.Builder(this, CHANNEL_ASK)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setOngoing(true)
            // The system's own download icon: it animates while the notification is up.
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(getString(R.string.receiving_from, from))
            .setContentText(progress?.let { (done, total) -> getString(R.string.progress_of, bytes(done), bytes(total)) } ?: getString(R.string.keep_radios_on))
            .setProgress(1000, progress?.let { (done, total) -> if (total > 0) (done * 1000 / total).toInt() else 0 } ?: 0, progress == null)
            .build()

    /** The outcome of an answer. It uses the prompt's channel so that a failure is not missed. */
    private fun note(title: String, text: String): Notification =
        NotificationCompat.Builder(this, CHANNEL_ASK)
            .setOnlyAlertOnce(true)
            .setSmallIcon(R.drawable.ic_sidepass)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setTimeoutAfter(NOTE_FOR_MS)
            .build()

    private fun asking(prompt: Prompt, id: Int): Notification {
        val text = prompt.lines.joinToString("\n")
        val ignore = toService(id * 4 + 2, Intent(ACTION_ANSWER).putExtra(EXTRA_ID, id))
        return NotificationCompat.Builder(this, CHANNEL_ASK)
            .setSmallIcon(R.drawable.ic_sidepass)
            .setContentTitle(prompt.title)
            .setContentText(prompt.lines.first())
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setTimeoutAfter(ASK_FOR_MS)
            // Android would add its own "Open link" chip, which opens without answering the prompt.
            .setAllowSystemGeneratedContextualActions(false)
            .setDeleteIntent(ignore)
            .addAction(0, getString(R.string.ignore), ignore)
            .apply {
                if (prompt.canAccept) {
                    val accept = Intent(ACTION_ANSWER).putExtra(EXTRA_ID, id).putExtra(EXTRA_COPY, true)
                    addAction(0, getString(R.string.accept), toService(id * 4 + 3, accept))
                }
                if (prompt.canCopy) {
                    val copy = toService(id * 4 + 3, Intent(ACTION_ANSWER).putExtra(EXTRA_ID, id).putExtra(EXTRA_COPY, true))
                    addAction(0, getString(R.string.copy), copy)
                    // A link that opens only because its sender is trusted opens from its own button alone.
                    if (prompt.openExplicit) setContentIntent(copy)
                }
                if (prompt.canOpen) {
                    val open = Intent(this@ReceiveService, OpenLinkActivity::class.java).putExtra(EXTRA_ID, id)
                    addAction(
                        0,
                        getString(R.string.open),
                        PendingIntent.getActivity(this@ReceiveService, id * 4 + 4, open, PendingIntent.FLAG_IMMUTABLE),
                    )
                }
            }
            .build()
    }

    private fun toService(code: Int, intent: Intent): PendingIntent = PendingIntent.getService(
        this,
        code,
        intent.setClass(this, ReceiveService::class.java),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    companion object {
        private const val TAG = "SidepassReceive"
        private const val CHANNEL_STATE = "receiving"
        private const val CHANNEL_ASK = "incoming"
        private const val STATE_ID = 1
        private const val ASK_ID = 2
        private const val NOTE_ID = 3
        /** Each pairing's code has its own notification, so one ending never takes another's code away. */

        /** Far above the ask prompts' ids and request codes (`id * 4 + 3`), and one per link. */
        private const val PAIR_IDS_FROM = 1_000_000_000

        private fun pairId(link: Long): Int = PAIR_IDS_FROM + (link % PAIR_IDS_FROM).toInt()
        private const val ASK_FOR_MS = 60_000L
        private const val NOTE_FOR_MS = 60_000L
        private const val ACTION_ANSWER = "org.bledrop.app.ANSWER"
        private const val ACTION_TURN_OFF = "org.bledrop.app.TURN_OFF"
        private const val ACTION_V3_DECLINE = "org.bledrop.app.V3_DECLINE"
        private const val EXTRA_COPY = "copy"
        const val EXTRA_ID = "id"

        /** Android 12 and later ask the user for these. Older versions grant advertising at install. */
        val PERMISSIONS: List<String> =
            if (Build.VERSION.SDK_INT >= 31) {
                listOf(Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT)
            } else {
                emptyList()
            }

        /** The home screen is in front. Main thread only, like everything here. */
        var inFront = false

        /** Name and key while the advertisement is up. */
        var receiver: Pair<String, String>? = null
            private set

        /** Told when [receiver] or the running state changes, for the home screen. */
        var changed: (() -> Unit)? = null

        private var live: ReceiveService? = null

        fun mode(context: Context, background: Boolean = ReceivePrefs(context).background): ReceiveMode {
            return receiveMode(
                background = background,
                inFront = inFront,
                permitted = PERMISSIONS.all {
                    ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
                },
                canNotify = canAsk(context),
            )
        }

        /** Notifications are on, and the channel the prompts use has not been silenced or blocked. */
        private fun canAsk(context: Context): Boolean {
            val manager = NotificationManagerCompat.from(context)
            if (!manager.areNotificationsEnabled()) return false
            val channel = manager.getNotificationChannel(CHANNEL_ASK) ?: return true
            return channel.importance >= NotificationManager.IMPORTANCE_DEFAULT
        }

        /** Starts or stops the service to match [mode]. Call it whenever an input of [mode] changes. */
        fun sync(context: Context) {
            if (mode(context) == ReceiveMode.On) {
                try {
                    ContextCompat.startForegroundService(context, Intent(context, ReceiveService::class.java))
                } catch (e: IllegalStateException) {
                    Log.w(TAG, "cannot start from here: $e")
                }
            } else {
                live?.settle()
            }
            ReceiveWidget.refresh(context)
        }

        fun takeLink(id: Int): String? = live?.takeLink(id)
    }
}
