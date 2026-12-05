#!/usr/bin/env swift
//
// generate_icon.swift: development tool, not part of the app.
//
// Regenerates every PNG in the app icon set: the ᚹ rune in white on a black
// rounded square, drawn at each size macOS asks for. Run it from the repo
// root, since the output path below is relative:
//
//     swift generate_icon.swift
//
// Only needed when the icon's design changes. The generated PNGs are checked
// in, so a normal build never runs this.

import Cocoa

let outputDir = "PresNewton/Assets.xcassets/AppIcon.appiconset"

// Where the rune sits inside the icon square, nudged off dead centre.
// Measured in points on the 256px icon and scaled to every other size, so a
// change here moves the glyph identically at all ten sizes.
//
// Positive x moves it RIGHT, positive y moves it UP. Tweak, re-run, look.
//
// Why any nudge at all: the attributed string's bounding box includes the
// font's leading and descender, so drawing at the exact box centre puts the
// glyph visibly low. The rune is also asymmetric, with its bowl on the right,
// which reads as left-heavy without a small push right.
let runeOffsetX: CGFloat = 5
let runeOffsetY: CGFloat = 22

// One PNG in the icon set: its file name and its size in pixels.
struct IconSpec {
    let filename: String
    let pixels: Int
}

let specs: [IconSpec] = [
    IconSpec(filename: "icon_16x16.png", pixels: 16),
    IconSpec(filename: "icon_16x16@2x.png", pixels: 32),
    IconSpec(filename: "icon_32x32.png", pixels: 32),
    IconSpec(filename: "icon_32x32@2x.png", pixels: 64),
    IconSpec(filename: "icon_128x128.png", pixels: 128),
    IconSpec(filename: "icon_128x128@2x.png", pixels: 256),
    IconSpec(filename: "icon_256x256.png", pixels: 256),
    IconSpec(filename: "icon_256x256@2x.png", pixels: 512),
    IconSpec(filename: "icon_512x512.png", pixels: 512),
    IconSpec(filename: "icon_512x512@2x.png", pixels: 1024),
]

for spec in specs {
    let size = spec.pixels

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!

    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx

    let rect = NSRect(x: 0, y: 0, width: size, height: size)

    // Black background with slight rounded corners
    NSColor.black.setFill()
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: CGFloat(size) * 0.18, yRadius: CGFloat(size) * 0.18)
    bgPath.fill()

    // Draw the rune wynn (ᚹ), the same glyph as the menu bar item. Only the
    // glyph is shared: this is hard white on black, while the status item
    // takes the menu bar's own text color (see AppDelegate.setRuneIcon).
    let fontSize = CGFloat(size) * 0.65
    let font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
    let runeStr = "\u{16B9}" // ᚹ, the rune wynn

    let style = NSMutableParagraphStyle()
    style.alignment = .center

    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white,
        .strokeColor: NSColor.white,
        .strokeWidth: -3.0,
        .paragraphStyle: style,
    ]

    let attrStr = NSAttributedString(string: runeStr, attributes: attrs)
    let strSize = attrStr.size()
    let nudge = CGFloat(size) / 256.0 // offsets above are measured at 256px
    let drawPoint = NSPoint(
        x: (CGFloat(size) - strSize.width) / 2 + runeOffsetX * nudge,
        y: (CGFloat(size) - strSize.height) / 2 + runeOffsetY * nudge
    )
    attrStr.draw(at: drawPoint)

    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        print("Failed to create PNG for \(spec.filename)")
        continue
    }

    let url = URL(fileURLWithPath: outputDir).appendingPathComponent(spec.filename)
    try! pngData.write(to: url)
    print("Generated \(spec.filename) (\(size)x\(size))")
}

print("Done!")
