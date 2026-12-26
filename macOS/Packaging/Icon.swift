import AppKit

// Draw the original vector artwork at each icon scale, without resizing the Windows PNG.
guard CommandLine.arguments.count == 3,
      let image = NSImage(contentsOfFile: CommandLine.arguments[1]) else {
    fputs("Usage: swift Icon.swift <app-icon.svg> <AppIcon.iconset>\n", stderr)
    exit(1)
}
image.cacheMode = .never
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func render(_ pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32),
          let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw CocoaError(.fileWriteUnknown)
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = graphics
    graphics.imageInterpolation = .high
    let size = CGFloat(pixels)
    let canvas = CGRect(x: 0, y: 0, width: size, height: size)
    let context = graphics.cgContext
    context.clear(canvas)
    // The source tile occupies 232 of 256 units. Pad it to macOS's ~80% visual footprint.
    let inset = (size * 0.056).rounded()
    context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.025,
                      color: NSColor.black.withAlphaComponent(0.28).cgColor)
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    image.draw(in: canvas.insetBy(dx: inset, dy: inset), from: .zero, operation: .sourceOver, fraction: 1)
    context.endTransparencyLayer()
    graphics.flushGraphics()
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let file = output.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        try render(points * scale).write(to: file)
    }
}
