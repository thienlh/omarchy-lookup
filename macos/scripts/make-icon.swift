// Draws the app icon into an .iconset: swift make-icon.swift <out.iconset>
// Generated rather than committed, so there is no binary to keep in sync.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Apple's grid: an 824pt body inside the 1024pt canvas.
    let inset = s * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shape = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)

    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    shadow.shadowBlurRadius = s * 0.02
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.008)
    shadow.set()
    NSColor.white.setFill()
    shape.fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    NSGradient(colors: [
        NSColor(srgbRed: 0.86, green: 0.20, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 0.62, green: 0.08, blue: 0.14, alpha: 1),
    ])!.draw(in: shape, angle: -90)

    // "Aa" over "字": the three scripts the app reads.
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let serif = NSFont.systemFont(ofSize: s * 0.36, weight: .semibold).fontDescriptor.withDesign(.serif)
        .flatMap { NSFont(descriptor: $0, size: s * 0.36) } ?? .systemFont(ofSize: s * 0.36)
    let latin = NSAttributedString(string: "Aa", attributes: [
        .font: serif, .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
    ])
    let han = NSAttributedString(string: "字", attributes: [
        .font: NSFont.systemFont(ofSize: s * 0.2, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 1, green: 0.84, blue: 0.45, alpha: 1), .paragraphStyle: paragraph,
    ])
    latin.draw(in: NSRect(x: body.minX, y: body.midY - s * 0.10, width: body.width, height: s * 0.45))
    han.draw(in: NSRect(x: body.minX, y: body.minY + s * 0.09, width: body.width, height: s * 0.26))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try draw(points * scale).write(to: out.appendingPathComponent(name))
    }
}
