import Foundation

/// Opaque RGB (0xRRGGBB) for a PC's hue, in degrees. The saturation is fixed. The lightness
/// starts at `pcLightness` and goes down a step at a time until a white letter on it reaches
/// a contrast of 4.5, which yellow and green do not at the lightness blue and red do.
func pcColor(_ hue: Int) -> UInt32 {
    var lightness: Float = pcLightness
    while true {
        let rgb = hsl(hue, 0.62, lightness)
        if contrastWithWhite(rgb) >= 4.5 { return rgb }
        lightness -= 0.01
    }
}

private let pcLightness: Float = 0.46

private func hsl(_ hue: Int, _ saturation: Float, _ lightness: Float) -> UInt32 {
    let chroma = (1 - abs(2 * lightness - 1)) * saturation
    let second = chroma * (1 - abs((Float(hue) / 60).truncatingRemainder(dividingBy: 2) - 1))
    let (r, g, b): (Float, Float, Float)
    switch hue / 60 {
    case 0: (r, g, b) = (chroma, second, 0)
    case 1: (r, g, b) = (second, chroma, 0)
    case 2: (r, g, b) = (0, chroma, second)
    case 3: (r, g, b) = (0, second, chroma)
    case 4: (r, g, b) = (second, 0, chroma)
    default: (r, g, b) = (chroma, 0, second)
    }
    let lift = lightness - chroma / 2
    func channel(_ value: Float) -> UInt32 { UInt32(((value + lift) * 255).rounded()) }
    return (channel(r) << 16) | (channel(g) << 8) | channel(b)
}

/// The WCAG contrast ratio of white on the opaque colour `rgb` (0xRRGGBB).
func contrastWithWhite(_ rgb: UInt32) -> Double {
    func linear(_ channel: UInt32) -> Double {
        let c = Double(channel) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    let luminance = 0.2126 * linear(rgb >> 16 & 0xFF) + 0.7152 * linear(rgb >> 8 & 0xFF) + 0.0722 * linear(rgb & 0xFF)
    return 1.05 / (luminance + 0.05)
}

/// Sideways offsets a refusal passes through, evenly spaced over `shakeMs`. It ends where it began.
let shakeSteps: [Float] = [0, -7, 6, -4, 2, 0]
let shakeMs: Int64 = 380

/// One instant of the link drawing, in the units of its 300 by 96 box. What the PC looks like
/// comes from the `Screen.Link` itself. This holds only what changes with time.
struct LinkFrame: Equatable {
    struct Ring: Equatable {
        var scale: Float
        var alpha: Float
    }

    var rings: [Ring] = []
    var countdown: Float?
    /// 0 to 1 of the gap between two dots, not of the whole line.
    var dots: Float?
    var pcScale: Float = 1
    var pcShift: Float = 0
    var tick: Float = 0
    var moving = false
}

/// `link` as drawn `elapsedMs` after it appeared. With `still` set, Reduce Motion is on: the
/// frame is the one each state comes to rest on, and no other follows it.
///
/// The time is the real time, because the countdown ring has to close when the send goes out.
func linkFrame(_ link: Screen.Link, elapsedMs: Int64, still: Bool) -> LinkFrame {
    let t = Float(max(elapsedMs, 0))
    switch link {
    case .looking:
        if still { return LinkFrame() }
        return LinkFrame(
            rings: [0, ringMs / 2].filter { t >= $0 }.map {
                let out = easeOut((t - $0).truncatingRemainder(dividingBy: ringMs) / ringMs)
                return LinkFrame.Ring(scale: 1 + 1.6 * out, alpha: 0.55 * (1 - out))
            },
            moving: true
        )
    case .countdown(_, let window, _):
        let windowMs = Float(max(Int64((window * 1000).rounded()), 1))
        let closed: Float = still ? 1 : min(t / windowMs, 1)
        return LinkFrame(countdown: closed, moving: closed < 1)
    case .sending:
        return LinkFrame(dots: still ? 0 : t.truncatingRemainder(dividingBy: dotsMs) / dotsMs, moving: !still)
    case .waiting:
        let pulse = sin(Float.pi * t / pulseMs)
        return LinkFrame(
            dots: still ? 0 : t.truncatingRemainder(dividingBy: dotsMs) / dotsMs,
            pcScale: still ? 1 : 1 + 0.08 * pulse * pulse,
            moving: !still
        )
    case .sent:
        if still || t >= tickDelayMs + tickMs { return LinkFrame(tick: 1) }
        return LinkFrame(
            pcScale: 0.7 + 0.3 * overshoot(min(t / popMs, 1)),
            tick: easeOut(min(max((t - tickDelayMs) / tickMs, 0), 1)),
            moving: true
        )
    case .failed:
        if still || t >= Float(shakeMs) { return LinkFrame() }
        return LinkFrame(pcShift: shake(t / Float(shakeMs)), moving: true)
    }
}

private let ringMs: Float = 1800
private let dotsMs: Float = 500
private let pulseMs: Float = 1100
private let popMs: Float = 450
private let tickDelayMs: Float = 150
private let tickMs: Float = 350

private func easeOut(_ p: Float) -> Float { 1 - (1 - p) * (1 - p) }

private func overshoot(_ p: Float) -> Float {
    let tension: Float = 2
    let back = p - 1
    return back * back * ((tension + 1) * back + tension) + 1
}

private func shake(_ p: Float) -> Float {
    let at = min(max(p, 0), 1) * Float(shakeSteps.count - 1)
    let from = min(Int(at), shakeSteps.count - 2)
    return shakeSteps[from] + (shakeSteps[from + 1] - shakeSteps[from]) * (at - Float(from))
}
