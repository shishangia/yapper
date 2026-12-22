import CoreML
import FluidAudio
import Foundation

enum CohereCatalog {
    static let variant = "cohere-transcribe-2.0"
    static let nanoVariant = "cohere-transcribe-2.0-nano"
    static let languages = Set(CohereAsrConfig.Language.allCases.map(\.rawValue))

    /// The file sets `CoherePipeline` can load, newest first: the one FluidAudio downloads now, and the 0.18.7
    /// one that installs from Yapper 1.4.2 and earlier have (v4 decoder, no separate cross-attention model).
    static func requiredFileSets(for variant: String) -> [Set<String>] {
        typealias Files = ModelNames.CohereTranscribe
        return [
            variant == nanoVariant ? Files.requiredModelsNanoWithWordTimestamps : Files.requiredModelsWithWordTimestamps,
            [Files.encoderV3CompiledFile, Files.decoderCacheExternalV4CompiledFile, Files.alignmentHeadCompiledFile,
             Files.vocab, Files.alignmentTokenizer],
        ]
    }

    static func model(for variant: String) -> CohereAsrConfig.Model {
        variant == nanoVariant ? .transcribe2Nano : .transcribe2
    }
}

/// Cohere Transcribe 2.0 (FP16; INT8 breaks it) and 2.0 Nano (INT8 encoder) through FluidAudio. Neither
/// takes a word list.
@MainActor
@Observable
final class CohereEngine: SpeechToTextEngine {
    static let shared = CohereEngine()
    var isInitialized = false
    var isTranscribing = false
    var isLoading = false
    var loadingStage = ""
    var currentModelVariant = ""
    private var models: CoherePipeline.LoadedModels?
    private let pipeline = CoherePipeline()
    private init() {}
    func setPreferredWords(_ words: [String]) {}

    func loadModel(variant: String) async throws {
        if isInitialized, currentModelVariant == variant, models != nil { return }
        guard ModelStorage.transcriptionModelReady(variant) else { throw ConversationError.modelsMissing }
        await unload()
        isLoading = true
        loadingStage = "Loading Cohere model…"
        defer { isLoading = false; loadingStage = "" }
        let directory = ModelStorage.cohereDirectory(for: variant)
        let model = CohereCatalog.model(for: variant)
        models = try await Task.detached(priority: .userInitiated) {
            try await CoherePipeline.loadModels(
                encoderDir: directory, decoderDir: directory, vocabDir: directory, model: model)
        }.value
        currentModelVariant = variant
        isInitialized = true
    }

    func unload() async {
        models = nil
        isInitialized = false
        currentModelVariant = ""
    }

    private func result(audioFile: URL, language: String) async throws -> CoherePipeline.TranscriptionResult {
        guard let models else { throw ASRError.notInitialized }
        isTranscribing = true
        defer { isTranscribing = false }
        let samples = try await Task.detached(priority: .userInitiated) {
            try AudioConverter().resampleAudioFile(audioFile)
        }.value
        // "auto" (and any code Cohere does not name) lets the model detect the language.
        return try await pipeline.transcribeLong(audio: samples, models: models,
            language: CohereAsrConfig.Language(rawValue: language), transcriptMode: .verbatim)
    }

    func transcribe(audioFile: URL, language: String) async throws -> String {
        let result = try await result(audioFile: audioFile, language: language)
        let duration = (try? await ConversationAudioStorage.duration(audioFile)) ?? 0
        guard duration > ConversationAlignment.longDictation else { return result.text }
        return ConversationAlignment.paragraphs(in: Self.words(from: result, duration: duration)).joined(separator: "\n\n")
    }

    func transcribeConversation(audioFile: URL, language: String, wordTimestamps: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        let duration = try await ConversationAudioStorage.duration(audioFile)
        let result = try await result(audioFile: audioFile, language: language)
        progress(1)
        return Self.words(from: result, duration: duration)
    }

    private static func words(from result: CoherePipeline.TranscriptionResult, duration: TimeInterval) -> [ConversationWord] {
        let words = (result.wordTimings ?? []).map {
            ConversationWord(text: $0.word, start: $0.startTime, end: $0.endTime,
                hasReliableTiming: $0.startTime.isFinite && $0.endTime.isFinite && $0.startTime >= 0
                    && $0.endTime > $0.startTime && $0.endTime <= duration + 0.2)
        }
        return ConversationAlignment.preservingText(result.text, words: words, start: 0, end: duration)
    }
}
