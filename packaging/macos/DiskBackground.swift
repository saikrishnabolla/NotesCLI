import AppKit

// Keep the two drop targets and their labels live in Finder. Draw only the instructions.
let size = NSSize(width: 628, height: 368)
let ink = NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1)
let image = NSImage(size: size)

func drawTitle(_ text: String, top: CGFloat, font: NSFont, color: NSColor) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let bounds = (text as NSString).size(withAttributes: attributes)
    (text as NSString).draw(at: NSPoint(x: (size.width - bounds.width) / 2, y: size.height - top - bounds.height),
                            withAttributes: attributes)
}

func drawInstructions() {
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    drawTitle("Drag Notes CLI to Applications", top: 36, font: .systemFont(ofSize: 24, weight: .semibold), color: ink)
    drawTitle("Then open Notes CLI from Applications.", top: 294, font: .systemFont(ofSize: 16),
              color: NSColor(white: 0.32, alpha: 1))

    // A single yellow pencil stroke follows the direction of the drag.
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 262, y: 201))
    arrow.curve(to: NSPoint(x: 363, y: 202), controlPoint1: NSPoint(x: 292, y: 209),
                controlPoint2: NSPoint(x: 331, y: 208))
    arrow.move(to: NSPoint(x: 345, y: 221))
    arrow.line(to: NSPoint(x: 365, y: 202))
    arrow.line(to: NSPoint(x: 341, y: 187))
    arrow.lineWidth = 6
    arrow.lineJoinStyle = .round
    arrow.lineCapStyle = .round
    NSColor(srgbRed: 0.92, green: 0.61, blue: 0.01, alpha: 1).setStroke()
    arrow.stroke()
}

for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                  pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    drawInstructions()
    NSGraphicsContext.restoreGraphicsState()
    image.addRepresentation(bitmap)
}
try image.tiffRepresentation!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
