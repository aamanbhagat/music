import CadenceShared
import Foundation
import UniformTypeIdentifiers

/// Pulls the YouTube link out of what the share sheet hands over. Apps share
/// a URL, text with a URL in it, or both.
enum ShareInput {
    static func findLink(in items: [NSExtensionItem]) async -> URL? {
        var texts: [String] = []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let value = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier),
                   let url = url(from: value), LinkFinder.isYouTube(url)
                {
                    return url
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let value = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier),
                   let text = text(from: value)
                {
                    texts.append(text)
                }
            }
            if let text = item.attributedContentText?.string { texts.append(text) }
        }
        return texts.lazy.compactMap(LinkFinder.firstYouTubeLink(in:)).first
    }

    private static func url(from value: NSSecureCoding) -> URL? {
        if let url = value as? URL { return url }
        if let text = text(from: value) { return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func text(from value: NSSecureCoding) -> String? {
        if let text = value as? String { return text }
        if let text = value as? NSAttributedString { return text.string }
        if let data = value as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }
}
