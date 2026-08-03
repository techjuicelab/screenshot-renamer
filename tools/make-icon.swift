// Turns the supplied square artwork (rounded tile on a white sheet) into a
// macOS-shaped app icon: white sheet removed, tile cropped, re-squircled and
// re-canvased to the proportions Apple uses for Big Sur onward.
//
// Usage: swift make_icon.swift <input.jpg|png> <output.png>

import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: make_icon.swift <input> <output>\n".data(using: .utf8)!)
    exit(2)
}
let inputURL = URL(fileURLWithPath: args[1])
let outputURL = URL(fileURLWithPath: args[2])

guard
    let source = CGImageSourceCreateWithURL(inputURL as CFURL, nil),
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
else {
    FileHandle.standardError.write("cannot read \(inputURL.path)\n".data(using: .utf8)!)
    exit(1)
}

let width = image.width
let height = image.height
let colorSpace = CGColorSpaceCreateDeviceRGB()

// Redraw into a known RGBA8 layout so the pixel walk below is unambiguous.
var pixels = [UInt8](repeating: 0, count: width * height * 4)
pixels.withUnsafeMutableBytes { raw in
    let ctx = CGContext(
        data: raw.baseAddress, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
}

// Find the tile by chroma alone. The artwork sits on white but is not flush
// with it: there is a pale outer glow and a grey drop shadow, and both fool the
// obvious tests. "Not quite white" keeps the glow, and adding a darkness clause
// keeps the shadow — which is what pushed an earlier bounding box 20px past the
// tile on every side and cropped a white rim into the icon. The tile is a
// strong blue (chroma ~190), the glow and the shadow are near-neutral (chroma
// under 20), so the gap between them is wide and unambiguous.
func isTile(_ index: Int) -> Bool {
    let p = index * 4
    let r = Int(pixels[p]), g = Int(pixels[p + 1]), b = Int(pixels[p + 2])
    return max(r, max(g, b)) - min(r, min(g, b)) > 60
}

var minX = width, minY = height, maxX = -1, maxY = -1
for y in 0..<height {
    for x in 0..<width where isTile(y * width + x) {
        if x < minX { minX = x }
        if x > maxX { maxX = x }
        if y < minY { minY = y }
        if y > maxY { maxY = y }
    }
}
guard maxX >= minX, maxY >= minY else {
    FileHandle.standardError.write("no artwork found outside the background\n".data(using: .utf8)!)
    exit(1)
}

// Square the crop about its own centre: the tile is square, and letting the
// bounding box be a few pixels off in one axis would shear the rounded corners.
//
// Then bite 2% off. The tile is drawn with a pale bevel highlight along its top
// and left, which is thicker near the corners than mid-edge; the chroma bounding
// box therefore lands on the blue at mid-edge and still carries a sliver of that
// highlight at the corners. Since the rounded mask below redraws the silhouette
// anyway, cropping slightly inside the tile costs nothing and removes it.
let bounds = max(maxX - minX + 1, maxY - minY + 1)
let cropSide = Int(Double(bounds) * 0.98)
let centerX = (minX + maxX + 1) / 2
let centerY = (minY + maxY + 1) / 2
let cropRect = CGRect(
    x: max(0, min(width - cropSide, centerX - cropSide / 2)),
    y: max(0, min(height - cropSide, centerY - cropSide / 2)),
    width: cropSide, height: cropSide)

guard let cropped = image.cropping(to: cropRect) else {
    FileHandle.standardError.write("crop failed\n".data(using: .utf8)!)
    exit(1)
}

// Apple's macOS grid: 1024 canvas, 824 tile, 185.4 corner radius, and the tile
// sits 12 points above centre to leave room for the shadow underneath.
let canvas: CGFloat = 1024
let tile: CGFloat = 824
let radius: CGFloat = 185.4
let inset = (canvas - tile) / 2
let tileRect = CGRect(x: inset, y: inset + 12, width: tile, height: tile)

guard let ctx = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas),
    bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
else {
    FileHandle.standardError.write("cannot create canvas\n".data(using: .utf8)!)
    exit(1)
}
ctx.interpolationQuality = .high

let shape = CGPath(roundedRect: tileRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// Shadow first, drawn as a filled copy of the shape so the blur follows the
// squircle rather than the bounding box.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22,
              color: NSColor.black.withAlphaComponent(0.22).cgColor)
ctx.addPath(shape)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

// Then the artwork, clipped to the same shape. Clipping rather than trusting
// the source corners keeps the silhouette identical to every other macOS icon
// even though the original tile has its own slightly different radius.
ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
ctx.draw(cropped, in: tileRect)
ctx.restoreGState()

guard
    let out = ctx.makeImage(),
    let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, "public.png" as CFString, 1, nil)
else {
    FileHandle.standardError.write("cannot write \(outputURL.path)\n".data(using: .utf8)!)
    exit(1)
}
CGImageDestinationAddImage(dest, out, nil)
guard CGImageDestinationFinalize(dest) else {
    FileHandle.standardError.write("png finalize failed\n".data(using: .utf8)!)
    exit(1)
}

print("crop \(Int(cropRect.width))px from \(width)x\(height) -> \(Int(canvas))x\(Int(canvas)) at \(outputURL.path)")
