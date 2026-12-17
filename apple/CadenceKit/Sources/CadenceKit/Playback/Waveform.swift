import CoreBindings
import Foundation

/// The outline of each song: how loud it is from start to end, as a row of
/// bars. Worked out once per song by decoding it, then kept next to the
/// library so the scrubber can draw it at once.
final class WaveformStore: @unchecked Sendable {
    /// Bars per song.
    static let barCount = 160

    private let core: CadenceCore
    private let lock = NSLock()
    private var memory: [String: [Float]] = [:]

    init(core: CadenceCore) {
        self.core = core
    }

    private func fileURL(for trackID: String) -> URL {
        URL(fileURLWithPath: core.absolutePath(relPath: "waves/\(trackID).wf"))
    }

    /// The outline if it has been worked out before.
    func cached(_ trackID: String) -> [Float]? {
        lock.lock()
        let known = memory[trackID]
        lock.unlock()
        if let known { return known }
        guard let data = try? Data(contentsOf: fileURL(for: trackID)), data.count == Self.barCount else {
            return nil
        }
        let bars = data.map { Float($0) / 255 }
        remember(bars, for: trackID)
        return bars
    }

    private func remember(_ bars: [Float], for trackID: String) {
        lock.lock()
        memory[trackID] = bars
        lock.unlock()
    }

    func save(_ bars: [Float], for trackID: String) {
        guard bars.count == Self.barCount else { return }
        remember(bars, for: trackID)
        let url = fileURL(for: trackID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = bars.map { UInt8(min(max($0, 0), 1) * 255) }
        try? Data(bytes).write(to: url, options: .atomic)
    }

    /// The outline of a song, decoding it now if nobody has yet.
    func waveform(for track: Track) async -> [Float]? {
        if let known = cached(track.id) { return known }
        let core = self.core
        let scanned = await Task.detached(priority: .userInitiated) { () -> [Float]? in
            let url = URL(fileURLWithPath: core.absolutePath(relPath: track.relPath))
            return (try? AudioScanner.scan(url, measureLoudness: false))?.waveform
        }.value
        if let scanned { save(scanned, for: track.id) }
        return scanned
    }

    /// The bars for the part of a song that is played: all of them, or
    /// the stretch between its trim marks.
    static func visible(_ bars: [Float], of track: Track) -> [Float] {
        guard track.isTrimmed, track.durationMs > 0, !bars.isEmpty else { return bars }
        let count = Double(bars.count)
        let length = Double(track.durationMs)
        let first = Int((Double(track.trimStartMs ?? 0) / length * count).rounded(.down))
        let last = Int((Double(track.trimEndMs ?? track.durationMs) / length * count).rounded(.up))
        let from = min(max(first, 0), bars.count - 1)
        let to = min(max(last, from + 1), bars.count)
        return Array(bars[from..<to])
    }

    /// Turn summed energy per bar into heights between 0 and 1.
    static func heights(sumOfSquares: [Double], counts: [Int]) -> [Float] {
        let rms = zip(sumOfSquares, counts).map { sum, count in count > 0 ? (sum / Double(count)).squareRoot() : 0 }
        guard let loudest = rms.max(), loudest > 0 else {
            return [Float](repeating: 0, count: rms.count)
        }
        // The square root keeps quiet passages visible next to loud ones.
        return rms.map { Float(($0 / loudest).squareRoot()) }
    }
}
