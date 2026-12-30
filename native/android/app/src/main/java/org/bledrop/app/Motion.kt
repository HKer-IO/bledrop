package org.bledrop.app

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Opaque ARGB for a PC's hue, in degrees. The saturation is fixed. The lightness starts at
 * [PC_LIGHTNESS] and goes down a step at a time until a white letter on it reaches [contrastWithWhite]
 * of 4.5, which yellow and green do not at the lightness blue and red do.
 */
fun pcColor(hue: Int): Int =
    generateSequence(PC_LIGHTNESS) { it - 0.01f }.map { hsl(hue, 0.62f, it) }.first { contrastWithWhite(it) >= 4.5 }

private const val PC_LIGHTNESS = 0.46f

private fun hsl(hue: Int, saturation: Float, lightness: Float): Int {
    val chroma = (1 - abs(2 * lightness - 1)) * saturation
    val second = chroma * (1 - abs((hue / 60f) % 2 - 1))
    val (r, g, b) = when (hue / 60) {
        0 -> Triple(chroma, second, 0f)
        1 -> Triple(second, chroma, 0f)
        2 -> Triple(0f, chroma, second)
        3 -> Triple(0f, second, chroma)
        4 -> Triple(second, 0f, chroma)
        else -> Triple(chroma, 0f, second)
    }
    val lift = lightness - chroma / 2
    fun channel(value: Float) = ((value + lift) * 255).roundToInt()
    return (0xFF shl 24) or (channel(r) shl 16) or (channel(g) shl 8) or channel(b)
}

/** The WCAG contrast ratio of white on the opaque colour [argb]. */
fun contrastWithWhite(argb: Int): Double {
    fun linear(channel: Int): Double {
        val c = channel / 255.0
        return if (c <= 0.04045) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
    }
    val luminance = 0.2126 * linear(argb shr 16 and 0xFF) + 0.7152 * linear(argb shr 8 and 0xFF) + 0.0722 * linear(argb and 0xFF)
    return 1.05 / (luminance + 0.05)
}

/** Sideways offsets a refusal passes through, evenly spaced over [SHAKE_MS]. It ends where it began. */
val SHAKE = floatArrayOf(0f, -7f, 6f, -4f, 2f, 0f)
const val SHAKE_MS = 380L

/**
 * One instant of the link drawing, in the units of its 300 by 96 box. What the PC looks like
 * comes from the [Screen.Link] itself. This holds only what changes with time.
 */
data class LinkFrame(
    val rings: List<Ring> = emptyList(),
    val countdown: Float? = null,
    /** 0 to 1 of the gap between two dots, not of the whole line. */
    val dots: Float? = null,
    val pcScale: Float = 1f,
    val pcShift: Float = 0f,
    val tick: Float = 0f,
    val moving: Boolean = false,
) {
    data class Ring(val scale: Float, val alpha: Float)
}

/**
 * [link] as drawn [elapsedMs] after it appeared. With [still] set, animations are off on this
 * phone: the frame is the one each state comes to rest on, and no other follows it.
 *
 * The time is the real time, not scaled by the system's animation speed, because the countdown
 * ring has to close when the send goes out.
 */
fun linkFrame(link: Screen.Link, elapsedMs: Long, still: Boolean): LinkFrame {
    val t = elapsedMs.coerceAtLeast(0).toFloat()
    return when (link) {
        Screen.Link.Looking ->
            if (still) {
                LinkFrame()
            } else {
                LinkFrame(
                    rings = listOf(0f, RING_MS / 2).filter { t >= it }.map {
                        val out = easeOut(((t - it) % RING_MS) / RING_MS)
                        LinkFrame.Ring(scale = 1 + 1.6f * out, alpha = 0.55f * (1 - out))
                    },
                    moving = true,
                )
            }
        is Screen.Link.Countdown -> {
            val closed = if (still) 1f else (t / link.window.inWholeMilliseconds.coerceAtLeast(1)).coerceAtMost(1f)
            LinkFrame(countdown = closed, moving = closed < 1f)
        }
        is Screen.Link.Sending -> LinkFrame(dots = if (still) 0f else (t % DOTS_MS) / DOTS_MS, moving = !still)
        is Screen.Link.Waiting -> LinkFrame(
            dots = if (still) 0f else (t % DOTS_MS) / DOTS_MS,
            pcScale = if (still) 1f else 1 + 0.08f * sin(PI * t / PULSE_MS).let { (it * it).toFloat() },
            moving = !still,
        )
        is Screen.Link.Sent ->
            if (still || t >= TICK_DELAY_MS + TICK_MS) {
                LinkFrame(tick = 1f)
            } else {
                LinkFrame(
                    pcScale = 0.7f + 0.3f * overshoot((t / POP_MS).coerceAtMost(1f)),
                    tick = easeOut(((t - TICK_DELAY_MS) / TICK_MS).coerceIn(0f, 1f)),
                    moving = true,
                )
            }
        is Screen.Link.Failed ->
            if (still || t >= SHAKE_MS) LinkFrame() else LinkFrame(pcShift = shake(t / SHAKE_MS), moving = true)
    }
}

private const val RING_MS = 1800f
private const val DOTS_MS = 500f
private const val PULSE_MS = 1100f
private const val POP_MS = 450f
private const val TICK_DELAY_MS = 150f
private const val TICK_MS = 350f

private fun easeOut(p: Float) = 1 - (1 - p) * (1 - p)

private fun overshoot(p: Float): Float {
    val tension = 2f
    val back = p - 1
    return back * back * ((tension + 1) * back + tension) + 1
}

private fun shake(p: Float): Float {
    val at = p.coerceIn(0f, 1f) * (SHAKE.size - 1)
    val from = at.toInt().coerceAtMost(SHAKE.size - 2)
    return SHAKE[from] + (SHAKE[from + 1] - SHAKE[from]) * (at - from)
}
