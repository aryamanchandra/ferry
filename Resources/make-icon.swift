// Draws AppIcon.icns: swift Resources/make-icon.swift
import AppKit

func draw(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = NSAffineTransform()
    scale.scale(by: size / 1024)
    scale.concat()

    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.72, blue: 0.62, alpha: 1),
               ending: NSColor(srgbRed: 0.05, green: 0.38, blue: 0.62, alpha: 1))!.draw(in: tile, angle: -90)

    NSColor.white.set()
    let phone = NSBezierPath(roundedRect: NSRect(x: 262, y: 262, width: 270, height: 500), xRadius: 54, yRadius: 54)
    phone.lineWidth = 40
    phone.stroke()
    NSBezierPath(roundedRect: NSRect(x: 352, y: 310, width: 90, height: 22), xRadius: 11, yRadius: 11).fill()

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 400, y: 530))
    arrow.line(to: NSPoint(x: 760, y: 530))
    arrow.move(to: NSPoint(x: 640, y: 650))
    arrow.line(to: NSPoint(x: 760, y: 530))
    arrow.line(to: NSPoint(x: 640, y: 410))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    // A gap where the arrow crosses the phone's edge.
    NSGraphicsContext.current!.saveGraphicsState()
    NSColor(srgbRed: 0.08, green: 0.55, blue: 0.62, alpha: 1).set()
    arrow.lineWidth = 116
    let edge = NSBezierPath(rect: NSRect(x: 505, y: 472, width: 54, height: 116))
    edge.fill()
    NSGraphicsContext.current!.restoreGraphicsState()
    NSColor.white.set()
    arrow.lineWidth = 56
    arrow.stroke()
    return rep.representation(using: .png, properties: [:])!
}

let here = URL(filePath: #filePath).deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try draw(CGFloat(points)).write(to: set.appending(path: "icon_\(points)x\(points).png"))
    try draw(CGFloat(points * 2)).write(to: set.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let tool = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", here.appending(path: "AppIcon.icns").path])
tool.waitUntilExit()
exit(tool.terminationStatus)
