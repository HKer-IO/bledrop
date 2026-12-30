// Draws the menu bar mark, StatusItem.png (18 px) and StatusItem@2x.png (36 px): a dot with four
// signal arcs reaching up and right from it, black on clear for a template image. In points: the
// mark fills 15 of the 18, as menu bar symbols sit, with strokes of menu-bar weight and gaps
// that stay open at 1x. Run from native/macos: swift Resources/make-status-item.swift
import AppKit

let dotRadius: CGFloat = 1.6
let stroke: CGFloat = 1.4
let firstRadius: CGFloat = 4.0
let step: CGFloat = 2.9  // between arcs: a 1.5 pt gap
let arcs = 4
let box: CGFloat = 15

func draw(pixels: Int, to path: String) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    let cg = ctx.cgContext
    cg.scaleBy(x: CGFloat(pixels) / 18, y: CGFloat(pixels) / 18)  // now in points, y up
    cg.setFillColor(NSColor.black.cgColor)
    cg.setStrokeColor(NSColor.black.cgColor)

    // The dot sits at the box's lower left; the arcs are centred on it.
    let margin = (18 - box) / 2
    let center = CGPoint(x: margin + dotRadius, y: margin + dotRadius)
    cg.fillEllipse(in: CGRect(x: center.x - dotRadius, y: center.y - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
    cg.setLineWidth(stroke)
    cg.setLineCap(.round)
    for i in 0..<arcs {
        let r = firstRadius + CGFloat(i) * step
        cg.addArc(center: center, radius: r, startAngle: .pi / 2, endAngle: 0, clockwise: true)
        cg.strokePath()
    }

    ctx.flushGraphics()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// The outermost arc's edge stays inside the box.
precondition(dotRadius + firstRadius + CGFloat(arcs - 1) * step + stroke / 2 <= box + 0.01)
draw(pixels: 18, to: "Resources/StatusItem.png")
draw(pixels: 36, to: "Resources/StatusItem@2x.png")
