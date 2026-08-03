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
    /// Keyed by size as well as path. Keying on path alone meant the 56-point
    /// row thumbnail satisfied the request for a full-window preview, and the
    /// preview opened as a blurry postage stamp.
    private static func key(_ url: URL, _ maxPixel: Int) -> NSString {
        "\(url.path)|\(maxPixel)" as NSString
    }

    static func cached(_ url: URL, maxPixel: Int) -> NSImage? {
        thumbnailCache.object(forKey: key(url, maxPixel))
    }

    /// Runs off the main actor. Returns nil for anything unreadable, which
    /// includes the ordinary case of an iCloud file that is not downloaded yet.
    static func load(_ url: URL, maxPixel: Int) async -> NSImage? {
        if let hit = cached(url, maxPixel: maxPixel) { return hit }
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
        if let image { thumbnailCache.setObject(image, forKey: key(url, maxPixel)) }
        return image
    }
}

/// Full-size render for the preview sheet. Separate from `ScreenshotThumbnail`
/// because it has to fill whatever space it is given rather than hold a fixed
/// square, and because a miss here deserves an explanation rather than a glyph.
struct FullPreviewImage: View {
    let candidates: [URL]

    @State private var image: NSImage?
    @State private var resolved = false

    private var key: String { candidates.map(\.path).joined(separator: "\u{1}") }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .fill(Color.primary.opacity(0.05))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
            } else if resolved {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 28)).foregroundStyle(.tertiary)
                    Text(tr("이 파일을 읽을 수 없습니다. iCloud에서 아직 내려받지 않았거나, 이 폴더에 대한 접근 권한이 없을 수 있습니다.",
                            "Could not read this file. It may not be downloaded from iCloud yet, or the app may not have access to this folder."))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius)
                .strokeBorder(Theme.hairline, lineWidth: 1))
        .task(id: key) {
            resolved = false
            image = nil
            for candidate in candidates {
                if let loaded = await Thumbnailer.load(candidate, maxPixel: 2400) {
                    image = loaded
                    break
                }
            }
            resolved = true
        }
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
                    if let hit = Thumbnailer.cached(candidate, maxPixel: Int(side * 3)) {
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
