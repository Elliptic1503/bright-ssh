// Draws Resources/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let context = NSGraphicsContext.current!.cgContext
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    plate.addClip()
    NSGradient(colors: [NSColor(red: 0.07, green: 0.09, blue: 0.24, alpha: 1), NSColor(red: 0.16, green: 0.22, blue: 0.55, alpha: 1),
                        NSColor(red: 0.98, green: 0.55, blue: 0.32, alpha: 1)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
        .draw(in: plate, angle: 90)
    // The sun, rising behind the prompt.
    let centre = NSPoint(x: 640, y: 640)
    NSGradient(starting: NSColor(red: 1, green: 0.86, blue: 0.45, alpha: 0.75), ending: NSColor(red: 1, green: 0.8, blue: 0.4, alpha: 0))!
        .draw(fromCenter: centre, radius: 0, toCenter: centre, radius: 330, options: [])
    NSColor(red: 1, green: 0.9, blue: 0.58, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: centre.x - 118, y: centre.y - 118, width: 236, height: 236)).fill()
    NSColor.white.setStroke()
    let prompt = NSBezierPath()
    prompt.lineWidth = 74; prompt.lineCapStyle = .round; prompt.lineJoinStyle = .round
    prompt.move(to: NSPoint(x: 270, y: 560)); prompt.line(to: NSPoint(x: 420, y: 425)); prompt.line(to: NSPoint(x: 270, y: 290))
    prompt.move(to: NSPoint(x: 500, y: 290)); prompt.line(to: NSPoint(x: 700, y: 290))
    prompt.stroke()
    return rep.representation(using: .png, properties: [:])!
}

let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: set.appending(path: "icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: set.appending(path: "icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", "-o", "Resources/AppIcon.icns", set.path]
try tool.run()
tool.waitUntilExit()
exit(tool.terminationStatus)
