#!/usr/bin/env swift
// Draw the dark and tinted versions of the Classic icon from the same geometry.
//   swift Scripts/make-icon-appearances.swift [OUTPUT_DIR]
// The coordinates are traced from AppIcon1024.png (top-left origin). If that
// artwork changes, update them and run Tests/offline/IconAppearance.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let side = 1024

func drawMark(in context: CGContext, first: CGColor, second: CGColor) {
    context.translateBy(x: 0, y: CGFloat(side))
    context.scaleBy(x: 1, y: -1)
    for (offset, color) in [(CGFloat(0), first), (270, second)] {
        let chevron = CGMutablePath()
        chevron.addLines(between: [CGPoint(x: 200, y: 282), CGPoint(x: 278, y: 282), CGPoint(x: 548, y: 512),
                                   CGPoint(x: 278, y: 742), CGPoint(x: 200, y: 742), CGPoint(x: 470, y: 512)],
                         transform: CGAffineTransform(translationX: offset, y: 0))
        chevron.closeSubpath()
        context.addPath(chevron)
        context.setFillColor(color)
        context.fillPath()
    }
    // The bar covers the second chevron's tip, so it is always opaque.
    context.addPath(CGPath(roundedRect: CGRect(x: 800, y: 282, width: 84, height: 460),
                           cornerWidth: 28, cornerHeight: 28, transform: nil))
    context.setFillColor(first)
    context.fillPath()
}

func write(_ image: CGImage, _ url: URL) {
    guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Can't write \(url.path)")
    }
    CGImageDestinationAddImage(file, image, nil)
    guard CGImageDestinationFinalize(file) else { fatalError("Can't write \(url.path)") }
    print(url.path)
}

let folder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
    ?? "iOS/Assets.xcassets/AppIcon.appiconset", isDirectory: true)

// Transparent, so the system's dark background shows through. The second
// chevron keeps the slightly softer white of the light icon.
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
let dark = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
drawMark(in: dark, first: CGColor(colorSpace: rgb, components: [1, 1, 1, 1])!,
         second: CGColor(colorSpace: rgb, components: [0.95, 0.945, 0.972, 1])!)
write(dark.makeImage()!, folder.appendingPathComponent("AppIconDark1024.png"))

// Grayscale on black. The system multiplies in the person's tint.
let gray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!
let tinted = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: gray,
                       bitmapInfo: CGImageAlphaInfo.none.rawValue)!
tinted.setFillColor(CGColor(colorSpace: gray, components: [0, 1])!)
tinted.fill(CGRect(x: 0, y: 0, width: side, height: side))
drawMark(in: tinted, first: CGColor(colorSpace: gray, components: [1, 1])!,
         second: CGColor(colorSpace: gray, components: [0.8, 1])!)
write(tinted.makeImage()!, folder.appendingPathComponent("AppIconTinted1024.png"))
