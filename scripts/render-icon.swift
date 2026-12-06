// Packages the approved generated artwork into macOS icons. No image-model call
// is needed to rebuild: source PNGs and their original prompts are in IconSources.
// Usage: swift scripts/render-icon.swift [Assets directory]
import AppKit
import SwiftUI

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Assets")
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let mask = RoundedRectangle(cornerRadius: 215, style: .continuous).path(in: body).cgPath
let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-icons-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: scratch) }

func run(_ tool: String, _ arguments: [String]) {
    let process = Process(); process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    try! process.run(); process.waitUntilExit()
    precondition(process.terminationStatus == 0, "\(tool) failed")
}

func source(_ name: String) -> NSBitmapImageRep {
    let url = output.appendingPathComponent("IconSources/\(name).png")
    guard let image = NSBitmapImageRep(data: try! Data(contentsOf: url)) else { fatalError("Cannot read \(url.path)") }
    return image
}

// Ignore isolated generation specks when locating the tile's opaque silhouette.
func tileBounds(_ image: NSBitmapImageRep) -> CGRect {
    var rows = [Int](repeating: 0, count: image.pixelsHigh)
    var columns = [Int](repeating: 0, count: image.pixelsWide)
    for y in 0..<image.pixelsHigh {
        for x in 0..<image.pixelsWide where (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.95 {
            rows[y] += 1; columns[x] += 1
        }
    }
    let ys = rows.indices.filter { rows[$0] > image.pixelsWide / 10 }
    let xs = columns.indices.filter { columns[$0] > image.pixelsHigh / 10 }
    precondition(!xs.isEmpty && !ys.isEmpty, "No opaque icon tile")
    return CGRect(x: xs.first!, y: ys.first!, width: xs.last! - xs.first! + 1, height: ys.last! - ys.first! + 1)
}

func render(_ source: NSBitmapImageRep, bounds: CGRect, paper: Bool, dev: Bool) -> CGImage {
    // Work on a copy; the accepted source art stays unchanged.
    let pixels = NSBitmapImageRep(data: source.representation(using: .png, properties: [:])!)!
    if dev {
        for y in 0..<pixels.pixelsHigh {
            for x in 0..<pixels.pixelsWide {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                if h > 0.48 && h < 0.82 && s > 0.12 {
                    pixels.setColor(NSColor(calibratedHue: 0.075 + (h - 0.63) * 0.16, saturation: s, brightness: b, alpha: a), atX: x, y: y)
                }
            }
        }
    }
    let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.addPath(mask); ctx.clip()
    // Opaque underlay ensures the rounded tile stays whole at its curved edges.
    ctx.setFillColor((paper ? NSColor(white: 0.97, alpha: 1) : dev ? NSColor(srgbRed: 0.66, green: 0.27, blue: 0.02, alpha: 1) : NSColor(srgbRed: 0.02, green: 0.14, blue: 0.48, alpha: 1)).cgColor)
    ctx.fill(body)
    ctx.interpolationQuality = .high
    ctx.draw(pixels.cgImage!.cropping(to: bounds)!, in: body)
    return ctx.makeImage()!
}

for design in ["Paper", "Monogram"] {
    let input = source(design)
    let bounds = tileBounds(input)
    for dev in [false, true] {
        let name = "AppIcon-" + design + (dev ? "-Dev" : "")
        let iconset = scratch.appendingPathComponent(name + ".iconset")
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        let master = scratch.appendingPathComponent(name + ".png")
        let bitmap = NSBitmapImageRep(cgImage: render(input, bounds: bounds, paper: design == "Paper", dev: dev))
        try bitmap.representation(using: .png, properties: [:])!.write(to: master)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let file = iconset.appendingPathComponent("icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png")
                run("/usr/bin/sips", ["-z", "\(size * scale)", "\(size * scale)", master.path, "--out", file.path])
            }
        }
        run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", output.appendingPathComponent(name + ".icns").path])
        print("Wrote \(name).icns")
    }
}
