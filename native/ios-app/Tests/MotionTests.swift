import XCTest
@testable import Sidepass

/// Port of the Android `MotionTest`. Colours are 0xRRGGBB here, where Android has opaque ARGB.
final class MotionTests: XCTestCase {
    private let pc = Screen.Face(initial: "S", hue: 229)
    private var everyLink: [Screen.Link] {
        [
            .looking,
            .countdown(pc, window: 3, restarts: 0),
            .sending(pc),
            .waiting(pc),
            .sent(pc),
            .failed(initial: "S"),
        ]
    }

    func testAWhiteLetterReadsOnTheColourOfEveryHue() {
        for hue in 0..<360 {
            let contrast = contrastWithWhite(pcColor(hue))
            XCTAssertGreaterThanOrEqual(contrast, 4.5, "hue \(hue): \(contrast)")
        }
    }

    func testAHueThatCarriesWhiteAtFullLightnessKeepsItAndYellowAndGreenAreDarkened() {
        XCTAssertEqual(0xBE2D2D, pcColor(0))
        XCTAssertEqual(0x2D47BE, pcColor(229))
        XCTAssertEqual(0xBE2DBE, pcColor(300))
        XCTAssertEqual(0xBE2D2F, pcColor(359))
        XCTAssertLessThan(contrastWithWhite(0xBEBE2D), 4.5)
        XCTAssertLessThan(contrastWithWhite(0x2DBE2D), 4.5)
    }

    func testAPcsColourKeepsTheHueOfItsKey() {
        func mod(_ a: Float, _ n: Float) -> Float {
            let r = a.truncatingRemainder(dividingBy: n)
            return r < 0 ? r + n : r
        }
        for hue in 0..<360 {
            let rgb = pcColor(hue)
            let (r, g, b) = (Int(rgb >> 16 & 0xFF), Int(rgb >> 8 & 0xFF), Int(rgb & 0xFF))
            let maxC = max(r, g, b)
            let span = Float(maxC - min(r, g, b))
            let sector: Float
            if maxC == r {
                sector = mod(Float(g - b) / span, 6)
            } else if maxC == g {
                sector = Float(b - r) / span + 2
            } else {
                sector = Float(r - g) / span + 4
            }
            let back = sector * 60
            let off = min(mod(back - Float(hue), 360), mod(Float(hue) - back, 360))
            XCTAssertLessThanOrEqual(off, 2, "hue \(hue) came back as \(back)")
        }
    }

    func testWithAnimationsOffEveryLinkRestsOnAFrameThatSaysItsStateAndAsksForNoOther() {
        for link in everyLink {
            for elapsed: Int64 in [0, 200, 60_000] {
                let frame = linkFrame(link, elapsedMs: elapsed, still: true)
                XCTAssertFalse(frame.moving, "\(link)")
                XCTAssertEqual([], frame.rings, "\(link)")
                XCTAssertEqual(1, frame.pcScale, "\(link)")
                XCTAssertEqual(0, frame.pcShift, "\(link)")
            }
        }
        XCTAssertEqual(1, linkFrame(.countdown(pc, window: 3, restarts: 0), elapsedMs: 0, still: true).countdown)
        XCTAssertEqual(1, linkFrame(.sent(pc), elapsedMs: 0, still: true).tick)
        XCTAssertEqual(0, linkFrame(.sending(pc), elapsedMs: 123, still: true).dots)
    }

    func testLookingSendsOutOneRingAndASecondHalfALoopBehindIt() {
        let first = linkFrame(.looking, elapsedMs: 0, still: false)
        XCTAssertEqual([LinkFrame.Ring(scale: 1, alpha: 0.55)], first.rings)
        XCTAssertTrue(first.moving)

        let both = linkFrame(.looking, elapsedMs: 900, still: false).rings
        XCTAssertEqual(2, both.count)
        XCTAssertEqual(LinkFrame.Ring(scale: 1, alpha: 0.55), both[1])
        XCTAssertTrue(both[0].scale > 1 && both[0].alpha < 0.55)

        XCTAssertEqual(first.rings.first, linkFrame(.looking, elapsedMs: 1800, still: false).rings.first)
    }

    func testTheCountdownRingClosesExactlyWhenTheWindowEndsAndStaysClosed() {
        let link = Screen.Link.countdown(pc, window: 3, restarts: 0)
        XCTAssertEqual(0, linkFrame(link, elapsedMs: 0, still: false).countdown)
        XCTAssertEqual(0.5, linkFrame(link, elapsedMs: 1500, still: false).countdown)
        XCTAssertTrue(linkFrame(link, elapsedMs: 2999, still: false).moving)

        let closed = linkFrame(link, elapsedMs: 3000, still: false)
        XCTAssertEqual(1, closed.countdown)
        XCTAssertFalse(closed.moving)
        XCTAssertEqual(1, linkFrame(link, elapsedMs: 9000, still: false).countdown)
    }

    func testDotsTravelWhileSendingAndWaitingAndOnlyWaitingPulsesThePc() {
        let sending = linkFrame(.sending(pc), elapsedMs: 250, still: false)
        XCTAssertEqual(0.5, sending.dots)
        XCTAssertEqual(1, sending.pcScale)
        XCTAssertTrue(sending.moving)
        XCTAssertEqual(0, linkFrame(.sending(pc), elapsedMs: 500, still: false).dots)

        let waiting = linkFrame(.waiting(pc), elapsedMs: 550, still: false)
        XCTAssertEqual(1.08, waiting.pcScale, accuracy: 0.001)
        XCTAssertEqual(1, linkFrame(.waiting(pc), elapsedMs: 1100, still: false).pcScale, accuracy: 0.001)
        XCTAssertTrue(waiting.moving)

        for link in everyLink where link != .sending(pc) && link != .waiting(pc) {
            XCTAssertNil(linkFrame(link, elapsedMs: 250, still: false).dots, "\(link)")
        }
    }

    func testSentPopsThePcAndThenDrawsTheTickAndComesToRestWithTheTickWhole() {
        let link = Screen.Link.sent(pc)
        let start = linkFrame(link, elapsedMs: 0, still: false)
        XCTAssertEqual(0.7, start.pcScale, accuracy: 0.001)
        XCTAssertEqual(0, start.tick)
        XCTAssertEqual(0, linkFrame(link, elapsedMs: 150, still: false).tick)

        let midway = linkFrame(link, elapsedMs: 325, still: false).tick
        XCTAssertTrue(midway > 0 && midway < 1, "\(midway)")

        XCTAssertEqual(LinkFrame(tick: 1), linkFrame(link, elapsedMs: 500, still: false))
    }

    func testAFailureShakesThePcOnceAndLeavesItWhereItWas() {
        let link = Screen.Link.failed(initial: "S")
        XCTAssertEqual(0, linkFrame(link, elapsedMs: 0, still: false).pcShift)
        XCTAssertEqual(-7, linkFrame(link, elapsedMs: 76, still: false).pcShift, accuracy: 0.001)
        XCTAssertEqual(6, linkFrame(link, elapsedMs: 152, still: false).pcShift, accuracy: 0.001)
        XCTAssertEqual(LinkFrame(), linkFrame(link, elapsedMs: shakeMs, still: false))
    }
}
