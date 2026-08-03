import AppKit
import SwiftUI

// Thumbnails for the review list.
//
// Reviewing a proposed name means answering one question — does this name
// describe this picture? — and the earlier list made you open Finder to answer
// it. A 64-point thumbnail beside each row turns that into a glance.
//
// Decoding must go through ImageIO's thumbnail path rather than `NSImage(
// contentsOf:)`. A review list can hold well over a thousand rows, and full
// decodes of Retina screenshots would cost hundreds of megabytes each pass.

private let thumbnailCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 400
    return cache
}()

enum Thumbnailer {
    static func cached(_ url: URL) -> NSImage? {
        thumbnailCache.object(forKey: url.path as NSString)
    }

    /// Runs off the main actor. Returns nil for anything unreadable, which
    /// includes the ordinary case of an iCloud file that is not downloaded yet.
    static func load(_ url: URL, maxPixel: Int) async -> NSImage? {
        if let hit = cached(url) { return hit }
        let path = url.path
        let image = await Task.detached(priority: .utility) { () -> NSImage? in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard
                let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { return nil }
            return NSImage(cgImage: cgImage,
                           size: NSSize(width: cgImage.width, height: cgImage.height))
        }.value
        if let image { thumbnailCache.setObject(image, forKey: path as NSString) }
        return image
    }
}

/// Fixed-size preview tile. Keeps its footprint whether or not the image
/// resolves, so rows never reflow as thumbnails stream in.
///
/// Takes candidates rather than one URL because a review row outlives the name
/// it was written under: once the rename is applied the file answers to the
/// *proposed* name, and looking only for the original leaves every row in an
/// already-applied batch showing a grey placeholder.
struct ScreenshotThumbnail: View {
    let candidates: [URL]
    var side: CGFloat = 56

    @State private var image: NSImage?

    static func firstReadable(_ candidates: [URL]) -> URL? {
        candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private var key: String { candidates.map(\.path).joined(separator: "\u{1}") }

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.smallRadius)
            .fill(Color.primary.opacity(0.05))
            .frame(width: side, height: side)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.smallRadius))
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 15))
                        .foregroundStyle(.quaternary)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: Theme.smallRadius)
                    .strokeBorder(Theme.hairline, lineWidth: 1))
            .task(id: key) {
                for candidate in candidates {
                    if let hit = Thumbnailer.cached(candidate) {
                        image = hit
                        return
                    }
                }
                for candidate in candidates {
                    if let loaded = await Thumbnailer.load(candidate, maxPixel: Int(side * 3)) {
                        image = loaded
                        return
                    }
                }
                image = nil
            }
    }
}
