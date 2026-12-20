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
    private var vocabulary: (words: [String], session: VocabularyBoostingSession)?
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
        vocabulary = nil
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
        guard ["en", "auto"].contains(language), let session = await vocabularySession() else { return result.text }
        let samples = try await Task.detached(priority: .userInitiated) {
            try AudioConverter().resampleAudioFile(audioFile)
        }.value
        return await session.rescore(text: result.text, tokenTimings: result.tokenTimings ?? [], audioSamples: samples)?.text
            ?? result.text
    }

    /// Preferred words correct English text after decoding: FluidAudio's English CTC keyword spotter
    /// checks each word against the audio and replaces only close matches the audio supports. On a 9.6
    /// minute dictation (2026-12-17) this fixed most listed names; decode-time bias barely moved them.
    private func vocabularySession() async -> VocabularyBoostingSession? {
        guard !preferredWords.isEmpty, ModelStorage.keywordModelsReady else { return nil }
        if let vocabulary, vocabulary.words == preferredWords { return vocabulary.session }
        do {
            let models: CtcModels
            if let keywordModels { models = keywordModels } else {
                models = try await CtcModels.load(from: ModelStorage.keywordModelDirectory)
                keywordModels = models
            }
            let context = CustomVocabularyContext(terms: preferredWords.map { CustomVocabularyTerm(text: $0) })
            let session = try await VocabularyBoostingSession(vocabulary: context, ctcModels: models)
            vocabulary = (preferredWords, session)
            return session
        } catch {
            print("Preferred words unavailable for Parakeet: \(error.localizedDescription)")
            return nil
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
