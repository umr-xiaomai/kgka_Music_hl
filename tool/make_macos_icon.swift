#!/usr/bin/env swift
// Generate Apple HIG-compliant macOS AppIcon PNGs (padded squircle with subtle shadow)
// from lib/assets/logo.png using native AppKit/CoreGraphics (zero third-party dependencies).
//
// Usage: swift tool/make_macos_icon.swift [project_root]

import AppKit
import Foundation

let rootPath = CommandLine.arguments.count > 1
  ? CommandLine.arguments[1]
  : FileManager.default.currentDirectoryPath

let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
let sourceURL = rootURL.appendingPathComponent("lib/assets/logo.png")
let outputDir = rootURL.appendingPathComponent(
  "macos/Runner/Assets.xcassets/AppIcon.appiconset",
  isDirectory: true
)

guard let sourceImage = NSImage(contentsOf: sourceURL),
      let sourceCGImage = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
  fputs("Error: failed to read source icon at \(sourceURL.path)\n", stderr)
  exit(1)
}

func renderMasterIcon(size: Int) -> CGImage {
  let width = size
  let height = size
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

  guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: bitmapInfo.rawValue
  ) else {
    fputs("Error: failed to create CGContext\n", stderr)
    exit(1)
  }

  let s = CGFloat(size)
  // Apple HIG Big Sur+ icon grid: 824x824 inner tile inside 1024x1024 canvas (~9.76% margin).
  let inset = s * (100.0 / 1024.0)
  let tileRect = CGRect(x: inset, y: inset, width: s - inset * 2.0, height: s - inset * 2.0)
  let cornerRadius = tileRect.width * 0.2237

  let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = nsCtx

  // Subtle ambient drop shadow matching native macOS Dock icons.
  let clipPath = NSBezierPath(roundedRect: tileRect, xRadius: cornerRadius, yRadius: cornerRadius)
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * (10.0 / 1024.0)),
    blur: s * (16.0 / 1024.0),
    color: NSColor(calibratedWhite: 0, alpha: 0.26).cgColor
  )
  NSColor.black.setFill()
  clipPath.fill()
  ctx.restoreGState()

  // Draw rounded artwork cleanly clipped inside tileRect.
  ctx.saveGState()
  clipPath.addClip()
  ctx.interpolationQuality = .high
  ctx.draw(sourceCGImage, in: tileRect)
  ctx.restoreGState()

  // Subtle 1px inner highlight stroke for crispness in dark mode Docks.
  let strokePath = NSBezierPath(
    roundedRect: tileRect.insetBy(dx: max(0.5, s / 1024.0), dy: max(0.5, s / 1024.0)),
    xRadius: max(1.0, cornerRadius - s / 1024.0),
    yRadius: max(1.0, cornerRadius - s / 1024.0)
  )
  strokePath.lineWidth = max(1.0, s * (2.0 / 1024.0))
  NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
  strokePath.stroke()

  NSGraphicsContext.restoreGraphicsState()

  guard let image = ctx.makeImage() else {
    fputs("Error: failed to render CGImage\n", stderr)
    exit(1)
  }
  return image
}

func savePNG(_ cgImage: CGImage, size: Int, to url: URL) {
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
  guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: bitmapInfo.rawValue
  ) else {
    fputs("Error: failed to allocate resize context for \(size)\n", stderr)
    exit(1)
  }
  ctx.interpolationQuality = .high
  ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
  guard let resized = ctx.makeImage() else {
    fputs("Error: failed to resize icon \(size)\n", stderr)
    exit(1)
  }
  let rep = NSBitmapImageRep(cgImage: resized)
  rep.size = NSSize(width: size, height: size)
  guard let data = rep.representation(using: .png, properties: [:]) else {
    fputs("Error: failed to encode PNG for \(size)\n", stderr)
    exit(1)
  }
  do {
    try data.write(to: url, options: .atomic)
    print("  ✓ \(url.lastPathComponent) (\(size)x\(size), \(data.count) bytes)")
  } catch {
    fputs("Error: failed to write \(url.path): \(error)\n", stderr)
    exit(1)
  }
}

let master = renderMasterIcon(size: 1024)
let sizes = [16, 32, 64, 128, 256, 512, 1024]
for size in sizes {
  let outURL = outputDir.appendingPathComponent("app_icon_\(size).png")
  savePNG(master, size: size, to: outURL)
}
print("✅ Generated macOS AppIcon set in \(outputDir.path)")
