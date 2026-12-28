import Cocoa

let args = CommandLine.arguments
let outDir = args.count > 1 ? args[1] : "AppIcon.iconset"

try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func drawIcon(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let pad = s * 0.08
    let cardRect = NSRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = cardRect.width * 0.225

    // Simple matte black squircle
    let bgPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
    NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1.0).setFill()
    bgPath.fill()

    // Subtle crisp edge
    NSColor(white: 1.0, alpha: 0.14).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.012)
    bgPath.stroke()

    // Simple crisp white ECG wave
    let inner = cardRect.insetBy(dx: cardRect.width * 0.12, dy: cardRect.height * 0.15)
    let x = inner.origin.x
    let y = inner.origin.y
    let w = inner.size.width
    let h = inner.size.height
    let mid = y + h * 0.47

    let wave = NSBezierPath()
    wave.move(to: NSPoint(x: x + w * 0.02, y: mid))
    wave.line(to: NSPoint(x: x + w * 0.23, y: mid))
    wave.line(to: NSPoint(x: x + w * 0.29, y: y + h * 0.62))
    wave.line(to: NSPoint(x: x + w * 0.35, y: mid))
    wave.line(to: NSPoint(x: x + w * 0.41, y: y + h * 0.31))
    wave.line(to: NSPoint(x: x + w * 0.50, y: y + h * 0.93))
    wave.line(to: NSPoint(x: x + w * 0.59, y: y + h * 0.10))
    wave.line(to: NSPoint(x: x + w * 0.66, y: mid))
    wave.line(to: NSPoint(x: x + w * 0.75, y: y + h * 0.66))
    wave.line(to: NSPoint(x: x + w * 0.83, y: mid))
    wave.line(to: NSPoint(x: x + w * 0.98, y: mid))
    wave.lineCapStyle = .round
    wave.lineJoinStyle = .round

    NSColor.white.setStroke()
    wave.lineWidth = max(1.5, s * 0.058)
    wave.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_256x256.png", 256),
    ("icon_512x512.png", 512)
]

for (name, px) in specs {
    if let data = drawIcon(pixelSize: px) {
        let url = URL(fileURLWithPath: outDir).appendingPathComponent(name)
        try data.write(to: url)
    }
}
