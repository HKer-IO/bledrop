package org.bledrop.app

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PathMeasure
import android.graphics.Typeface
import android.os.Build
import android.os.SystemClock
import android.util.AttributeSet
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.core.content.ContextCompat
import kotlin.math.PI
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * This phone, the PC and what is between them: one drawing for every state of a send. It says
 * nothing a title does not say, so a screen reader skips it.
 *
 * It runs no animator. Each frame is drawn from the time since [link] changed, and asks for the
 * next one only while it is on screen, so nothing is left running when it goes away.
 */
class LinkView @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : View(context, attrs) {
    var link: Screen.Link? = null
        set(value) {
            if (field == value) return
            field = value
            since = SystemClock.uptimeMillis()
            invalidate()
        }

    private var since = 0L

    private val blue = ContextCompat.getColor(context, R.color.sheet_blue)
    private val tint = ContextCompat.getColor(context, R.color.sheet_blue_tint)
    private val line = ContextCompat.getColor(context, R.color.sheet_line)
    private val ok = ContextCompat.getColor(context, R.color.sheet_ok)
    private val warn = ContextCompat.getColor(context, R.color.sheet_warn)

    /** What is drawn on the ok and warning colours, which are dark in the light theme and light in the dark one. */
    private val onStatus = ContextCompat.getColor(context, R.color.sheet_surface)

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val letter = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        textSize = 19f
        typeface = Typeface.DEFAULT_BOLD
    }
    private val dashes = DashPathEffect(floatArrayOf(4f, 5f), 0f)
    private val tick = Path().apply {
        moveTo(229f, 49f)
        rLineTo(8f, 8f)
        rLineTo(15f, -17f)
    }
    private val tickMeasure = PathMeasure(tick, false)
    private val drawnTick = Path()

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    override fun onDraw(canvas: Canvas) {
        val link = link ?: return
        val frame = linkFrame(link, SystemClock.uptimeMillis() - since, still = !ValueAnimator.areAnimatorsEnabled())
        val unit = height / BOX_HEIGHT
        canvas.save()
        canvas.translate((width - BOX_WIDTH * unit) / 2, 0f)
        canvas.scale(unit, unit)

        stroke.pathEffect = null
        stroke.strokeWidth = 2f
        for (ring in frame.rings) {
            stroke.color = blue
            stroke.alpha = (ring.alpha * 255).roundToInt()
            canvas.drawCircle(PHONE_X, MID_Y, NODE * ring.scale, stroke)
        }

        stroke.color = if (link is Screen.Link.Sent) ok else line
        stroke.strokeWidth = 3f
        canvas.drawLine(WIRE_FROM, MID_Y, WIRE_TO, MID_Y, stroke)
        frame.dots?.let {
            fill.color = blue
            var x = WIRE_FROM + it * DOT_GAP
            while (x <= WIRE_TO) {
                canvas.drawCircle(x, MID_Y, 2f, fill)
                x += DOT_GAP
            }
        }

        fill.color = tint
        canvas.drawCircle(PHONE_X, MID_Y, NODE, fill)
        fill.color = blue
        canvas.drawRoundRect(PHONE_X - 8, MID_Y - 14, PHONE_X + 8, MID_Y + 14, 3.5f, 3.5f, fill)

        frame.countdown?.let {
            stroke.color = blue
            canvas.drawArc(PC_X - 30, MID_Y - 30, PC_X + 30, MID_Y + 30, -90f, 360 * it, false, stroke)
        }

        canvas.translate(frame.pcShift, 0f)
        canvas.scale(frame.pcScale, frame.pcScale, PC_X, MID_Y)
        when (link) {
            Screen.Link.Looking -> {
                stroke.color = line
                stroke.strokeWidth = 2f
                stroke.pathEffect = dashes
                canvas.drawCircle(PC_X, MID_Y, NODE, stroke)
            }
            is Screen.Link.Countdown -> pc(canvas, pcColor(link.pc.hue), link.pc.initial, WHITE)
            is Screen.Link.Sending -> pc(canvas, pcColor(link.pc.hue), link.pc.initial, WHITE)
            is Screen.Link.Waiting -> pc(canvas, pcColor(link.pc.hue), link.pc.initial, WHITE)
            is Screen.Link.Failed -> pc(canvas, warn, link.initial, onStatus)
            is Screen.Link.Sent -> {
                pc(canvas, ok, "", onStatus)
                drawnTick.rewind()
                tickMeasure.getSegment(0f, tickMeasure.length * frame.tick, drawnTick, true)
                stroke.color = onStatus
                stroke.strokeWidth = 4f
                stroke.pathEffect = null
                canvas.drawPath(drawnTick, stroke)
            }
        }
        canvas.restore()
        if (frame.moving) postInvalidateOnAnimation()
    }

    private fun pc(canvas: Canvas, color: Int, initial: String, ink: Int) {
        fill.color = color
        canvas.drawCircle(PC_X, MID_Y, NODE, fill)
        letter.color = ink
        canvas.drawText(initial, PC_X, MID_Y - (letter.ascent() + letter.descent()) / 2, letter)
    }

    private companion object {
        const val BOX_WIDTH = 300f
        const val BOX_HEIGHT = 96f
        const val MID_Y = 48f
        const val PHONE_X = 60f
        const val PC_X = 240f
        const val NODE = 24f
        const val WIRE_FROM = 92f
        const val WIRE_TO = 208f
        const val DOT_GAP = 14f
        const val WHITE = 0xFFFFFFFF.toInt()
    }
}

/** Drawn like [LinkView], with no animator to leave running. */
class BreathingDot @JvmOverloads constructor(context: Context, attrs: AttributeSet? = null) : View(context, attrs) {
    var breathing = false
        set(value) {
            if (field == value) return
            field = value
            since = SystemClock.uptimeMillis()
            invalidate()
        }

    private var since = 0L
    private val color = ContextCompat.getColor(context, R.color.sheet_ok)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    override fun onDraw(canvas: Canvas) {
        val dp = resources.displayMetrics.density
        val moving = breathing && ValueAnimator.areAnimatorsEnabled()
        paint.color = color
        if (moving) {
            val out = sin(PI * (SystemClock.uptimeMillis() - since) / BREATH_MS).let { (it * it).toFloat() }
            paint.alpha = 56
            canvas.drawCircle(width / 2f, height / 2f, (DOT + HALO * out) * dp, paint)
            paint.alpha = 255
        }
        canvas.drawCircle(width / 2f, height / 2f, DOT * dp, paint)
        if (moving) postInvalidateOnAnimation()
    }

    private companion object {
        const val DOT = 4.5f
        const val HALO = 5f
        const val BREATH_MS = 2400f
    }
}

fun View.feel(haptic: Haptic) {
    val modern = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
    performHapticFeedback(
        when (haptic) {
            Haptic.Tap -> HapticFeedbackConstants.KEYBOARD_TAP
            Haptic.Confirm -> if (modern) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.CONTEXT_CLICK
            Haptic.Reject -> if (modern) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS
        },
    )
}
