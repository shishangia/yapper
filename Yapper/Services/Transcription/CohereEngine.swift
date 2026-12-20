import CoreML
import FluidAudio
import Foundation

enum CohereCatalog {
    static let nanoVariant = "cohere-transcribe-2.0-nano"
    static let model = CohereAsrConfig.Model.transcribe2Nano
    static let languages = Set(CohereAsrConfig.Language.allCases.map(\.rawValue))
    /// The INT8 encoder, decoder, vocabulary and word timestamp heads `CoherePipeline` loads for 2.0 Nano.
    static let requiredFiles = ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps
}

/// Cohere Transcribe 2.0 Nano through FluidAudio: the most accurate English model Yapper offers,
/// with 13 more languages. It takes no word list, so preferred words do not steer it.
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
        let directory = ModelStorage.cohereDirectory
        models = try await Task.detached(priority: .userInitiated) {
            try await CoherePipeline.loadModels(
                encoderDir: directory, decoderDir: directory, vocabDir: directory, model: CohereCatalog.model)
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
        try await result(audioFile: audioFile, language: language).text
    }

    func transcribeConversation(audioFile: URL, language: String, wordTimestamps: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        let duration = try await ConversationAudioStorage.duration(audioFile)
        let result = try await result(audioFile: audioFile, language: language)
        progress(1)
        let words = (result.wordTimings ?? []).map {
            ConversationWord(text: $0.word, start: $0.startTime, end: $0.endTime,
                hasReliableTiming: $0.startTime.isFinite && $0.endTime.isFinite && $0.startTime >= 0
                    && $0.endTime > $0.startTime && $0.endTime <= duration + 0.2)
        }
        return ConversationAlignment.preservingText(result.text, words: words, start: 0, end: duration)
    }
}
