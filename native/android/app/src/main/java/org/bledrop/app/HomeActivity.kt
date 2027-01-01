package org.bledrop.app

import android.Manifest
import android.content.ClipboardManager
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.View
import android.widget.Button
import android.widget.TextView
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.AccessibilityDelegateCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.accessibility.AccessibilityNodeInfoCompat
import androidx.core.view.isVisible
import androidx.core.view.updatePadding
import com.google.android.material.switchmaterial.SwitchMaterial

/**
 * What the launcher opens: send files or what was copied, and see whether this phone is receiving.
 * The send itself is the share sheet, so a send from here looks and behaves like a share from
 * any other app.
 */
class HomeActivity : AppCompatActivity() {
    private val files = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { sendFiles(it) }
    private val photos =
        registerForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(50)) { sendFiles(it) }


    private val pairing by lazy { Pairing(this) }

    /** Asked for before: a refusal with no rationale then means Android will not show the dialog again. */
    private var askedBefore = false

    private val allow = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        val refusedForGood = granted.any { (permission, given) -> !given && !shouldShowRequestPermissionRationale(permission) }
        if (refusedForGood && askedBefore) {
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
        }
        askedBefore = true
        receiveChanged()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        setContentView(R.layout.activity_home)
        val home = findViewById<View>(R.id.home)
        ViewCompat.setOnApplyWindowInsetsListener(home) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            home.updatePadding(top = bars.top, left = bars.left, right = bars.right, bottom = bars.bottom)
            insets
        }
        val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        WindowCompat.getInsetsController(window, window.decorView).apply {
            isAppearanceLightStatusBars = !night
            isAppearanceLightNavigationBars = !night
        }
        ViewCompat.setAccessibilityHeading(findViewById(R.id.homeTitle), true)
        ViewCompat.setAccessibilityHeading(findViewById(R.id.receiveProblemTitle), true)

        // The clipboard is read on this tap and at no other time: reading it shows Android's
        // paste notice, and what is on it may be a secret.
        findViewById<View>(R.id.paste).setOnClickListener {
            when (val paste = copied()) {
                is Paste.Copied -> {
                    it.feel(Haptic.Tap)
                    sendCopied(paste)
                }
                is Paste.Empty -> {
                    it.feel(Haptic.Tap)
                    typeInstead()
                }
            }
        }
        // Held down, Paste leaves the clipboard alone and opens the field.
        findViewById<View>(R.id.paste).setOnLongClickListener {
            typeInstead()
            true
        }
        findViewById<View>(R.id.chooseFiles).setOnClickListener {
            it.feel(Haptic.Tap)
            files.launch(arrayOf("*/*"))
        }
        findViewById<View>(R.id.choosePhotos).setOnClickListener {
            it.feel(Haptic.Tap)
            photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
        }
        findViewById<View>(R.id.receiveFix).setOnClickListener { allowReceiving() }
        findViewById<View>(R.id.pairedDevices).setOnClickListener {
            it.feel(Haptic.Tap)
            pairing.showList()
        }
        findViewById<View>(R.id.licenses).setOnClickListener {
            startActivity(android.content.Intent(this, LicensesActivity::class.java))
        }
        findViewById<SwitchMaterial>(R.id.keepReceiving).setOnCheckedChangeListener { button, on ->
            if (!button.isPressed) return@setOnCheckedChangeListener
            keepReceiving(on)
        }
        for (id in listOf(R.id.chooseFiles, R.id.choosePhotos, R.id.paste, R.id.receiveFix, R.id.pairedDevices)) {
            ViewCompat.setAccessibilityDelegate(findViewById(id), SaidAsButton)
        }
    }

    // This phone receives while this screen is in front, and after that only if the switch says so.
    override fun onStart() {
        super.onStart()
        ReceiveService.inFront = true
        ReceiveService.changed = ::showReceiving
        val prefs = ReceivePrefs(this)
        if (prefs.askedToKeep) {
            prefs.askedToKeep = false
            keepReceiving(true)
        } else {
            receiveChanged()
        }
    }

    override fun onStop() {
        super.onStop()
        if (isChangingConfigurations) return
        ReceiveService.inFront = false
        ReceiveService.changed = null
        ReceiveService.sync(this)
    }

    private fun keepReceiving(on: Boolean) {
        ReceivePrefs(this).background = on
        if (on && ReceiveService.mode(this, background = true) != ReceiveMode.On) allowReceiving()
        receiveChanged()
    }

    private fun allowReceiving() {
        val wanted = ReceiveService.PERMISSIONS +
            if (Build.VERSION.SDK_INT >= 33) listOf(Manifest.permission.POST_NOTIFICATIONS) else emptyList()
        if (wanted.isEmpty()) {
            startActivity(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName),
            )
        } else {
            allow.launch(wanted.toTypedArray())
        }
    }

    private fun receiveChanged() {
        ReceiveService.sync(this)
        showReceiving()
    }

    private fun showReceiving() {
        val mode = ReceiveService.mode(this)
        val receiver = ReceiveService.receiver
        val panel = presentReceive(AndroidWords(this), mode, receiver?.first, receiver?.second)
        val problem = panel as? ReceivePanel.NotReceiving
        val identity = (panel as? ReceivePanel.Receiving)?.identity
        findViewById<View>(R.id.receiveProblem).isVisible = problem != null
        findViewById<TextView>(R.id.receiveFix).apply {
            isVisible = problem?.fix != null
            text = problem?.fix
        }
        findViewById<TextView>(R.id.receiveFootnote).apply {
            text = identity?.shown ?: problem?.reason
            contentDescription = identity?.spoken
            isVisible = text.isNotEmpty()
        }
        findViewById<View>(R.id.receivingDot).isVisible = identity != null
        findViewById<SwitchMaterial>(R.id.keepReceiving).isChecked = ReceivePrefs(this).background
    }

    override fun onResume() {
        super.onResume()
        findViewById<BreathingDot>(R.id.receivingDot).breathing = true
    }

    // The sheet is translucent, so this screen is still drawn behind it. Paused is when its motion stops.
    override fun onPause() {
        super.onPause()
        findViewById<BreathingDot>(R.id.receivingDot).breathing = false
    }

    /** Nothing was copied, or Paste was held: the sheet opens on its field. */
    private fun typeInstead() {
        notice(null)
        startActivity(Intent(this, ShareSheetActivity::class.java).setAction(Intent.ACTION_SEND).setType("text/plain").putExtra(EXTRA_TYPE, true))
    }

    private fun sendCopied(copied: Paste.Copied) {
        notice(null)
        startActivity(
            Intent(this, ShareSheetActivity::class.java)
                .setAction(Intent.ACTION_SEND)
                .setType("text/plain")
                .putExtra(Intent.EXTRA_TEXT, copied.text)
                .putExtra(EXTRA_SECRET, copied.sensitive),
        )
    }

    /** What a picker returned. Backing out of the picker returns nothing, and then nothing happens. */
    private fun sendFiles(picked: List<Uri>) {
        if (picked.isEmpty()) return
        notice(null)
        startActivity(
            Intent(this, ShareSheetActivity::class.java)
                .setAction(Intent.ACTION_SEND_MULTIPLE)
                .setType("*/*")
                .putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(picked)),
        )
    }

    private fun copied(): Paste {
        val clip = getSystemService(ClipboardManager::class.java)?.primaryClip
        val text = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)
        return paste(text, flaggedSensitive(clip?.description))
    }

    private fun notice(message: String?) {
        findViewById<TextView>(R.id.homeNotice).apply {
            isVisible = message != null
            text = message
        }
    }
}

/** TalkBack would otherwise announce a tappable card, picture or line of text without a role. */
object SaidAsButton : AccessibilityDelegateCompat() {
    override fun onInitializeAccessibilityNodeInfo(host: View, info: AccessibilityNodeInfoCompat) {
        super.onInitializeAccessibilityNodeInfo(host, info)
        info.className = Button::class.java.name
    }
}
