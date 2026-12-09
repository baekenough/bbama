#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir> [source-image-path]\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let sourceImage: NSImage? = {
    if CommandLine.arguments.count >= 3 {
        return NSImage(contentsOfFile: CommandLine.arguments[2])
    }
    return nil
}()

/// Renders a macOS Sequoia-style squircle app icon with proper outer margin, soft drop shadow, and subtle glass rim.
func renderIconPNG(pixels: Int, source: NSImage?) -> Data? {
    let s = CGFloat(pixels)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high

    // Apple HIG macOS icon grid: ~9.8% transparent padding, ~22.4% corner radius of icon rect
    let inset = s * 0.098
    let iconRect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = iconRect.width * 0.224
    let squircle = NSBezierPath(roundedRect: iconRect, xRadius: cornerRadius, yRadius: cornerRadius)

    // 1. Soft macOS Dock/Finder drop shadow
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
    shadow.shadowBlurRadius = s * 0.045
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.018)
    shadow.set()
    NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.20, alpha: 1.0).setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    // 2. Clip to squircle and draw source artwork (or fallback gradient)
    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    if let source {
        source.draw(
            in: iconRect,
            from: NSRect(origin: .zero, size: source.size),
            operation: .sourceOver,
            fraction: 1.0
        )
    } else {
        let grad = NSGradient(colors: [
            NSColor(calibratedRed: 0.09, green: 0.12, blue: 0.28, alpha: 1.0),
            NSColor(calibratedRed: 0.34, green: 0.16, blue: 0.62, alpha: 1.0)
        ])!
        grad.draw(in: squircle, angle: -45)
    }

    // Subtle top specular highlight for glass feel
    let topGloss = NSGradient(colors: [
        NSColor.white.withAlphaComponent(0.20),
        NSColor.white.withAlphaComponent(0.0)
    ])!
    let glossRect = NSRect(
        x: iconRect.minX,
        y: iconRect.midY,
        width: iconRect.width,
        height: iconRect.height * 0.5
    )
    topGloss.draw(in: glossRect, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // 3. Crisp inner 1px specular border
    NSColor.white.withAlphaComponent(0.22).setStroke()
    squircle.lineWidth = max(1.0, s * 0.008)
    squircle.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    if let png = renderIconPNG(pixels: px, source: sourceImage) {
        try png.write(to: outDir.appendingPathComponent(filename))
    }
}
