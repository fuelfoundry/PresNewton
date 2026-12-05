#!/usr/bin/env swift
//
// generate_dmg_background.swift: development tool, not part of the app.
//
// Draws the background of the installer disk image's window: the artwork in
// scripts/dmg-background.jpg, scaled to fill the window, with an arrow from
// where the app icon sits to where the Applications shortcut sits and a
// one-line hint on top. Writes one TIFF holding a 1x and a 2x picture, so
// the window stays sharp on Retina displays. Run it from the repo root,
// since the paths below are relative:
//
//     swift generate_dmg_background.swift
//
// Only needed when the design changes. The TIFF is checked in, and
// scripts/make_dmg.sh copies it into the disk image.

import Cocoa

let artworkPath = "scripts/dmg-background.jpg"
let outputPath = "scripts/dmg-background.tiff"

// The window layout, in points. scripts/make_dmg.sh hands Finder the same
// numbers (its DMG_* variables), so the icons land on either side of the
// arrow; change them in both places together. Positions are icon centres,
// measured from the top-left corner of the window's content, as Finder
// measures them.
let windowWidth: CGFloat = 600
let windowHeight: CGFloat = 400
let iconSize: CGFloat = 128
let iconRowY: CGFloat = 180
let appIconX: CGFloat = 150
let applicationsX: CGFloat = 450

// Extra artwork below the layout. Finder draws the picture from the top-left
// at its own size, and the window's content is a little taller wherever the
// title bar is shorter than make_dmg.sh allows for (macOS before 26); the
// bleed keeps that strip painted instead of blank.
let bottomBleed: CGFloat = 8

let hint = "Drag PresNewton to Applications to Install"
let hintCenterY: CGFloat = 72

// How much white is laid over the artwork to lighten it (0 leaves it as is).
let artworkLightening: CGFloat = 0.30

// The "BY FUELFOUNDRY" credit is part of the artwork itself. To sit it
// higher, the band holding it is redrawn creditLift points up, and its old
// place is covered with the plain texture just below it. Both bands are in
// artwork pixels, measured from the top-left; they fit this artwork only,
// and the checks below stop the script if the artwork no longer matches.
let creditLift: CGFloat = 20
let creditBand = CGRect(x: 735, y: 895, width: 332, height: 36)
let creditPatch = CGRect(x: 735, y: 940, width: 332, height: 36)

let canvasHeight = windowHeight + bottomBleed

guard let artworkData = FileManager.default.contents(atPath: artworkPath),
      let artworkRep = NSBitmapImageRep(data: artworkData),
      let artwork = artworkRep.cgImage
else {
    print("Cannot read \(artworkPath)")
    exit(1)
}

// Whether any pixel in the band (artwork pixels, top-left origin) is bright,
// as the credit's white lettering is and the dark texture is not.
func hasBrightPixels(_ band: CGRect) -> Bool {
    for y in Int(band.minY)..<Int(band.maxY) {
        for x in Int(band.minX)..<Int(band.maxX) where artworkRep.colorAt(x: x, y: y)!.brightnessComponent > 0.5 {
            return true
        }
    }
    return false
}

guard hasBrightPixels(creditBand), !hasBrightPixels(creditPatch) else {
    print("\(artworkPath) no longer matches creditBand/creditPatch: the credit band must hold the lettering and the patch must be plain texture. Re-measure both.")
    exit(1)
}

// Converts a y measured down from the top (Finder) to one measured up from
// the bottom (AppKit drawing).
func flipped(_ yFromTop: CGFloat) -> CGFloat {
    canvasHeight - yFromTop
}

// Draws the whole background into the current graphics context, in points.
func drawBackground() {
    let canvas = NSRect(x: 0, y: 0, width: windowWidth, height: canvasHeight)

    // The artwork, scaled to cover the canvas without distortion and centred,
    // so whichever dimension overflows is trimmed equally from both sides.
    let cg = NSGraphicsContext.current!.cgContext
    let artWidth = CGFloat(artwork.width)
    let artHeight = CGFloat(artwork.height)
    let scale = max(canvas.width / artWidth, canvas.height / artHeight)
    let drawn = CGRect(
        x: (canvas.width - artWidth * scale) / 2,
        y: (canvas.height - artHeight * scale) / 2,
        width: artWidth * scale,
        height: artHeight * scale
    )
    cg.draw(artwork, in: drawn)

    // Where a band of artwork pixels (top-left origin) lands on the canvas.
    func onCanvas(_ band: CGRect) -> CGRect {
        CGRect(
            x: drawn.minX + band.minX * scale,
            y: drawn.minY + (artHeight - band.maxY) * scale,
            width: band.width * scale,
            height: band.height * scale
        )
    }

    // The credit: plain texture over its old place, then the lettering's band
    // redrawn creditLift points higher.
    let creditSpot = onCanvas(creditBand)
    cg.draw(artwork.cropping(to: creditPatch)!, in: creditSpot)
    cg.draw(artwork.cropping(to: creditBand)!, in: creditSpot.offsetBy(dx: 0, dy: creditLift))

    // Lighten: a veil of white over the artwork, under the arrow and hint.
    NSColor(white: 1, alpha: artworkLightening).setFill()
    canvas.fill(using: .sourceOver)

    // The arrow: a straight shaft between the two icons, ending in an open
    // chevron, kept clear of the icons themselves by a small gap.
    let gap: CGFloat = 24
    let startX = appIconX + iconSize / 2 + gap
    let tipX = applicationsX - iconSize / 2 - gap
    let y = flipped(iconRowY)
    let head: CGFloat = 17

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: startX, y: y))
    arrow.line(to: NSPoint(x: tipX - 2, y: y))
    arrow.move(to: NSPoint(x: tipX - head, y: y + head))
    arrow.line(to: NSPoint(x: tipX, y: y))
    arrow.line(to: NSPoint(x: tipX - head, y: y - head))
    arrow.lineWidth = 6
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    NSColor(white: 0.94, alpha: 0.9).setStroke()
    arrow.stroke()

    // The hint, centred across the window above the icons.
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 15, weight: .regular),
        .foregroundColor: NSColor(white: 0.94, alpha: 0.9),
        .paragraphStyle: style,
    ]
    let text = NSAttributedString(string: hint, attributes: attrs)
    let textHeight = text.size().height
    text.draw(in: NSRect(x: 0, y: flipped(hintCenterY) - textHeight / 2, width: windowWidth, height: textHeight))
}

// Renders the background at the given scale (1 or 2) into a bitmap whose
// point size is the canvas size, so the 2x copy reads as 144 dpi. (The
// bitmap has an alpha channel only because a drawing context needs one; the
// artwork covers every pixel.)
func render(scale: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(windowWidth * scale),
        pixelsHigh: Int(canvasHeight * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: windowWidth, height: canvasHeight)

    // The context maps the rep's point size onto its pixels by itself, so
    // drawing in points needs no extra scaling here.
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    drawBackground()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// Both sizes go to PNGs in a scratch folder, then tiffutil -cathidpicheck,
// Apple's tool for Retina TIFFs, joins them after checking that the 2x one
// is exactly double the 1x one.
let scratch = FileManager.default.temporaryDirectory
    .appendingPathComponent("dmg-background-\(ProcessInfo.processInfo.processIdentifier)")
try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }

var pngPaths: [String] = []
for (scale, name) in [(CGFloat(1), "background.png"), (CGFloat(2), "background@2x.png")] {
    let url = scratch.appendingPathComponent(name)
    try! render(scale: scale).representation(using: .png, properties: [:])!.write(to: url)
    pngPaths.append(url.path)
}

let tiffutil = Process()
tiffutil.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
tiffutil.arguments = ["-cathidpicheck"] + pngPaths + ["-out", outputPath]
try! tiffutil.run()
tiffutil.waitUntilExit()
guard tiffutil.terminationStatus == 0 else {
    print("tiffutil failed with status \(tiffutil.terminationStatus)")
    exit(1)
}
print("Generated \(outputPath) (\(Int(windowWidth))x\(Int(canvasHeight)) and @2x)")
