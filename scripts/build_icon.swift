#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Usage: swift scripts/build_icon.swift [path/to/bloom_logo.png]
let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let inputURL = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : cwd.appendingPathComponent("Assets/bloom_logo.png")
let outputICNS = cwd.appendingPathComponent("Assets/AppIcon.icns")
let iconsetURL = cwd.appendingPathComponent("Assets/AppIcon.iconset")

let fm = FileManager.default
guard fm.fileExists(atPath: inputURL.path) else {
    fputs("ERROR: Input logo not found at \(inputURL.path)\n", stderr)
    exit(1)
}
guard let sourceImage = NSImage(contentsOf: inputURL),
      let sourceCG = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("ERROR: Could not decode image at \(inputURL.path)\n", stderr)
    exit(1)
}

func renderMasterIcon(size: CGFloat) -> CGImage? {
    let px = Int(size)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: px,
            height: px,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }

    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    ctx.interpolationQuality = .high

    let scale = size / 1024.0
    let tileSize = 824.0 * scale
    let tileOrigin = 100.0 * scale
    let cornerRadius = 185.0 * scale
    let tileRect = CGRect(x: tileOrigin, y: tileOrigin, width: tileSize, height: tileSize)
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Subtle native Dock drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12.0 * scale),
        blur: 24.0 * scale,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22)
    )
    ctx.addPath(tilePath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Artwork clipped cleanly inside the Apple HIG rounded square (aspect fill)
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    let imgW = CGFloat(sourceCG.width)
    let imgH = CGFloat(sourceCG.height)
    let fillScale = max(tileRect.width / imgW, tileRect.height / imgH)
    let drawW = imgW * fillScale
    let drawH = imgH * fillScale
    let drawRect = CGRect(
        x: tileRect.midX - drawW * 0.5,
        y: tileRect.midY - drawH * 0.5,
        width: drawW,
        height: drawH
    )
    ctx.draw(sourceCG, in: drawRect)
    ctx.restoreGState()

    // Razor-thin inner rim stroke so light artwork stays crisp on light wallpapers
    ctx.saveGState()
    let inset = 0.75 * scale
    let rimRect = tileRect.insetBy(dx: inset, dy: inset)
    let rimPath = CGPath(roundedRect: rimRect, cornerWidth: cornerRadius - inset, cornerHeight: cornerRadius - inset, transform: nil)
    ctx.addPath(rimPath)
    ctx.setLineWidth(1.5 * scale)
    ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.08))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to url: URL, pixelSize: Int) throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "BuildIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "CGContext init failed"])
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    guard let scaled = ctx.makeImage() else {
        throw NSError(domain: "BuildIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "makeImage failed"])
    }
    let rep = NSBitmapImageRep(cgImage: scaled)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "BuildIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "PNG encode failed"])
    }
    try png.write(to: url, options: .atomic)
}

guard let master = renderMasterIcon(size: 1024) else {
    fputs("ERROR: Failed to render 1024x1024 master icon\n", stderr)
    exit(1)
}

try? fm.removeItem(at: iconsetURL)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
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

for (filename, px) in specs {
    try writePNG(master, to: iconsetURL.appendingPathComponent(filename), pixelSize: px)
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", outputICNS.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("ERROR: iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}

try? fm.removeItem(at: iconsetURL)
print("Generated \(outputICNS.path)")
