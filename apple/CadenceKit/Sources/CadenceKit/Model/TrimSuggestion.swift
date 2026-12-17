import CryptoKit
import Foundation

/// Looks up where the music in a YouTube video starts and stops, on
/// SponsorBlock (sponsor.ajay.app), a community list of the non-music parts
/// of videos. Only the first characters of a hash of the video's id are
/// sent, so the service is not told which video is being asked about.
enum TrimSuggestion {
    struct Marks: Equatable {
        /// Seconds into the video at which the music starts.
        var start: TimeInterval?
        /// Seconds into the video at which the music ends.
        var end: TimeInterval?
    }

    enum Failure: Error { case offline }

    private struct Video: Decodable {
        var videoID: String
        var segments: [Segment]
    }

    private struct Segment: Decodable {
        var category: String?
        var segment: [Double]
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Cadence (personal music player)"]
        return URLSession(configuration: config)
    }()

    /// The id of the video a song was saved from, if it came from YouTube.
    static func videoID(from link: String?) -> String? {
        guard let link, let components = URLComponents(string: link), let host = components.host?.lowercased() else {
            return nil
        }
        let id: String?
        if host == "youtu.be" {
            id = components.path.split(separator: "/").first.map(String.init)
        } else if host.hasSuffix("youtube.com") {
            id = components.queryItems?.first { $0.name == "v" }?.value
        } else {
            id = nil
        }
        guard let id, id.count == 11, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        return id
    }

    /// The first four characters of the id's SHA-256, which is all the
    /// service is given.
    static func hashPrefix(of videoID: String) -> String {
        SHA256.hash(data: Data(videoID.utf8)).prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    /// Marks for a video, nil when nobody has marked it. Throws when the
    /// service cannot be reached.
    static func find(videoID: String, duration: TimeInterval) async throws -> Marks? {
        guard let url = URL(string: "https://sponsor.ajay.app/api/skipSegments/\(hashPrefix(of: videoID))?category=music_offtopic") else {
            return nil
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw Failure.offline
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.offline }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw Failure.offline }
        return marks(in: data, videoID: videoID, duration: duration)
    }

    /// Read the service's answer: a list of videos sharing the hash prefix,
    /// each with the stretches that are not music. Only a stretch at the
    /// very start or the very end can be trimmed off.
    static func marks(in data: Data, videoID: String, duration: TimeInterval) -> Marks? {
        guard let videos = try? JSONDecoder().decode([Video].self, from: data),
              let video = videos.first(where: { $0.videoID == videoID })
        else { return nil }
        var marks = Marks()
        for part in video.segments where part.segment.count == 2 && (part.category ?? "music_offtopic") == "music_offtopic" {
            let from = part.segment[0], to = part.segment[1]
            guard from.isFinite, to.isFinite, to > from else { continue }
            if from <= 2, to < duration - 1 {
                marks.start = max(marks.start ?? 0, to)
            } else if duration > 0, to >= duration - 2, from > 1 {
                marks.end = min(marks.end ?? duration, from)
            }
        }
        if let start = marks.start, let end = marks.end, end - start < 1 { return nil }
        return marks.start == nil && marks.end == nil ? nil : marks
    }
}
