import AppKit
import Foundation
import FluidAudio
import CoreML

enum ParakeetCatalog {
    static let ultraVariant = "parakeet-ultra"
    static let v3Variant = "parakeet-tdt-0.6b-v3"
    static let v2Variant = "parakeet-tdt-0.6b-v2"
    static let ctc110mVariant = "parakeet-tdt-ctc-110m"
    static let variants = [ultraVariant, v3Variant, v2Variant, ctc110mVariant]

    static func version(for variant: String) -> AsrModelVersion {
        switch variant {
        case ultraVariant: return .ultra
        case v2Variant: return .v2
        case ctc110mVariant: return .tdtCtc110m
        default: return .v3
        }
    }
}

@MainActor
@Observable
class ParakeetEngine: SpeechToTextEngine {
    static let shared = ParakeetEngine()
    var isInitialized = false
    var isTranscribing = false
    var isLoading = false
    var loadingStage = ""
    var currentModelVariant = ""
    private var manager: AsrManager?
    private var preferredWords: [String] = []
    private var keywordModels: CtcModels?
    private init() {}
    func setPreferredWords(_ words: [String]) { preferredWords = words }

    func loadModel(variant: String) async throws {
        if isInitialized, currentModelVariant == variant, manager != nil { return }
        guard ModelStorage.transcriptionModelReady(variant) else { throw ConversationError.modelsMissing }
        await unload()
        isLoading = true
        loadingStage = "Loading Parakeet model…"
        defer { isLoading = false; loadingStage = "" }
        let version = ParakeetCatalog.version(for: variant)
        let directory = ModelStorage.parakeetCacheDirectory(for: version)
        let models = try await Task.detached(priority: .userInitiated) {
            // loadLocal reads only this folder; FluidAudio's convenience loader can download optional CTC weights.
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            return try AsrModels.loadLocal(from: directory, version: version, configuration: config)
        }.value
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.manager = manager
        currentModelVariant = variant
        isInitialized = true
    }

    func unload() async {
        await manager?.cleanup()
        manager = nil
        keywordModels = nil
        isInitialized = false
        currentModelVariant = ""
    }

    private func result(audioFile: URL, language: String, progress: @escaping @Sendable (Double) -> Void) async throws -> ASRResult {
        guard let manager else { throw ASRError.notInitialized }
        isTranscribing = true
        defer { isTranscribing = false }
        let stream = await manager.transcriptionProgressStream
        let updates = Task {
            do { for try await value in stream { progress(value) } } catch {}
        }
        defer { updates.cancel() }
        var state = try TdtDecoderState(decoderLayers: ParakeetCatalog.version(for: currentModelVariant).decoderLayers)
        let result = try await manager.transcribe(audioFile, decoderState: &state, language: Language(rawValue: language))
        progress(1)
        return result
    }

    func transcribe(audioFile: URL, language: String) async throws -> String {
        let result = try await result(audioFile: audioFile, language: language) { _ in }
        let duration = (try? await ConversationAudioStorage.duration(audioFile)) ?? 0
        let paragraphs = duration > ConversationAlignment.longDictation
            ? ConversationAlignment.paragraphs(in: Self.words(from: result, duration: duration)) : [result.text]
        guard ["en", "auto"].contains(language), !preferredWords.isEmpty, ModelStorage.keywordModelsReady,
              let session = await vocabularySession(transcript: result.text, duration: duration) else {
            return paragraphs.joined(separator: "\n\n")
        }
        let samples = try await Task.detached(priority: .userInitiated) {
            try AudioConverter().resampleAudioFile(audioFile)
        }.value
        guard let output = await session.rescore(text: result.text, tokenTimings: result.tokenTimings ?? [],
                                                 audioSamples: samples), output.wasModified else {
            return paragraphs.joined(separator: "\n\n")
        }
        return Self.keepingParagraphs(paragraphs, in: output.text, replacements: output.replacements.map {
            ($0.wordRange, ParagraphRule.wordCount($0.replacementWord ?? ""))
        })
    }

    /// Puts the paragraph breaks back into the text after the name step, which joins all words with spaces and
    /// can turn two words into one name. If the words do not add up, the text stays one block.
    static func keepingParagraphs(_ paragraphs: [String], in text: String,
                                  replacements: [(range: Range<Int>?, words: Int)]) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        let counts = paragraphs.map(ParagraphRule.wordCount)
        let ranges = replacements.compactMap { item in item.range.map { (range: $0, change: item.words - $0.count) } }
        guard paragraphs.count > 1, ranges.count == replacements.count,
              counts.reduce(0, +) + ranges.reduce(0, { $0 + $1.change }) == words.count else { return text }
        var start = 0
        var breaks = Set<Int>()
        for count in counts.dropLast() {
            start += count
            guard !ranges.contains(where: { $0.range.lowerBound < start && start < $0.range.upperBound }) else { continue }
            breaks.insert(start + ranges.reduce(0) { $1.range.upperBound <= start ? $0 + $1.change : $0 })
        }
        return words.enumerated().reduce(into: "") { output, word in
            if word.offset > 0 { output += breaks.contains(word.offset) ? "\n\n" : " " }
            output += word.element
        }
    }

    /// Preferred words correct English text after decoding: FluidAudio's English CTC keyword spotter
    /// checks each word against the audio and replaces only close matches the audio supports. On a 9.6
    /// minute dictation (2026-12-17) this fixed most listed names; decode-time bias barely moved them.
    /// Its default settings also put names in place of ordinary words that sound alike ("same" became a
    /// listed "Sammy"), so a name never replaces a correctly spelled word and needs a closer spelling,
    /// stricter on long recordings. Wrong names fell from 174 to 1 in 9 hours of meetings (2026-12-21).
    private func vocabularySession(transcript: String, duration: TimeInterval) async -> VocabularyBoostingSession? {
        do {
            let models: CtcModels
            if let keywordModels { models = keywordModels } else {
                models = try await CtcModels.load(from: ModelStorage.keywordModelDirectory)
                keywordModels = models
            }
            return try await VocabularyBoostingSession(
                vocabulary: CustomVocabularyContext(terms: Self.vocabularyTerms(preferredWords, transcript: transcript)),
                ctcModels: models, thresholds: .init(minSimilarity: duration > 600 ? 0.7 : 0.6))
        } catch {
            print("Preferred words unavailable for Parakeet: \(error.localizedDescription)")
            return nil
        }
    }

    /// Each preferred word with the transcript's ordinary words it must never replace, apart from its own
    /// parts: "Santana Row" may still correct "row".
    static func vocabularyTerms(_ names: [String], transcript: String) -> [CustomVocabularyTerm] {
        let ordinary = ordinaryWords(in: transcript)
        return names.map { name in
            let own = Set(name.lowercased().split(separator: " ").map(String.init))
            return CustomVocabularyTerm(text: name, neverReplace: ordinary.filter { !own.contains($0) })
        }
    }

    /// The words of the transcript that the macOS spelling check accepts as English, in lowercase.
    static func ordinaryWords(in text: String) -> [String] {
        let words = Set(text.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) })
        return words.filter { word in
            !word.isEmpty && NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    func transcribeConversation(audioFile: URL, language: String, wordTimestamps: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        let duration = try await ConversationAudioStorage.duration(audioFile)
        let result = try await result(audioFile: audioFile, language: language, progress: progress)
        return Self.words(from: result, duration: duration)
    }

    static func words(from result: ASRResult, duration: TimeInterval) -> [ConversationWord] {
        // FluidAudio's chunked results report duration zero despite valid token timestamps.
        let tokens = (result.tokenTimings ?? []).map {
            ConversationWord(text: $0.token, start: $0.startTime, end: $0.endTime,
                hasReliableTiming: $0.startTime.isFinite && $0.endTime.isFinite && $0.startTime >= 0
                    && $0.endTime > $0.startTime && $0.endTime <= duration + 0.2)
        }
        return ConversationAlignment.preservingText(result.text, words: tokens, start: 0, end: duration)
    }
}
