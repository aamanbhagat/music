import CoreBindings
import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

/// Pictures already read from disk, so lists do not load them again while
/// scrolling.
enum ArtCache {
    private static let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 400
        return cache
    }()

    static func cached(_ path: String) -> Image? {
        cache.object(forKey: path as NSString).map(image(from:))
    }

    static func load(_ path: String) async -> Image? {
        if let known = cached(path) { return known }
        let loaded = await Task.detached(priority: .utility) { () -> Image? in
            guard let platform = PlatformImage(contentsOfFile: path) else { return nil }
            cache.setObject(platform, forKey: path as NSString)
            return image(from: platform)
        }.value
        return loaded
    }

    private static func image(from platform: PlatformImage) -> Image {
        #if os(macOS)
        Image(nsImage: platform)
        #else
        Image(uiImage: platform)
        #endif
    }
}

/// Square artwork for a track, album or playlist. Shows the stored image
/// when there is one and a generated tile otherwise.
public struct ArtworkView: View {
    let seed: String
    let imagePath: String?
    var cornerRadius: CGFloat

    @State private var image: Image?

    public init(seed: String, imagePath: String? = nil, cornerRadius: CGFloat = Theme.cornerRadius) {
        self.seed = seed
        self.imagePath = imagePath
        self.cornerRadius = cornerRadius
        _image = State(initialValue: imagePath.flatMap(ArtCache.cached))
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image {
                    image.resizable().scaledToFill()
                } else {
                    GeneratedTile(seed: seed)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: imagePath) {
            guard let imagePath else {
                image = nil
                return
            }
            image = await ArtCache.load(imagePath)
        }
        .accessibilityHidden(true)
    }
}

private struct GeneratedTile: View {
    let seed: String

    var body: some View {
        let (first, second) = Theme.colors(for: seed)
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                LinearGradient(colors: [first, second], startPoint: .topLeading, endPoint: .bottomTrailing)
                CadenceMark()
                    .fill(.white.opacity(0.26))
                    .frame(width: side * 0.56, height: side * 0.4)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// A song's artwork, blurred until only its colours are left, with a scrim
/// that keeps white text readable on any picture.
struct ArtBackdrop: View {
    let seed: String
    let imagePath: String?
    /// How dark the scrim gets at the bottom.
    var depth: Double = 0.62

    @State private var image: Image?

    var body: some View {
        let (first, second) = Theme.colors(for: seed)
        ZStack {
            LinearGradient(colors: [first, second], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let image {
                Color.clear
                    .overlay {
                        image.resizable().scaledToFill()
                            .blur(radius: 60, opaque: true)
                            .saturation(1.45)
                    }
                    .clipped()
                    .transition(.opacity)
            }
            LinearGradient(
                colors: [.black.opacity(depth * 0.45), .black.opacity(depth)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .animation(.easeInOut(duration: 0.5), value: imagePath)
        .task(id: imagePath) {
            guard let imagePath else {
                image = nil
                return
            }
            image = await ArtCache.load(imagePath)
        }
        .accessibilityHidden(true)
    }
}

extension ArtworkView {
    /// Artwork for a track, resolving its stored image through the model.
    init(track: Track, model: AppModel, cornerRadius: CGFloat = Theme.cornerRadius) {
        self.init(
            seed: track.artSeed,
            imagePath: track.artPath(in: model),
            cornerRadius: cornerRadius
        )
    }
}

extension ArtBackdrop {
    init(track: Track?, model: AppModel, depth: Double = 0.62) {
        self.init(seed: track?.artSeed ?? "cadence", imagePath: track?.artPath(in: model), depth: depth)
    }
}

extension Track {
    /// Where this song's picture is on disk, if it has one.
    @MainActor
    func artPath(in model: AppModel) -> String? {
        artRelPath.map { model.core.absolutePath(relPath: $0) }
    }
}
