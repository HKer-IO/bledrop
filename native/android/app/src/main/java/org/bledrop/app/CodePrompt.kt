package org.bledrop.app

import android.app.Activity
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import android.widget.FrameLayout
import androidx.appcompat.app.AlertDialog
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** What the code dialog says: from Pairing, or from a secret that needs a pairing. */
data class CodeQuestion(val title: String, val body: String, val action: String)

/**
 * Asks for the code a receiver shows; null when the user cancels, or after the code's own life
 * on the receiver (120 s). A blank or short answer is the caller's to ask again.
 */
suspend fun askPairCode(activity: Activity, question: CodeQuestion): String? {
    val typed = CompletableDeferred<String?>()
    withContext(Dispatchers.Main) {
        if (activity.isFinishing || activity.isDestroyed) {
            typed.complete(null)
            return@withContext
        }
        val field = EditText(activity).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            hint = "000 000"
            // In landscape the keyboard would cover the dialog with its own full-screen field.
            imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_ACTION_DONE
            setOnEditorActionListener { _, action, _ ->
                if (action == EditorInfo.IME_ACTION_DONE) typed.complete(text.toString())
                action == EditorInfo.IME_ACTION_DONE
            }
        }
        // The dialog's own inset, so the field lines up with its title and message.
        val inset = (24 * activity.resources.displayMetrics.density).toInt()
        val box = FrameLayout(activity).apply {
            setPadding(inset, 0, inset, 0)
            addView(field)
        }
        val dialog =
            AlertDialog.Builder(activity)
                .setTitle(question.title)
                .setMessage(question.body)
                .setView(box)
                .setPositiveButton(question.action) { _, _ -> typed.complete(field.text.toString()) }
                .setNegativeButton(R.string.cancel) { _, _ -> typed.complete(null) }
                .setOnCancelListener { typed.complete(null) }
                .show()
        field.requestFocus()
        typed.invokeOnCompletion { activity.runOnUiThread { if (dialog.isShowing) dialog.dismiss() } }
    }
    // Cancelled on a timeout or when the caller is: that closes the dialog too.
    return try {
        withTimeoutOrNull(120_000) { typed.await() }
    } finally {
        typed.cancel()
    }
}

/** The question for a secret to a receiver that takes secrets only from its pairs (Windows). */
fun secretCodeQuestion(words: Words, name: String, again: Boolean): CodeQuestion {
    val shown = shownName(words, name)
    return CodeQuestion(
        words.text(R.string.pair_code_title, shown),
        if (again) words.text(R.string.pair_code_again) else words.text(R.string.pair_code_body, shown),
        words.text(R.string.pair_code_confirm),
    )
}
