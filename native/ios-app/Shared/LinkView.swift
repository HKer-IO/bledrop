import SwiftUI

/// This phone, the PC and what is between them: one drawing for every state of a send. It says
/// nothing a title does not say, so VoiceOver skips it.
///
/// Each frame is drawn from the time since `link` changed, and the timeline runs only while a
/// frame says it is moving, so nothing is left running when the drawing comes to rest.
struct LinkView: View {
    let link: Screen.Link
    @State private var since = Date()
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(paused: !moving(at: Date()))) { context in
            Canvas { ctx, size in
                draw(ctx, size: size, frame: frame(at: context.date))
            }
        }
        .frame(height: 96)
        .accessibilityHidden(true)
        .onChange(of: link) { _ in since = Date() }
    }

    private func frame(at date: Date) -> LinkFrame {
        linkFrame(link, elapsedMs: Int64(date.timeIntervalSince(since) * 1000), still: still)
    }

    private func moving(at date: Date) -> Bool { frame(at: date).moving }

    private func draw(_ base: GraphicsContext, size: CGSize, frame: LinkFrame) {
        var ctx = base
        let unit = size.height / boxHeight
        ctx.translateBy(x: (size.width - boxWidth * unit) / 2, y: 0)
        ctx.scaleBy(x: unit, y: unit)

        for ring in frame.rings {
            let r = node * CGFloat(ring.scale)
            ctx.stroke(
                Path(ellipseIn: CGRect(x: phoneX - r, y: midY - r, width: 2 * r, height: 2 * r)),
                with: .color(Palette.blue.opacity(Double(ring.alpha))),
                lineWidth: 2
            )
        }

        var wire = Path()
        wire.move(to: CGPoint(x: wireFrom, y: midY))
        wire.addLine(to: CGPoint(x: wireTo, y: midY))
        let sent: Bool = { if case .sent = link { return true } else { return false } }()
        ctx.stroke(wire, with: .color(sent ? Palette.ok : Palette.line), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        if let dots = frame.dots {
            var x = wireFrom + CGFloat(dots) * dotGap
            while x <= wireTo {
                ctx.fill(Path(ellipseIn: CGRect(x: x - 2, y: midY - 2, width: 4, height: 4)), with: .color(Palette.blue))
                x += dotGap
            }
        }

        ctx.fill(Path(ellipseIn: CGRect(x: phoneX - node, y: midY - node, width: 2 * node, height: 2 * node)), with: .color(Palette.blueTint))
        ctx.fill(
            Path(roundedRect: CGRect(x: phoneX - 8, y: midY - 14, width: 16, height: 28), cornerRadius: 3.5),
            with: .color(Palette.blue)
        )

        if let countdown = frame.countdown {
            var arc = Path()
            arc.addArc(
                center: CGPoint(x: pcX, y: midY),
                radius: 30,
                startAngle: .degrees(-90),
                endAngle: .degrees(-90 + 360 * Double(countdown)),
                clockwise: false
            )
            ctx.stroke(arc, with: .color(Palette.blue), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }

        ctx.translateBy(x: CGFloat(frame.pcShift), y: 0)
        ctx.translateBy(x: pcX, y: midY)
        ctx.scaleBy(x: CGFloat(frame.pcScale), y: CGFloat(frame.pcScale))
        ctx.translateBy(x: -pcX, y: -midY)
        let circle = Path(ellipseIn: CGRect(x: pcX - node, y: midY - node, width: 2 * node, height: 2 * node))
        switch link {
        case .looking:
            ctx.stroke(circle, with: .color(Palette.line), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 5]))
        case .countdown(let pc, _, _), .sending(let pc), .waiting(let pc):
            pcFace(&ctx, circle, Palette.pc(pc.hue), pc.initial, .white)
        case .failed(let initial):
            pcFace(&ctx, circle, Palette.warn, initial, Palette.surface)
        case .sent:
            pcFace(&ctx, circle, Palette.ok, "", Palette.surface)
            var tick = Path()
            tick.move(to: CGPoint(x: 229, y: 49))
            tick.addLine(to: CGPoint(x: 237, y: 57))
            tick.addLine(to: CGPoint(x: 252, y: 40))
            ctx.stroke(
                tick.trimmedPath(from: 0, to: CGFloat(frame.tick)),
                with: .color(Palette.surface),
                style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func pcFace(_ ctx: inout GraphicsContext, _ circle: Path, _ color: Color, _ initial: String, _ ink: Color) {
        ctx.fill(circle, with: .color(color))
        guard !initial.isEmpty else { return }
        let text = Text(initial).font(.system(size: 19, weight: .bold)).foregroundColor(ink)
        ctx.draw(text, at: CGPoint(x: pcX, y: midY), anchor: .center)
    }
}

private let boxWidth: CGFloat = 300
private let boxHeight: CGFloat = 96
private let midY: CGFloat = 48
private let phoneX: CGFloat = 60
private let pcX: CGFloat = 240
private let node: CGFloat = 24
private let wireFrom: CGFloat = 92
private let wireTo: CGFloat = 208
private let dotGap: CGFloat = 14

/// The green dot beside "Your PC sees this phone as …". It breathes while the phone receives.
struct BreathingDot: View {
    var breathing: Bool
    @State private var since = Date()
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(paused: !breathing || still)) { context in
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                if breathing && !still {
                    let s = sin(Double.pi * context.date.timeIntervalSince(since) * 1000 / breathMs)
                    let r = dot + halo * CGFloat(s * s)
                    ctx.fill(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(Palette.ok.opacity(56.0 / 255)))
                }
                ctx.fill(Path(ellipseIn: CGRect(x: center.x - dot, y: center.y - dot, width: 2 * dot, height: 2 * dot)),
                         with: .color(Palette.ok))
            }
        }
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
        .onChange(of: breathing) { _ in since = Date() }
    }
}

private let dot: CGFloat = 4.5
private let halo: CGFloat = 5
private let breathMs: Double = 2400
