import CoreBindings
import SwiftUI

#if os(macOS)
import AppKit
private typealias PlatformImage = NSImage
#else
import UIKit
private typealias PlatformImage = UIImage
#endif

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
        .task(id: imagePath) { await load() }
        .accessibilityHidden(true)
    }

    private func load() async {
        guard let imagePath else {
            image = nil
            return
        }
        let loaded = await Task.detached(priority: .utility) { () -> Image? in
            guard let platform = PlatformImage(contentsOfFile: imagePath) else { return nil }
            #if os(macOS)
            return Image(nsImage: platform)
            #else
            return Image(uiImage: platform)
            #endif
        }.value
        image = loaded
    }
}

private struct GeneratedTile: View {
    let seed: String

    var body: some View {
        let (first, second) = Theme.colors(for: seed)
        ZStack {
            LinearGradient(colors: [first, second], startPoint: .topLeading, endPoint: .bottomTrailing)
            CadenceMark()
                .fill(.white.opacity(0.22))
                .padding(.horizontal, 22)
                .padding(.vertical, 30)
                .scaledToFit()
        }
    }
}

extension ArtworkView {
    /// Artwork for a track, resolving its stored image through the model.
    init(track: Track, model: AppModel, cornerRadius: CGFloat = Theme.cornerRadius) {
        self.init(
            seed: track.artSeed,
            imagePath: track.artRelPath.map { model.core.absolutePath(relPath: $0) },
            cornerRadius: cornerRadius
        )
    }
}
