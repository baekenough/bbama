#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-dmg-bg.swift <output-png-path>\n", stderr)
    exit(1)
}

let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
let width = 600
let height = 380

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: width * 2,
    pixelsHigh: height * 2,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .calibratedRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else { exit(1) }
rep.size = NSSize(width: width, height: height)

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = ctx

let rect = NSRect(x: 0, y: 0, width: width, height: height)
let bgGrad = NSGradient(colors: [
    NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.16, alpha: 1.0),
    NSColor(calibratedRed: 0.13, green: 0.10, blue: 0.27, alpha: 1.0),
    NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.19, alpha: 1.0)
])!
bgGrad.draw(in: rect, angle: -25)

// Subtle glowing radial orb in center
let glowRect = NSRect(x: 150, y: 70, width: 300, height: 240)
let glowPath = NSBezierPath(ovalIn: glowRect)
let glowGrad = NSGradient(
    starting: NSColor(calibratedRed: 0.45, green: 0.28, blue: 0.90, alpha: 0.18),
    ending: NSColor(calibratedRed: 0.45, green: 0.28, blue: 0.90, alpha: 0.0)
)!
glowGrad.draw(in: glowPath, relativeCenterPosition: .zero)

// Title at top
let titleStyle = NSMutableParagraphStyle()
titleStyle.alignment = .center
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 22, weight: .bold),
    .foregroundColor: NSColor.white.withAlphaComponent(0.95),
    .paragraphStyle: titleStyle
]
NSString(string: "bbama").draw(in: NSRect(x: 0, y: height - 56, width: width, height: 30), withAttributes: titleAttrs)

let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
    .foregroundColor: NSColor.white.withAlphaComponent(0.62),
    .paragraphStyle: titleStyle
]
NSString(string: "Applications 폴더로 드래그하여 설치하세요").draw(
    in: NSRect(x: 0, y: 28, width: width, height: 22),
    withAttributes: subAttrs
)

// Clean arrow in the center between bbama.app (left) and Applications (right)
let arrowPath = NSBezierPath()
let cy = CGFloat(height) / 2.0 + 4.0
arrowPath.move(to: NSPoint(x: 266, y: cy))
arrowPath.line(to: NSPoint(x: 330, y: cy))
arrowPath.move(to: NSPoint(x: 318, y: cy + 10))
arrowPath.line(to: NSPoint(x: 332, y: cy))
arrowPath.line(to: NSPoint(x: 318, y: cy - 10))
arrowPath.lineWidth = 3.0
arrowPath.lineCapStyle = .round
arrowPath.lineJoinStyle = .round
NSColor(calibratedRed: 0.60, green: 0.72, blue: 1.0, alpha: 0.75).setStroke()
arrowPath.stroke()

NSGraphicsContext.restoreGraphicsState()

if let png = rep.representation(using: .png, properties: [:]) {
    try png.write(to: outURL)
}
