import CoreMedia
import SoundAnalysis

/// Finds laughs with the sound classifier built into macOS, so there is nothing to download. At this
/// threshold 94% of the marks were real laughs on 9 hours of AMI meetings, and 44% of the laughs were
/// found (2026-12-21). Coughs were right only 20% of the time, so only laughter is marked.
nonisolated enum LaughterDetector {
    static let sounds: Set<String> = ["laughter", "giggling", "belly_laugh", "chuckle_chortle", "snicker", "baby_laughter"]
    static let threshold = 0.5

    static func laughs(in url: URL) async throws -> [ConversationLaugh] {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: 1, preferredTimescale: 48_000)
        request.overlapFactor = 0.5
        let analyzer = try SNAudioFileAnalyzer(url: url)
        let observer = Observer()
        try analyzer.add(request, withObserver: observer)
        let finished = await analyzer.analyze()
        if let error = observer.error { throw error }
        guard finished else { throw ConversationError.invalidAudio }
        return join(observer.windows)
    }

    /// Overlapping windows are one laugh.
    static func join(_ windows: [ConversationLaugh]) -> [ConversationLaugh] {
        windows.sorted { $0.start < $1.start }.reduce(into: []) { laughs, window in
            if let last = laughs.last, window.start < last.end {
                laughs[laughs.count - 1] = ConversationLaugh(start: last.start, end: max(last.end, window.end))
            } else {
                laughs.append(window)
            }
        }
    }

    /// Collects the windows that hold a laugh. SoundAnalysis calls it from one queue, before `analyze` returns.
    private final class Observer: NSObject, SNResultsObserving, @unchecked Sendable {
        var windows: [ConversationLaugh] = []
        var error: Error?

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult,
                  result.classifications.contains(where: { sounds.contains($0.identifier) && $0.confidence >= threshold })
            else { return }
            windows.append(ConversationLaugh(start: result.timeRange.start.seconds, end: result.timeRange.end.seconds))
        }

        func request(_ request: SNRequest, didFailWithError error: Error) { self.error = error }
    }
}
