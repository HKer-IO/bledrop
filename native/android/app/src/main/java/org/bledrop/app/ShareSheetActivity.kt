package org.bledrop.app

import android.app.Activity
import androidx.core.app.NotificationManagerCompat
import android.content.pm.PackageManager
import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.content.ActivityNotFoundException
import android.content.ClipDescription
import android.content.Context
import android.content.Intent
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.InputType
import android.transition.ChangeBounds
import android.transition.Fade
import android.transition.TransitionManager
import android.transition.TransitionSet
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.accessibility.AccessibilityManager
import android.view.animation.OvershootInterpolator
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.ImageView
import android.widget.TextView
import androidx.activity.addCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.isInvisible
import androidx.core.view.isVisible
import androidx.core.view.updatePadding
import androidx.core.widget.doAfterTextChanged
import androidx.lifecycle.lifecycleScope
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import com.google.android.material.button.MaterialButton
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import org.bledrop.share.BleRadio
import org.bledrop.share.LastPc
import org.bledrop.share.Pc
import org.bledrop.share.PcKey
import org.bledrop.share.Radio
import org.bledrop.share.RadioProblem
import org.bledrop.share.ShareSession
import org.bledrop.share.SharePreview
import org.bledrop.share.ShareTimings
import org.bledrop.share.ShareUiState
import org.bledrop.share.Shared

class ShareWiring(
    val radio: Radio,
    val lastPc: LastPc,
    val timings: ShareTimings,
    val shared: Shared,
    /** Tells the radio that the system will not show the permission dialog again. */
    val permissionRefused: () -> Unit = {},
)

fun bluetoothWiring(activity: Activity, intent: Intent): ShareWiring {
    val app = activity.applicationContext
    val radio = BleRadio(
        activity,
        v3Pairs = org.bledrop.V3Pairs(app),
        askCode = { name, again -> askPairCode(activity, secretCodeQuestion(AndroidWords(activity), name, again)) },
    )
    val timings = ShareTimings().let { it.copy(cancelWindow = timeToAct(activity, it.cancelWindow)) }
    return ShareWiring(radio, PrefsLastPc(activity), timings, shared(activity, intent), radio::permissionRefused)
}

/** With this extra set, the text of a share opens as a secret whatever it looks like, and is not taken for files. */
const val EXTRA_SECRET = "org.bledrop.app.SECRET"

/** With this extra set and no text, the sheet opens on its field, to type what to send. */
const val EXTRA_TYPE = "org.bledrop.app.TYPE"

/** Debug builds: Send once the last PC is picked and looking is done, with times in the log. */
const val EXTRA_BENCH_SEND = "org.bledrop.app.BENCH_SEND"

/** Debug builds, with [EXTRA_BENCH_SEND]: this key (hex) is made the last PC first. */
const val EXTRA_BENCH_TO = "org.bledrop.app.BENCH_TO"

/** Debug builds, with [EXTRA_BENCH_SEND]: send as if unpaired (ANON v3). */
const val EXTRA_BENCH_ANON = "org.bledrop.app.BENCH_ANON"

/** Password managers set this on what they copy or share, on Android 13 and up. `ClipDescription.EXTRA_IS_SENSITIVE`. */
private const val EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE"

fun flaggedSensitive(clip: ClipDescription?): Boolean = clip?.extras?.getBoolean(EXTRA_IS_SENSITIVE) == true

/**
 * What [intent] shares. Text opens as the sheet's guess of what it is. Flagged text opens as a
 * secret, and one the secret envelope refuses is refused and not sent as text.
 */
fun shared(context: Context, intent: Intent): Shared {
    val marked = intent.getBooleanExtra(EXTRA_SECRET, false)
    val files = if (marked) emptyList() else sharedUris(intent)
    if (files.isNotEmpty()) return Shared.Files(UriFiles(context, files))
    val chosen = if (intent.hasExtra(EXTRA_SECRET)) marked else null
    return textShared(sharedText(intent), chosen, flaggedSensitive(intent.clipData?.description))
}

/**
 * [text] as it opens. [chosen] is what the lock was left at before an edit, and it wins over
 * any guess: text unlocked, then edited and left as it was, stays text even when a password
 * manager flagged it or it looks like a password. With no choice, it opens as guessed.
 */
fun textShared(text: CharSequence?, chosen: Boolean?, flagged: Boolean): Shared = when (chosen) {
    true -> Shared.Secret(text)
    false -> Shared.Text(text)
    null -> Shared.text(text, flagged)
}

/** [window], or longer for someone who has told Android they need more time to read and act. */
private fun timeToAct(context: Context, window: Duration): Duration {
    val manager = context.getSystemService(AccessibilityManager::class.java) ?: return window
    val content = AccessibilityManager.FLAG_CONTENT_CONTROLS or AccessibilityManager.FLAG_CONTENT_TEXT
    return manager.getRecommendedTimeoutMillis(window.inWholeMilliseconds.toInt(), content).milliseconds
}

fun sharedText(intent: Intent): CharSequence? = when (intent.action) {
    Intent.ACTION_SEND -> intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
    Intent.ACTION_PROCESS_TEXT -> intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)
    else -> null
}

/**
 * The files a share carries. A text share stays text even when the sharing app attaches a
 * picture of it. Only content URIs count: this activity is exported, and a file path handed
 * in by another app could name this app's own private files.
 */
@Suppress("DEPRECATION")
fun sharedUris(intent: Intent): List<Uri> {
    if (intent.type == "text/plain" && !intent.getCharSequenceExtra(Intent.EXTRA_TEXT).isNullOrBlank()) return emptyList()
    val streams = when (intent.action) {
        Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
        Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty().filterNotNull()
        else -> emptyList()
    }
    return streams.filter { it.scheme == "content" }
}

/** The share target: a bottom sheet over the sharing app that shows one [ShareSession]. */
class ShareSheetActivity : AppCompatActivity() {
    private var session: ShareSession? = null
    private var painting: Job? = null
    private var tapCloses = false

    /** The kind the header last showed, so a flip of it can be told from a first showing. */
    private var headerKind: Screen.Header.Kind? = null

    private var permissionRefused: () -> Unit = {}

    /** The field is up in place of a share. Nothing is being looked for or sent. */
    private var editing = false

    /** A permission dialog, the Bluetooth prompt or Settings is up, so leaving the foreground is not leaving. */
    private var fixing = false

    private val askPermission =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
            // Android answers a request it will not show with a plain denial. No rationale
            // after a denial is the only sign that the dialog is gone for good.
            if (granted.values.any { !it } && BleRadio.PERMISSIONS.none(::shouldShowRequestPermissionRationale)) {
                permissionRefused()
            }
            fixed()
        }
    private val askNotifications =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { fixing = false }
    private val askSystem =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { fixed() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Restored after process death: the share may already have gone out, so never send again.
        if (savedInstanceState != null) {
            finish()
            return
        }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        setContentView(R.layout.sheet_share)
        val scrim = findViewById<View>(R.id.scrim)
        val sheet = findViewById<View>(R.id.sheet)
        val bottom = sheet.paddingBottom
        ViewCompat.setOnApplyWindowInsetsListener(scrim) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            val keyboard = insets.getInsets(WindowInsetsCompat.Type.ime())
            scrim.updatePadding(top = bars.top, left = bars.left, right = bars.right)
            sheet.updatePadding(bottom = bottom + maxOf(bars.bottom, keyboard.bottom))
            insets
        }
        // The status bar sits over the dimmed app behind, the navigation bar over the sheet.
        val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        WindowCompat.getInsetsController(window, window.decorView).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = !night
        }
        ViewCompat.setAccessibilityHeading(findViewById(R.id.title), true)
        ViewCompat.setAccessibilityDelegate(findViewById(R.id.headerLock), SaidAsButton)
        // Leaving goes through close(), never finish(): finish() would cancel a write in
        // progress. run() returning is what finishes.
        // A tap outside the field is too easy to make to throw away what was typed.
        scrim.setOnClickListener { session?.close() }
        onBackPressedDispatcher.addCallback(this) { if (editing) cancelEdit() else session?.close() }
        val edit = findViewById<EditText>(R.id.edit)
        val send = findViewById<View>(R.id.editSend)
        edit.doAfterTextChanged { send.isEnabled = !it.isNullOrBlank() }
        send.setOnClickListener { sendEdited() }
        findViewById<View>(R.id.editCancel).setOnClickListener { cancelEdit() }
        for (id in listOf(R.id.headerIcon, R.id.headerText, R.id.headerEdit)) findViewById<View>(id).setOnClickListener { edit() }
        ViewCompat.setAccessibilityDelegate(findViewById(R.id.headerEdit), SaidAsButton)
        begin(intent)
    }

    // A share that would start the task this sheet is already on top of arrives here, and
    // only because the manifest says singleTop. Otherwise Android drops it and leaves the old
    // text on screen.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        begin(intent)
    }

    /**
     * Starts the share [intent] carries and shows it. The newer share wins: a session still
     * running closes, whether it is an earlier one of this sheet or that of a sheet underneath,
     * which this translucent one never stops. A write it has in flight still finishes.
     */
    private fun begin(intent: Intent) {
        if (intent.getBooleanExtra(EXTRA_TYPE, false) && sharedText(intent).isNullOrBlank() && sharedUris(intent).isEmpty()) {
            leaveSession()
            fixing = false
            showEditor("", secret = false)
            return
        }
        showEditor(null)
        val bench = applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0 &&
            intent.getBooleanExtra(EXTRA_BENCH_SEND, false)
        // Benches: `EXTRA_BENCH_TO` (a key in hex) is made the last PC, as the iPhone's -share_to.
        if (bench) intent.getStringExtra(EXTRA_BENCH_TO)?.let { PcKey.parseHex(it) }?.let { PrefsLastPc(this).save(Pc("bench", it)) }
        // Benches: `EXTRA_BENCH_ANON` sends as if unpaired, to try ANON with paired devices.
        org.bledrop.V3Sender.benchAnon = bench && intent.getBooleanExtra(EXTRA_BENCH_ANON, false)
        val started = System.nanoTime()
        var benchSent = false
        val wiring = shareWiring(this, intent)
        // Sent closes itself, which would cut a screen reader off mid-sentence. For one, it waits for Done.
        val reader = getSystemService(AccessibilityManager::class.java)?.isTouchExplorationEnabled == true
        val timings = if (reader) wiring.timings.copy(sentLinger = Duration.INFINITE) else wiring.timings
        val session = ShareSession(wiring.radio, wiring.lastPc, wiring.shared, senderName(), timings)
        // Before the close: the older run() can return inside it, and must see it was replaced.
        this.session = session
        live?.close()
        live = session
        permissionRefused = wiring.permissionRefused
        fixing = false
        headerKind = null
        painting?.cancel()
        val words = AndroidWords(this)
        painting = lifecycleScope.launch {
            var shown: ShareUiState? = null
            combine(session.state, session.card, ::Pair).collect { (state, card) ->
                if (bench) {
                    android.util.Log.i("bledrop", "share +${(System.nanoTime() - started) / 1_000_000} state $state")
                    // Send, once the last PC is picked and looking is done, as the iPhone's -share_send.
                    if (state is ShareUiState.Pick && state.chosen != null && !state.stillLooking && !benchSent) {
                        benchSent = true
                        session.send()
                    }
                }
                show(present(words, state, card, reader))
                val edits = canEdit(state, card.preview)
                for (id in listOf(R.id.headerIcon, R.id.headerText)) findViewById<View>(id).isClickable = edits
                findViewById<View>(R.id.headerEdit).isVisible = edits
                if (state is ShareUiState.Offered && shown !is ShareUiState.Offered) leaveToNotification(session)
                shown = state
            }
        }
        // A file send reports in a notification, so ask for those before there is one to show.
        if (wiring.shared is Shared.Files && wiring.shared.files.problem == null && Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            fixing = true
            askNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
        lifecycleScope.launch {
            session.run()
            if (this@ShareSheetActivity.session !== session) return@launch
            finish()
        }
    }

    /** Drops the share on screen without finishing the sheet. A write it has in flight still finishes. */
    private fun leaveSession() {
        val old = session
        session = null
        painting?.cancel()
        old?.close()
        if (live === old) live = null
    }

    /** A tap on the header: the share stops and its text opens in the field. A secret opens as dots. */
    private fun edit() {
        val session = session ?: return
        // Read at the tap: the cancel window may have run out since the header was drawn.
        if (!canEdit(session.state.value, session.card.value.preview)) return
        val secret = session.card.value.preview is SharePreview.Secret
        // Kept on the share itself: Cancel starts it again, and it comes back as the lock left it,
        // a secret or, once unlocked, plain text (not guessed a secret again).
        intent.putExtra(EXTRA_SECRET, secret)
        leaveSession()
        showEditor(sharedText(intent)?.toString().orEmpty(), secret)
    }

    /** [text] in the field with the keyboard up, or with null the field put away and emptied. */
    private fun showEditor(text: String?, secret: Boolean = false) {
        editing = text != null
        tapCloses = false
        val edit = findViewById<EditText>(R.id.edit)
        findViewById<View>(R.id.editor).isVisible = editing
        for (id in listOf(R.id.content, R.id.buttons, R.id.footnote)) findViewById<View>(id).isVisible = !editing
        val keyboard = getSystemService(InputMethodManager::class.java)
        if (text == null) {
            edit.text.clear()
            keyboard?.hideSoftInputFromWindow(edit.windowToken, 0)
            return
        }
        edit.tag = secret
        // An edit is saved and the share goes on. A field that opened empty has nothing to go back to.
        findViewById<MaterialButton>(R.id.editSend).setText(if (text.isEmpty()) R.string.send else R.string.save)
        edit.inputType = InputType.TYPE_CLASS_TEXT or
            if (secret) InputType.TYPE_TEXT_VARIATION_PASSWORD
            else InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        edit.setText(text)
        edit.setSelection(edit.text.length)
        edit.requestFocus()
        // Through the window, which waits for focus: on a sheet that opens on its field there is none yet.
        WindowCompat.getInsetsController(window, edit).show(WindowInsetsCompat.Type.ime())
    }

    /** The edit is dropped and the share goes on as it was. With nothing shared yet, the sheet closes. */
    private fun cancelEdit() {
        if (sharedText(intent).isNullOrBlank()) finish() else begin(intent)
    }

    /** What is in the field becomes the share. What was a secret stays one, and the rest is guessed again. */
    private fun sendEdited() {
        val edit = findViewById<EditText>(R.id.edit)
        val text = edit.text.toString()
        if (text.isBlank()) return
        edit.feel(Haptic.Tap)
        val secret = edit.tag == true || intent.getBooleanExtra(EXTRA_SECRET, false)
        val edited = Intent(intent)
            .setAction(Intent.ACTION_SEND)
            .setType("text/plain")
            .putExtra(Intent.EXTRA_TEXT, text)
        // New text: a secret stays one, and anything else is guessed again, whatever the app
        // that shared the old text flagged.
        if (secret) edited.putExtra(EXTRA_SECRET, true) else edited.removeExtra(EXTRA_SECRET)
        edited.clipData = null
        edited.removeExtra(EXTRA_TYPE)
        edited.removeExtra(Intent.EXTRA_PROCESS_TEXT)
        edited.removeExtra(Intent.EXTRA_STREAM)
        setIntent(edited)
        begin(edited)
    }

    /**
     * Once the files are offered, the notification carries the rest, as a browser's download
     * does. The sheet steps aside after a moment to read it. With notifications blocked it
     * stays, since it is then the only place the outcome can show.
     */
    private fun leaveToNotification(session: ShareSession) {
        if (!NotificationManagerCompat.from(this).areNotificationsEnabled()) return
        lifecycleScope.launch {
            delay(OFFERED_LINGER_MS)
            if (this@ShareSheetActivity.session === session && session.state.value is ShareUiState.Offered) session.close()
        }
    }

    override fun onStop() {
        super.onStop()
        if (isChangingConfigurations || fixing) return
        // What is typed may be a secret, so it does not wait in a sheet nobody is looking at.
        if (editing) finish() else session?.close()
    }

    override fun onDestroy() {
        super.onDestroy()
        if (live === session) live = null
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (!tapCloses) return super.dispatchTouchEvent(event)
        if (event.actionMasked == MotionEvent.ACTION_UP) session?.close()
        return true
    }

    private fun tapped(tap: Screen.Tap) {
        val session = session ?: return
        when (tap) {
            Screen.Tap.Send -> session.send()
            Screen.Tap.ChangePc -> session.changePc()
            Screen.Tap.Retry -> session.retry()
            Screen.Tap.Close -> session.close()
            Screen.Tap.Fix -> when ((session.state.value as? ShareUiState.Blocked)?.problem) {
                RadioProblem.PermissionMissing -> {
                    fixing = true
                    askPermission.launch(BleRadio.PERMISSIONS.toTypedArray())
                }
                RadioProblem.PermissionRefused -> leaveFor(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)),
                )
                RadioProblem.BluetoothOff -> leaveFor(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE))
                RadioProblem.LocationOff -> leaveFor(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
                null -> session.retry()
            }
        }
    }

    private fun leaveFor(system: Intent) {
        fixing = true
        try {
            askSystem.launch(system)
        } catch (e: ActivityNotFoundException) {
            fixed()
        } catch (e: SecurityException) {
            fixed()
        }
    }

    private fun fixed() {
        fixing = false
        session?.retry()
    }

    private fun senderName(): String =
        Settings.Global.getString(contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL

    private fun show(screen: Screen) {
        val sheet = findViewById<ViewGroup>(R.id.sheet)
        // Not the first screen: that one arrives with the sheet itself.
        if (sheet.isLaidOut) {
            val morph = TransitionSet().addTransition(ChangeBounds()).addTransition(Fade()).setDuration(MORPH_MS)
            TransitionManager.beginDelayedTransition(findViewById(R.id.scrim), morph)
        }
        tapCloses = screen.tapCloses
        // Posted, because the first screen is shown before the sheet is in a window, where a view cannot be felt.
        screen.haptic?.let { sheet.post { sheet.feel(it) } }
        findViewById<View>(R.id.header).isVisible = screen.header != null
        screen.header?.let {
            findViewById<ImageView>(R.id.headerIcon).setImageResource(
                when (it.kind) {
                    Screen.Header.Kind.Link -> R.drawable.ic_link
                    Screen.Header.Kind.Text -> R.drawable.ic_text
                    Screen.Header.Kind.Files -> R.drawable.ic_file
                    Screen.Header.Kind.Secret -> R.drawable.ic_key
                },
            )
            findViewById<TextView>(R.id.headerTitle).text = it.title
            findViewById<TextView>(R.id.headerDetail).text = it.detail
            showLock(it.lock, flipped = headerKind != null && headerKind != it.kind)
            headerKind = it.kind
        }
        // With the drawing above them the words sit under it, centred. Without it they read as a notice.
        val linked = screen.link != null
        val along = if (linked) Gravity.CENTER_HORIZONTAL else Gravity.START
        findViewById<LinkView>(R.id.link).apply {
            isVisible = linked
            link = screen.link
        }
        // Set before the card shows: a screen reader says a pane's title when the pane appears.
        ViewCompat.setAccessibilityPaneTitle(findViewById(R.id.rowsCard), screen.spoken.takeIf { screen.title == null })
        text(R.id.title, screen.title).apply {
            contentDescription = screen.spoken.takeIf { screen.title != null }
            gravity = along
            setTextSize(TypedValue.COMPLEX_UNIT_SP, if (linked) 22f else 28f)
        }
        text(R.id.keyLine, screen.keyLine?.shown).apply {
            contentDescription = screen.keyLine?.spoken
            gravity = along
        }
        text(R.id.body, screen.body).gravity = along
        text(R.id.moreComing, screen.moreComing)
        text(R.id.rowsNote, screen.rowsNote)
        text(R.id.footnote, screen.footnote).gravity = if (screen.rows.isEmpty()) along else Gravity.CENTER_HORIZONTAL
        showFacts(screen.facts)
        showRows(screen.rows)
        button(R.id.secondary, screen.secondary)
        button(R.id.primary, screen.primary)
        findViewById<View>(R.id.buttons).isVisible = screen.primary != null || screen.secondary != null
    }

    /** The lock at the end of the header. [flipped]: the tap just landed, so the header shows that it changed. */
    private fun showLock(lock: Screen.Lock?, flipped: Boolean) {
        val view = findViewById<ImageView>(R.id.headerLock)
        view.isVisible = lock != null
        if (lock == null) return
        view.setImageResource(if (lock.on) R.drawable.ic_lock else R.drawable.ic_lock_open)
        view.contentDescription = lock.spoken
        view.isSelected = lock.on
        view.setOnClickListener {
            it.feel(Haptic.Tap)
            session?.sendAsSecret(!lock.on)
        }
        if (!flipped) return
        for (id in listOf(R.id.headerIcon, R.id.headerTitle, R.id.headerDetail)) {
            findViewById<View>(id).apply {
                alpha = 0f
                animate().alpha(1f).setDuration(MORPH_MS)
            }
        }
        view.scaleX = LOCK_POP
        view.scaleY = LOCK_POP
        view.animate().scaleX(1f).scaleY(1f).setInterpolator(OvershootInterpolator()).setDuration(MORPH_MS)
    }

    private fun text(id: Int, value: String?): TextView {
        val view = findViewById<TextView>(id)
        view.isVisible = value != null
        view.text = value
        return view
    }

    private fun button(id: Int, button: Screen.Button?) {
        val view = findViewById<MaterialButton>(id)
        view.isVisible = button != null
        if (button == null) return
        view.text = button.label
        view.isEnabled = button.enabled
        view.setOnClickListener { tapped(button.tap) }
    }

    private fun showFacts(facts: List<Screen.Fact>) {
        val list = findViewById<ViewGroup>(R.id.facts)
        list.isVisible = facts.isNotEmpty()
        list.removeAllViews()
        for (fact in facts) {
            val line = layoutInflater.inflate(R.layout.row_fact, list, false)
            line.findViewById<TextView>(R.id.factLabel).text = fact.label
            line.findViewById<TextView>(R.id.factValue).text = fact.value
            list.addView(line)
        }
    }

    /**
     * A row's view lives as long as its PC is listed and is found again by key, so a row that
     * arrives or a tap that moves the choice does not take focus away from the row a screen
     * reader or a keyboard is on.
     */
    private fun showRows(rows: List<Screen.Row>) {
        val list = findViewById<ViewGroup>(R.id.rows)
        findViewById<View>(R.id.rowsCard).isVisible = rows.isNotEmpty()
        val known = (0 until list.childCount).map(list::getChildAt).associateBy { it.tag }
        rows.forEachIndexed { at, row ->
            val view = known[row.key] ?: layoutInflater.inflate(R.layout.row_pc, list, false).also { it.tag = row.key }
            if (list.getChildAt(at) !== view) {
                list.removeView(view)
                list.addView(view, at)
            }
            view.findViewById<TextView>(R.id.pcFace).apply {
                text = row.face.initial
                backgroundTintList = ColorStateList.valueOf(pcColor(row.face.hue))
            }
            view.findViewById<TextView>(R.id.pcName).text = row.name
            view.findViewById<TextView>(R.id.pcKey).text = row.keyLine
            view.findViewById<TextView>(R.id.pcWarning).apply {
                isVisible = row.warning != null
                text = row.warning
            }
            view.findViewById<View>(R.id.pcChosen).isInvisible = !row.chosen
            view.contentDescription = row.spoken
            view.isSelected = row.chosen
            view.setOnClickListener { session?.choose(row.key) }
        }
        while (list.childCount > rows.size) list.removeViewAt(list.childCount - 1)
    }

    private companion object {
        /** The one share in progress in this process. Main thread only. */
        var live: ShareSession? = null

        /** Long enough to read where to accept. */
        const val OFFERED_LINGER_MS = 3000L

        /** Short enough that the sheet changes shape without holding up what comes next. */
        const val MORPH_MS = 200L

        /** The size the lock springs back from when it flips. */
        const val LOCK_POP = 0.7f
    }
}
