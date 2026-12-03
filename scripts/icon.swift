import AppKit

let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for density in [1, 2] {
        let pixels = size * density
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        (AffineTransform(scale: CGFloat(pixels) / 100) as NSAffineTransform).concat()
        NSColor(srgbRed: 0.95, green: 0.93, blue: 0.89, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x:6,y:6,width:88,height:88), xRadius: 22, yRadius: 22).fill()
        NSColor(srgbRed: 0.20, green: 0.18, blue: 0.16, alpha: 1).setFill()
        for point in [CGPoint(x:50,y:61.5), CGPoint(x:38,y:41.5), CGPoint(x:62,y:41.5)] {
            NSBezierPath(ovalIn: NSRect(x:point.x - 6,y:point.y - 6,width:12,height:12)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (density == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: path.appendingPathComponent(name))
    }
}
