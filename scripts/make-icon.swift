// Builds Streamy's app icon from the artwork in Resources/AppIcon-source.png (a tile on a plain backdrop)
// and writes Resources/AppIcon.icns and AppIcon.png. Run: swift scripts/make-icon.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let source = NSBitmapImageRep(data: try Data(contentsOf: root.appendingPathComponent("Resources/AppIcon-source.png")))!
let art = source.cgImage!

// Find the tile: the artwork's dark navy square on a light backdrop.
var minX = Int.max, maxX = 0, minY = Int.max, maxY = 0
for y in stride(from: 0, to: source.pixelsHigh, by: 2) {
    for x in stride(from: 0, to: source.pixelsWide, by: 2) {
        guard let c = source.colorAt(x: x, y: y) else { continue }
        if c.redComponent < 0.2 && c.greenComponent < 0.2 && c.blueComponent < 0.3 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
    }
}
// Trim a few pixels so none of the backdrop's soft edge comes along.
let trim = 6
let side = min(maxX - minX, maxY - minY) - trim * 2
let tileArt = art.cropping(to: CGRect(x: minX + trim, y: minY + trim, width: side, height: side))!

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.interpolationQuality = .high
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)

    // The standard macOS tile: 824 points wide on a 1024 canvas, with a soft shadow under it.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor(white: 0, alpha: 0.35).cgColor)
    ctx.addPath(shape); ctx.setFillColor(NSColor(srgbRed: 0.06, green: 0.08, blue: 0.15, alpha: 1).cgColor); ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(shape); ctx.clip()
    ctx.draw(tileArt, in: tile)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("Streamy-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try draw(points * scale).representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
}
try draw(1024).representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("Resources/AppIcon.png"))
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try tool.run(); tool.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print(tool.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
