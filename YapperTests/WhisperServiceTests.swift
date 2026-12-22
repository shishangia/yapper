import AVFoundation
import XCTest
import FluidAudio
import WhisperKit
@testable import Yapper

@MainActor
private final class StubSpeechEngine: SpeechToTextEngine {
    var isInitialized = false
    var isLoading = false
    var isTranscribing = false
    var loadingStage = ""
    var currentModelVariant = ""
    var structuredCalls = 0
    var failLoad = false
    var loads: [String] = []
    var onUnload: (() async -> Void)?
    func setPreferredWords(_ words: [String]) {}
    func loadModel(variant: String) async throws {
        loads.append(variant)
        if failLoad { throw ConversationError.modelsMissing }
        currentModelVariant = variant
        isInitialized = true
    }
    func unload() async { await onUnload?(); isInitialized = false; currentModelVariant = "" }
    func transcribe(audioFile: URL, language: String) async throws -> String { "raw words" }
    func transcribeConversation(audioFile: URL, language: String, wordTimestamps: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        structuredCalls += 1
        return [.init(text: " raw words", start: 0, end: 1)]
    }
}

@MainActor
final class WhisperServiceTests: XCTestCase {
    func testIdleModelsUnloadAndRecordingKeepsThemResident() async throws {
        let whisper = StubSpeechEngine()
        let manager = TranscriptionManager(whisper: whisper, parakeet: StubSpeechEngine(), gate: NativeInferenceGate(),
            selectedVariant: { "openai_whisper-large-v3-v20240930_turbo" }, modelReady: { _ in true }, idleDelay: { 0.03 })
        try await manager.loadModel(variant: "openai_whisper-large-v3-v20240930_turbo")
        let recording = UUID()
        manager.beginRecording(recording)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(whisper.isInitialized)
        manager.endRecording(recording)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(whisper.isInitialized)
        try await manager.loadModel(variant: "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertTrue(whisper.isInitialized)
        XCTAssertEqual(whisper.loads.count, 2)
    }

    func testVocabularyAndSmartCleanupSafety() {
        XCTAssertEqual(DictationPreferences.normalizeWords(" Yapper \nYAPPER\n  work   station \n"), ["Yapper", "work station"])
        XCTAssertFalse(AppleDictationCleanup.acceptable("Pay 123", original: "Pay 12"))
        XCTAssertFalse(AppleDictationCleanup.acceptable("Pay 12", original: "Pay 12 and 12"))
        XCTAssertFalse(AppleDictationCleanup.acceptable("", original: "important text"))
        XCTAssertTrue(AppleDictationCleanup.acceptable("Pay 12.50 tomorrow.", original: "um pay 12.50 tomorrow"))
        // Answers and rewrites are not cleanup, however short the input.
        XCTAssertFalse(AppleDictationCleanup.acceptable("Paris.", original: "what's the capital of France"))
        XCTAssertFalse(AppleDictationCleanup.acceptable("The capital of France is Paris, a city known for art.",
            original: "what's the capital of France"))
        XCTAssertFalse(AppleDictationCleanup.acceptable("Sounds good.", original: "um yeah so I think we should ship it on Friday"))
        XCTAssertTrue(AppleDictationCleanup.acceptable("I think we should ship it on Friday.",
            original: "um so like I think we should uh ship it on Friday"))
        XCTAssertTrue(AppleDictationCleanup.acceptable("Groceries:\n1. Milk\n2. Eggs\n3. Bread",
            original: "groceries number one milk number two eggs number three bread"))
        XCTAssertTrue(AppleDictationCleanup.acceptable("Todo:\n• Call Sam\n• Email Priya",
            original: "todo bullet point call sam bullet point email priya"))
    }

    func testSmartCleanupTimeoutDoesNotWaitForAStalledCall() async throws {
        var stalled: CheckedContinuation<Void, Never>?
        let start = Date()
        do {
            _ = try await AppleDictationCleanup.withTimeout(.milliseconds(100)) { () async throws -> String in
                await withCheckedContinuation { stalled = $0 } // Ignores cancellation, like a hung model call.
                return "late"
            }
            XCTFail("Expected a timeout")
        } catch AppleDictationCleanup.CleanupError.timedOut {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        stalled?.resume()
        let fast = try await AppleDictationCleanup.withTimeout(.seconds(5)) { "done" }
        XCTAssertEqual(fast, "done")
    }

    func testSmartCleanupKeepsOriginalAndFallsBackWithoutLosingDictation() async throws {
        let manager = TranscriptionManager(whisper: StubSpeechEngine(), parakeet: StubSpeechEngine(), gate: NativeInferenceGate(),
            autoEditEnabled: { true }, idleDelay: { 0 }, smartCleanup: { raw in
                XCTAssertEqual(raw, "Raw words", "Smart cleanup refines the Auto Edit result")
                return "Edited words"
            })
        let result = try await manager.transcribeDetailed(audioFile: URL(fileURLWithPath: "/unused"), variant: "openai_whisper-large-v3-v20240930_turbo", language: "en")
        XCTAssertEqual(result.text, "Edited words")
        XCTAssertEqual(result.rawText, "raw words")
        let unavailable = TranscriptionManager(whisper: StubSpeechEngine(), parakeet: StubSpeechEngine(), gate: NativeInferenceGate(),
            autoEditEnabled: { true }, idleDelay: { 0 }, smartCleanup: { _ in throw AppleDictationCleanup.CleanupError.unavailable })
        let fallback = try await unavailable.transcribeDetailed(audioFile: URL(fileURLWithPath: "/unused"), variant: "openai_whisper-large-v3-v20240930_turbo", language: "en")
        XCTAssertEqual(fallback.text, "Raw words")
        XCTAssertEqual(fallback.rawText, "raw words")
        XCTAssertNotNil(fallback.cleanupNote)
    }
    
    func testSmartCleanupRunsAfterReleasingTheInferenceGate() async throws {
        let gate = NativeInferenceGate()
        let manager = TranscriptionManager(whisper: StubSpeechEngine(), parakeet: StubSpeechEngine(), gate: gate,
            autoEditEnabled: { true }, idleDelay: { 0 }, smartCleanup: { _ in
                let released = self.expectation(description: "Gate free during smart cleanup")
                Task { await gate.run { released.fulfill() } }
                await self.fulfillment(of: [released], timeout: 2)
                return "Edited words"
            })
        let result = try await manager.transcribeDetailed(audioFile: URL(fileURLWithPath: "/unused"), variant: "openai_whisper-large-v3-v20240930_turbo", language: "en")
        XCTAssertEqual(result.text, "Edited words")
    }

    var service: WhisperService?
    
    override func setUpWithError() throws {
        service = WhisperService()
    }

    override func tearDownWithError() throws {
        // Rely on automatic deallocation
    }

    func testModelLanguagesAndTokenizerMapping() throws {
        let hinglish = try XCTUnwrap(AIModel.availableModels.first { $0.variant == AIModel.hinglishVariant })
        XCTAssertTrue(hinglish.isHinglish)
        XCTAssertTrue(hinglish.supports(language: "auto"))
        XCTAssertTrue(hinglish.supports(language: "hi"))
        XCTAssertFalse(hinglish.supports(language: "zh"))
        XCTAssertEqual(ModelStorage.whisperVariant(for: hinglish.variant)?.description, "large-v3")
        let turbo = try XCTUnwrap(AIModel.availableModels.first { $0.name == "Whisper Large v3 Turbo" })
        XCTAssertEqual(turbo.variant, "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertTrue(turbo.supports(language: "hi"))
        XCTAssertTrue(turbo.supports(language: "mixed"))
        XCTAssertEqual(ModelStorage.whisperVariant(for: turbo.variant)?.description, "large-v3")
        XCTAssertEqual(AIModel.availableModels.count, 7)
        let v2 = try XCTUnwrap(AIModel.availableModels.first { $0.variant == ParakeetCatalog.v2Variant })
        XCTAssertTrue(v2.isEnglishOnly)
        XCTAssertTrue(v2.supports(language: "en"))
        XCTAssertFalse(v2.supports(language: "auto"))
        XCTAssertFalse(v2.supports(language: "fr"))
        XCTAssertTrue(v2.usesPreferredWords)
        XCTAssertEqual(ParakeetCatalog.version(for: v2.variant), .v2)
        let tara = try XCTUnwrap(AIModel.availableModels.first { $0.variant == AIModel.taraVariant })
        XCTAssertTrue(tara.supports(language: ModelSelection.hindiEnglishLanguage))
        XCTAssertTrue(tara.supports(language: "hi"))
        XCTAssertFalse(tara.supports(language: "en"))
        XCTAssertFalse(tara.usesPreferredWords)
        XCTAssertEqual(tara.minimumRAMGB, 16)
        XCTAssertEqual(tara.languageCode, ModelSelection.hindiEnglishLanguage)
        XCTAssertEqual(ModelStorage.whisperVariant(for: tara.variant)?.description, "large-v3")
        XCTAssertEqual(ModelStorage.tokenizerDirectory(for: tara.variant), ModelStorage.transcriptionModelDirectory(for: tara.variant))
        XCTAssertTrue(ModelStorage.transcriptionModelDirectory(for: tara.variant).path.hasSuffix("models/jatsharma/whisper-hinglish-tara-coreml"))
        XCTAssertTrue(ModelStorage.transcriptionModelDirectory(for: AIModel.hinglishVariant).path
            .hasSuffix("models/shrimalmadhur/whisperkit-hinglish/Oriserve_Whisper-Hindi2Hinglish-Apex"))
        XCTAssertFalse(AIModel.availableModels.contains { $0.variant == "openai_whisper-large-v3" })
        let parakeet = try XCTUnwrap(AIModel.availableModels.first { $0.variant == ParakeetCatalog.ultraVariant })
        XCTAssertEqual(ParakeetCatalog.version(for: parakeet.variant), .ultra)
        XCTAssertTrue(parakeet.supports(language: "fr"))
        XCTAssertFalse(parakeet.supports(language: "gu"))
        XCTAssertThrowsError(try TranscriptionManager.validate(variant: parakeet.variant, language: "zh"))
        let cohere = try XCTUnwrap(AIModel.availableModels.first { $0.variant == CohereCatalog.variant })
        XCTAssertEqual(cohere.engine, .cohere)
        XCTAssertTrue(cohere.supports(language: "ja"))
        XCTAssertFalse(cohere.supports(language: "hi"))
        XCTAssertFalse(cohere.usesPreferredWords)
        XCTAssertNil(ModelStorage.tokenizerDirectory(for: cohere.variant))
        // Yapper uses Nano for English only, so Detect automatically never reaches its language detection.
        let nano = try XCTUnwrap(AIModel.availableModels.first { $0.variant == CohereCatalog.nanoVariant })
        XCTAssertEqual(nano.engine, .cohere)
        XCTAssertTrue(nano.isEnglishOnly)
        XCTAssertTrue(nano.supports(language: "en"))
        XCTAssertFalse(nano.supports(language: "auto"))
        XCTAssertFalse(nano.supports(language: "fr"))
        XCTAssertFalse(nano.usesPreferredWords)
        XCTAssertEqual(CohereCatalog.model(for: nano.variant), .transcribe2Nano)
        XCTAssertEqual(CohereCatalog.model(for: cohere.variant), .transcribe2)
        XCTAssertNotEqual(ModelStorage.cohereDirectory(for: nano.variant), ModelStorage.cohereDirectory(for: cohere.variant))
        XCTAssertThrowsError(try TranscriptionManager.validate(variant: "", language: "auto"))
    }

    func testParakeetTimingsPreserveUnmatchedText() {
        let result = ASRResult(text: "Hello, bright world!", confidence: 1, duration: 0, processingTime: 1,
            tokenTimings: [.init(token: "Hello", tokenId: 1, startTime: 0, endTime: 0.5, confidence: 1),
                           .init(token: "world", tokenId: 2, startTime: 2, endTime: 2.5, confidence: 1)])
        let words = ParakeetEngine.words(from: result, duration: 3)
        XCTAssertEqual(words.map(\.text).joined(), result.text)
        XCTAssertTrue(words.contains { !$0.hasReliableTiming })
        XCTAssertTrue(words.contains { $0.hasReliableTiming })
        let missing = ASRResult(text: "No timing", confidence: 1, duration: 2, processingTime: 1)
        XCTAssertEqual(ParakeetEngine.words(from: missing, duration: 2).map(\.text).joined(), "No timing")
        XCTAssertFalse(ParakeetEngine.words(from: missing, duration: 2)[0].hasReliableTiming)
    }

    func testWholeRangeAssignmentMetadataSurvivesTextPreservation() {
        let words = ConversationAlignment.preservingText(
            " whole phrase",
            words: [.init(text: " whole phrase", start: 1, end: 2,
                hasReliableTiming: false, allowsWholeRangeAssignment: true)],
            start: 1, end: 2)
        XCTAssertEqual(words.count, 1)
        XCTAssertFalse(words[0].hasReliableTiming)
        XCTAssertTrue(words[0].allowsWholeRangeAssignment)
    }

    func testSharedEngineReusesAndReleasesModels() async throws {
        let whisper = StubSpeechEngine()
        let parakeet = StubSpeechEngine()
        let gate = NativeInferenceGate()
        let manager = TranscriptionManager(whisper: whisper, parakeet: parakeet, gate: gate)
        let url = URL(fileURLWithPath: "/unused.wav")
        _ = try await gate.run {
            try await manager.transcribeConversationWhileLocked(audioFile: url, variant: "openai_whisper-large-v3-v20240930_turbo", language: "auto") { _ in }
        }
        XCTAssertEqual(whisper.currentModelVariant, "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(whisper.structuredCalls, 1)
        _ = try await gate.run {
            try await manager.transcribeConversationWhileLocked(audioFile: url, variant: ParakeetCatalog.ultraVariant, language: "en") { _ in }
        }
        XCTAssertFalse(whisper.isInitialized)
        XCTAssertEqual(parakeet.structuredCalls, 1)
        XCTAssertEqual(manager.currentModelVariant, ParakeetCatalog.ultraVariant)
        parakeet.failLoad = true
        parakeet.isInitialized = false
        do { try await manager.loadModel(variant: ParakeetCatalog.ultraVariant); XCTFail("Expected failure") }
        catch { XCTAssertFalse(manager.isInitialized) }
    }

    func testWarmupDeduplicatesAndRechecksSelectionAfterUnload() async throws {
        let whisper = StubSpeechEngine()
        var selection = "openai_whisper-large-v3-v20240930_turbo"
        let manager = TranscriptionManager(whisper: whisper, parakeet: StubSpeechEngine(), gate: NativeInferenceGate(),
            selectedVariant: { selection }, modelReady: { _ in true })
        var resume: CheckedContinuation<Void, Never>?
        let unloading = expectation(description: "Unload suspended")
        whisper.onUnload = {
            await withCheckedContinuation { resume = $0; unloading.fulfill() }
        }
        let first = manager.warmSelectedModel()
        let joined = manager.warmSelectedModel()
        await fulfillment(of: [unloading], timeout: 2)
        selection = ParakeetCatalog.ultraVariant
        whisper.onUnload = nil
        let latest = manager.warmSelectedModel()
        resume?.resume()
        await first?.value
        await joined?.value
        await latest?.value
        XCTAssertTrue(whisper.loads.isEmpty)
        XCTAssertEqual(manager.currentModelVariant, selection)
        XCTAssertNil(manager.warmingVariant)
        await manager.warmSelectedModel()?.value
    }

    func testWarmupWaitsForInferenceAndSkipsMissingOrDeselectedModel() async throws {
        let whisper = StubSpeechEngine()
        let gate = NativeInferenceGate()
        var selection = "openai_whisper-large-v3-v20240930_turbo"
        let manager = TranscriptionManager(whisper: whisper, parakeet: StubSpeechEngine(), gate: gate,
            selectedVariant: { selection }, modelReady: { !$0.isEmpty })
        let occupied = expectation(description: "Gate occupied")
        var resume: CheckedContinuation<Void, Never>?
        let active = Task { await gate.run { await withCheckedContinuation { resume = $0; occupied.fulfill() } } }
        await fulfillment(of: [occupied], timeout: 2)
        let warm = manager.warmSelectedModel()
        await Task.yield()
        XCTAssertTrue(whisper.loads.isEmpty)
        selection = ""
        XCTAssertNil(manager.warmSelectedModel())
        resume?.resume()
        await active.value
        await warm?.value
        XCTAssertTrue(whisper.loads.isEmpty)
        XCTAssertEqual(selection, "")
    }

    func testReselectingResidentModelDuringUnloadQueuesItsWarmup() async throws {
        let whisper = StubSpeechEngine()
        let parakeet = StubSpeechEngine()
        let turbo = "openai_whisper-large-v3-v20240930_turbo"
        let selection = NSMutableString(string: turbo)
        let manager = TranscriptionManager(whisper: whisper, parakeet: parakeet, gate: NativeInferenceGate(),
            selectedVariant: { selection as String }, modelReady: { _ in true })
        try await manager.loadModel(variant: turbo)
        let unloading = expectation(description: "Resident model unloading")
        var resume: CheckedContinuation<Void, Never>?
        whisper.onUnload = { await withCheckedContinuation { resume = $0; unloading.fulfill() } }
        selection.setString(ParakeetCatalog.ultraVariant)
        let obsolete = manager.warmSelectedModel()
        await fulfillment(of: [unloading], timeout: 2)
        selection.setString(turbo)
        let latest = manager.warmSelectedModel()
        XCTAssertNotNil(latest)
        whisper.onUnload = nil
        resume?.resume()
        await obsolete?.value
        await latest?.value
        XCTAssertTrue(parakeet.loads.isEmpty)
        XCTAssertTrue(manager.isInitialized)
        XCTAssertEqual(manager.currentModelVariant, turbo)
    }

    func testDictationTrimsLongPausesButKeepsShortOnesAndContext() {
        let rate = 16000
        func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(rate))).map { 0.3 * sin(Float($0) * 0.1) } }
        func hush(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(rate))).map { 0.0005 * sin(Float($0)) } }
        let audio = hush(3) + tone(1) + hush(5) + tone(1) + hush(1) + tone(1) + hush(4)
        let trimmed = WhisperService.trimmingLongSilences(audio)
        // Each long pause keeps 0.3 s per side; the 1 s pause stays whole.
        XCTAssertEqual(Double(trimmed.count) / Double(rate), 0.6 + 1 + 0.6 + 1 + 1 + 1 + 0.6, accuracy: 0.05)
        XCTAssertEqual(WhisperService.trimmingLongSilences(hush(5)), hush(5), "audio with no speech passes through")
        XCTAssertEqual(WhisperService.trimmingLongSilences(tone(2)), tone(2))
    }

    func testDigitalSilenceIsToldApartFromQuietSpeech() async throws {
        func file(_ sample: (Int) -> Float) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
            buffer.frameLength = 16000
            for index in 0..<16000 { buffer.floatChannelData![0][index] = sample(index) }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return url
        }
        let muted = await WhisperService.isDigitalSilence(try file { _ in 0 })
        XCTAssertTrue(muted)
        let quiet = await WhisperService.isDigitalSilence(try file { 0.0005 * sin(Float($0)) })
        XCTAssertFalse(quiet)
        let missing = await WhisperService.isDigitalSilence(URL(fileURLWithPath: "/nonexistent.wav"))
        XCTAssertFalse(missing)
    }

    func testTaraPromptGetsTheMixedCodeTokenAfterHindi() {
        let (sot, en, hi, zh, mixed, task, noTimestamps, previous) = (50258, 50259, 50276, 50260, 51866, 50360, 50364, 50362)
        func rewrite(_ prompt: [Int], mixedCode: Int? = mixed) -> [Int] {
            MixedCodeDecoder.mixedCodePrompt(prompt, startOfTranscript: sot, english: en, hindi: hi, mixedCode: mixedCode)
        }
        XCTAssertEqual(rewrite([sot, hi, task, noTimestamps]), [sot, hi, mixed, task, noTimestamps])
        XCTAssertEqual(rewrite([sot, zh, task, noTimestamps]), [sot, hi, mixed, task, noTimestamps])
        XCTAssertEqual(rewrite([previous, 220, 330, sot, hi, task]), [previous, 220, 330, sot, hi, mixed, task])
        XCTAssertEqual(rewrite([sot, en, task, noTimestamps]), [sot, en, task, noTimestamps])
        XCTAssertEqual(rewrite([sot, hi, mixed, task]), [sot, hi, mixed, task])
        XCTAssertEqual(rewrite([sot, hi, task], mixedCode: nil), [sot, hi, task])
        let options = WhisperService.taraDecodingOptions()
        XCTAssertEqual(options.language, "hi")
        XCTAssertFalse(options.detectLanguage)
        XCTAssertNil(options.logProbThreshold)
        XCTAssertNil(options.firstTokenLogProbThreshold)
        XCTAssertNil(options.noSpeechThreshold)
        XCTAssertNil(options.compressionRatioThreshold)
        XCTAssertEqual(options.temperatureFallbackCount, 0)
        XCTAssertEqual(WhisperService.taraLanguage("en"), "en")
        for detected in ["hi", "ur", "zh", "mr"] { XCTAssertEqual(WhisperService.taraLanguage(detected), "hi") }
    }

    func testTaraDictationPiecesAreAtMost18SecondsAndCutAtTheQuietestPause() {
        let rate = 16000
        var audio = (0..<(40 * rate)).map { 0.3 * sin(Float($0) * 0.1) }
        for index in (14 * rate)..<(14 * rate + rate / 5) { audio[index] = 0 }
        let pieces = WhisperService.dictationPieces(audio)
        XCTAssertEqual(pieces.first?.lowerBound, 0)
        XCTAssertEqual(pieces.last?.upperBound, audio.count)
        XCTAssertTrue(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        XCTAssertTrue(pieces.allSatisfy { $0.count <= 18 * rate })
        XCTAssertEqual(Double(pieces[0].upperBound) / Double(rate), 14.05, accuracy: 0.1)
        XCTAssertEqual(WhisperService.dictationPieces(Array(audio.prefix(17 * rate))), [0..<(17 * rate)])
        XCTAssertTrue(WhisperService.dictationPieces([]).isEmpty)
    }

    func testDictationPunctuationIsConservativeAndOptional() {
        for (original, expected) in ["hello.": "hello", "42.": "42", "3.14.": "3.14",
            "me@example.com.": "me@example.com", "https://example.com/path.": "https://example.com/path",
            "www.example.com.": "www.example.com", "  hello.\n": "  hello\n"] {
            XCTAssertEqual(DictationPunctuation.apply(to: original, enabled: true), expected)
            XCTAssertEqual(DictationPunctuation.apply(to: original, enabled: false), original)
        }
        for original in ["A full sentence.", "Wait...", "Really?", "Yes!", "U.S.", "e.g.", ".", "", "hello.world.", "Hello. Goodbye."] {
            XCTAssertEqual(DictationPunctuation.apply(to: original, enabled: true), original)
        }
    }

    func testAutomaticLanguageDetectionIsExplicitForMultilingualWhisper() {
        let automatic = WhisperService.dictationDecodingOptions(language: "auto")
        XCTAssertNil(automatic.language)
        XCTAssertTrue(automatic.detectLanguage)
        let selected = WhisperService.dictationDecodingOptions(language: "zh")
        XCTAssertEqual(selected.language, "zh")
        XCTAssertFalse(selected.detectLanguage)
        let englishOnly = WhisperService.dictationDecodingOptions(language: "auto", englishOnly: true)
        XCTAssertEqual(englishOnly.language, "en")
        XCTAssertFalse(englishOnly.detectLanguage)
        let hinglish = WhisperService.dictationDecodingOptions(language: "hinglish")
        XCTAssertEqual(hinglish.language, "en")
        XCTAssertFalse(hinglish.detectLanguage)
    }

    func testRegisteredDefaultsKeepUpgradersAndExplicitChoices() throws {
        func profile(_ values: [String: Any]) throws -> (UserDefaults, String) {
            let suite = "Yapper-Model-Defaults-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            values.forEach { defaults.set($1, forKey: $0) }
            ModelSelection.registerDefaults(defaults, domain: suite)
            return (defaults, suite)
        }

        let (fresh, freshSuite) = try profile([:])
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        XCTAssertEqual(fresh.string(forKey: "transcriptionLanguage"), "en")
        XCTAssertEqual(ModelSelection.selectedVariant(fresh), CohereCatalog.nanoVariant)
        XCTAssertTrue(fresh.bool(forKey: "enableAutoEdit"))
        XCTAssertNil(fresh.persistentDomain(forName: freshSuite)?["transcriptionLanguage"])
        // Finishing onboarding after the first launch must not turn a fresh install into an upgrader.
        fresh.set(true, forKey: "hasCompletedOnboarding")
        ModelSelection.registerDefaults(fresh, domain: freshSuite)
        XCTAssertEqual(fresh.string(forKey: "transcriptionLanguage"), "en")

        let (upgrader, upgraderSuite) = try profile(
            ["hasCompletedOnboarding": true, ModelSelection.defaultsKey: "openai_whisper-large-v3-v20240930_turbo"])
        defer { upgrader.removePersistentDomain(forName: upgraderSuite) }
        XCTAssertEqual(upgrader.string(forKey: "transcriptionLanguage"), "auto")
        XCTAssertFalse(upgrader.bool(forKey: "enableAutoEdit"))
        XCTAssertEqual(upgrader.string(forKey: ModelSelection.defaultsKey), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.selectedVariant(upgrader), "openai_whisper-large-v3-v20240930_turbo")

        let (explicit, explicitSuite) = try profile(["hasCompletedOnboarding": true,
            "transcriptionLanguage": "hinglish", "enableAutoEdit": true])
        defer { explicit.removePersistentDomain(forName: explicitSuite) }
        XCTAssertEqual(explicit.string(forKey: "transcriptionLanguage"), "hinglish")
        XCTAssertTrue(explicit.bool(forKey: "enableAutoEdit"))

        XCTAssertEqual(ModelSelection.resolvedVariant("openai_whisper-large-v3-v20240930_turbo", language: "hinglish"),
            AIModel.hinglishVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant("openai_whisper-large-v3-v20240930_turbo", language: "zh"),
            "openai_whisper-large-v3-v20240930_turbo")
    }

    func testSpokenLanguagePicksAModelThatSupportsIt() {
        let ultra = ParakeetCatalog.ultraVariant
        let v2 = ParakeetCatalog.v2Variant
        let nano = CohereCatalog.nanoVariant
        XCTAssertEqual(AIModel.recommendedModel().variant, nano)
        XCTAssertEqual(ModelSelection.resolvedVariant(nano, language: "en"), nano)
        XCTAssertEqual(ModelSelection.resolvedVariant(nano, language: "auto"), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(nano, language: "fr"), ParakeetCatalog.ultraVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant(nano, language: "hinglish"), AIModel.hinglishVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant(v2, language: "en"), v2)
        XCTAssertEqual(ModelSelection.resolvedVariant(v2, language: "auto"), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(v2, language: "fr"), ultra)
        XCTAssertEqual(ModelSelection.resolvedVariant(v2, language: "zh"), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "en"), ultra)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "auto"), ultra)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "fr"), ultra)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "hinglish"), AIModel.hinglishVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "hi", tarasAvailable: false), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "hi", tarasAvailable: true), AIModel.taraVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: ModelSelection.hindiEnglishLanguage, tarasAvailable: true),
            AIModel.taraVariant)
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: ModelSelection.hindiEnglishLanguage, tarasAvailable: false),
            AIModel.hinglishVariant)
        XCTAssertEqual(ModelSelection.languageName(for: ModelSelection.hindiEnglishLanguage), "Hindi and English")
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "mixed"), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(ultra, language: "ja"), "openai_whisper-large-v3-v20240930_turbo")
        XCTAssertEqual(ModelSelection.resolvedVariant(CohereCatalog.variant, language: "fr"), CohereCatalog.variant)
        XCTAssertEqual(ModelSelection.resolvedVariant(ModelSelection.none, language: "en"), ModelSelection.none)
    }

    func testEarlierInstallsWithoutALanguageMoveToEnglishButKeepASavedOne() throws {
        let cases: [(String?, Bool, String)] = [(nil, false, "en"), ("en", false, "en"), ("auto", false, "auto"),
            ("hinglish", false, "hinglish"), ("hinglish", true, "hinglish"), (ModelSelection.hindiEnglishLanguage, true, ModelSelection.hindiEnglishLanguage)]
        for (stored, ran140, expected) in cases {
            let suite = "Yapper-English-Default-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            // A 1.3.x install: its earlier launches saved these flags but never the Hinglish default.
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set(true, forKey: "didKeepLegacyLanguageDefaults")
            defaults.set(true, forKey: "didRepairStrandedAutoLanguage")
            // 1.4.0 saved Hinglish for such an install; that cannot be told apart from a chosen Hinglish.
            if ran140 { defaults.set(true, forKey: "didKeepHinglishDefault") }
            if let stored { defaults.set(stored, forKey: "transcriptionLanguage") }
            // True for every case: with no saved model, the English default also changed to Nano.
            XCTAssertTrue(ModelSelection.registerDefaults(defaults, domain: suite))
            XCTAssertEqual(defaults.string(forKey: "transcriptionLanguage"), expected)
            XCTAssertEqual(defaults.persistentDomain(forName: suite)?["transcriptionLanguage"] as? String, stored)
            XCTAssertFalse(ModelSelection.registerDefaults(defaults, domain: suite))
            XCTAssertEqual(defaults.string(forKey: "transcriptionLanguage"), expected)
        }
    }

    func testEnglishUpgradeSelectsAndDownloadsTheEnglishModel() throws {
        let english = CohereCatalog.nanoVariant
        // 1.1.1 after using its implicit Hinglish model; a saved general model there marks a pre-1.1.1 install.
        let firstRelease: [String?] = [nil, "", AIModel.hinglishVariant]
        // 1.3.x, whose earlier launches saved the older migration flags.
        let laterRelease: [String?] = [nil, "", AIModel.hinglishVariant, AIModel.taraVariant, ParakeetCatalog.v3Variant]
        for (selection, later) in firstRelease.map({ ($0, false) }) + laterRelease.map({ ($0, true) }) {
            let suite = "Yapper-Hinglish-Upgrade-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: "hasCompletedOnboarding")
            if let selection { defaults.set(selection, forKey: ModelSelection.defaultsKey) }
            defaults.set(Data("[]".utf8), forKey: "history_items")
            if later {
                defaults.set(true, forKey: "didKeepLegacyLanguageDefaults")
                defaults.set(true, forKey: "didRepairStrandedAutoLanguage")
            }
            let download = ModelSelection.migrateAtLaunch(defaults, domain: suite, hinglishReady: { true }, modelReady: { _ in false })
            XCTAssertEqual(download, english, "\(selection ?? "nil") \(later)")
            XCTAssertEqual(defaults.string(forKey: "transcriptionLanguage"), "en")
            XCTAssertTrue(defaults.bool(forKey: "enableAutoEdit"))
            XCTAssertEqual(ModelSelection.selectedVariant(defaults), english)
            // Once only: a later launch fetches nothing more, even after the person deletes the model.
            XCTAssertNil(ModelSelection.migrateAtLaunch(defaults, domain: suite, modelReady: { _ in false }))
            XCTAssertEqual(ModelSelection.selectedVariant(defaults), english)
        }
        // Nothing to fetch when the English model is already on this Mac.
        let suite = "Yapper-Hinglish-Upgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedOnboarding")
        XCTAssertNil(ModelSelection.migrateAtLaunch(defaults, domain: suite, modelReady: { _ in true }))
        XCTAssertEqual(ModelSelection.selectedVariant(defaults), english)
    }

    func testAutomaticParakeetV2PicksMoveToNanoOnce() throws {
        let v2 = ParakeetCatalog.v2Variant
        let nano = CohereCatalog.nanoVariant
        func launch(selected: String?, language: String? = "en", words: String? = nil,
                    earlier: Bool = true) throws -> (UserDefaults, String, String?) {
            let suite = "Yapper-Nano-Default-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            if earlier {
                // A 1.4.1 install: every earlier migration already ran.
                for flag in ["hasCompletedOnboarding", "didKeepLegacyLanguageDefaults", "didRepairStrandedAutoLanguage",
                             "didKeepHinglishDefault", "didUseEnglishDefault"] { defaults.set(true, forKey: flag) }
                if let language { defaults.set(language, forKey: "transcriptionLanguage") }
                if let selected { defaults.set(selected, forKey: ModelSelection.defaultsKey) }
                if let words { defaults.set(words, forKey: DictationPreferences.preferredWordsKey) }
            }
            let download = ModelSelection.migrateAtLaunch(defaults, domain: suite, modelReady: { _ in false })
            return (defaults, suite, download)
        }

        // 1.4.0 and 1.4.1 saved v2 when they picked it: it moves to Nano, which downloads at launch.
        for language in ["en", nil, "fr"] as [String?] {
            let (defaults, _, download) = try launch(selected: v2, language: language)
            XCTAssertEqual(defaults.string(forKey: ModelSelection.defaultsKey), nano)
            XCTAssertEqual(download, ModelSelection.selectedVariant(defaults))
        }
        let (moved, movedSuite, _) = try launch(selected: v2)
        XCTAssertEqual(ModelSelection.selectedVariant(moved), nano)
        // Once only: v2 chosen from 1.4.2 on stays.
        moved.set(v2, forKey: ModelSelection.defaultsKey)
        XCTAssertNil(ModelSelection.migrateAtLaunch(moved, domain: movedSuite, modelReady: { _ in false }))
        XCTAssertEqual(ModelSelection.selectedVariant(moved), v2)

        // Nano ignores preferred words, so v2 stays on an install that has some.
        let (named, _, namedDownload) = try launch(selected: v2, words: "Codex\nHyrox")
        XCTAssertEqual(ModelSelection.selectedVariant(named), v2)
        XCTAssertNil(namedDownload)

        // A model the person chose stays.
        for chosen in [ParakeetCatalog.ultraVariant, CohereCatalog.variant, "openai_whisper-large-v3-v20240930_turbo"] {
            let (defaults, _, download) = try launch(selected: chosen)
            XCTAssertEqual(defaults.string(forKey: ModelSelection.defaultsKey), chosen)
            XCTAssertNil(download)
        }
        // An install that never saved a model follows the registered default to Nano and fetches it.
        let (unsaved, unsavedSuite, unsavedDownload) = try launch(selected: nil)
        XCTAssertNil(unsaved.persistentDomain(forName: unsavedSuite)?[ModelSelection.defaultsKey])
        XCTAssertEqual(ModelSelection.selectedVariant(unsaved), nano)
        XCTAssertEqual(unsavedDownload, nano)
        // A new install gets Nano and downloads it at its first dictation, as before.
        let (fresh, _, freshDownload) = try launch(selected: nil, earlier: false)
        XCTAssertEqual(ModelSelection.selectedVariant(fresh), nano)
        XCTAssertNil(freshDownload)
    }

    func testWhisperTurboIsNeverTheEnglishDefault() {
        func mac(_ ram: Int) -> DeviceCapability {
            DeviceCapability(ramGB: ram, chip: .appleSilicon(generation: 1), chipName: "Apple M1",
                performanceCoreCount: 4, hasNeuralEngine: true)
        }
        for ram in [2, 4, 8, 16, 32, 128] {
            let model = AIModel.recommendedModel(for: mac(ram))
            XCTAssertNotEqual(model.variant, "openai_whisper-large-v3-v20240930_turbo")
            XCTAssertTrue(model.supports(language: "en"))
            XCTAssertNil(model.languageCode)
        }
        // GitHub's Mac runners report 7 GB; every Apple Silicon Mac has at least 8.
        XCTAssertEqual(AIModel.recommendedModel(for: mac(7)).variant, CohereCatalog.nanoVariant)
        XCTAssertEqual(AIModel.recommendedModel(for: mac(4)).variant, CohereCatalog.nanoVariant)
        XCTAssertEqual(AIModel.recommendedModel(for: mac(2)).variant, ParakeetCatalog.v2Variant)
    }

    func testChoosingAGeneralModelOnAHindiLanguageSwitchesToEnglish() {
        for hindi in [ModelSelection.hinglishLanguage, ModelSelection.hindiEnglishLanguage] {
            let language = ModelSelection.languageAfterChoosingGeneralModel(current: hindi)
            XCTAssertEqual(language, "en")
            // The picked model is used, not Whisper Turbo through Detect automatically.
            XCTAssertEqual(ModelSelection.resolvedVariant(ParakeetCatalog.v2Variant, language: language), ParakeetCatalog.v2Variant)
        }
        for other in ["en", "auto", "fr", "hi"] {
            XCTAssertEqual(ModelSelection.languageAfterChoosingGeneralModel(current: other), other)
        }
    }

    func testHindiModelsAskBeforeSwitching() throws {
        let v2 = ParakeetCatalog.v2Variant
        func confirm(_ language: String, from current: String = "en", ready: Bool = true, tara: Bool = true) -> String? {
            ModelSelection.modelToConfirm(language: language, current: current, selected: v2,
                ready: { _ in ready }, tarasAvailable: tara)?.variant
        }
        let hindiEnglish = ModelSelection.hindiEnglishLanguage
        XCTAssertEqual(confirm("hinglish"), AIModel.hinglishVariant)
        XCTAssertEqual(confirm("hinglish", ready: false), AIModel.hinglishVariant)
        XCTAssertEqual(confirm(hindiEnglish), AIModel.taraVariant)
        XCTAssertEqual(confirm(hindiEnglish, tara: false), AIModel.hinglishVariant)
        XCTAssertEqual(confirm("hi"), AIModel.taraVariant)
        XCTAssertNil(confirm("hi", tara: false))
        XCTAssertNil(confirm("hinglish", from: "hinglish", ready: false))
        // The same Hindi model already in use does not ask again.
        XCTAssertNil(confirm("hi", from: hindiEnglish))
        XCTAssertEqual(confirm("hi", from: hindiEnglish, ready: false), AIModel.taraVariant)
        XCTAssertEqual(confirm(hindiEnglish, from: "hinglish"), AIModel.taraVariant)
        // English asks only while its model is missing; other languages never ask.
        XCTAssertNil(confirm("en", from: "hinglish"))
        XCTAssertEqual(confirm("en", from: "hinglish", ready: false), v2)
        XCTAssertNil(confirm("fr", ready: false))
        XCTAssertNil(confirm("auto", from: "hinglish", ready: false))

        let tara = try XCTUnwrap(AIModel.availableModels.first { $0.isTara })
        let apex = try XCTUnwrap(AIModel.availableModels.first { $0.isHinglish })
        XCTAssertTrue(ModelSelection.switchNote(for: tara).contains("about 7 times slower"))
        XCTAssertTrue(ModelSelection.switchNote(for: apex, tarasAvailable: true).contains("Tara"))
        XCTAssertFalse(ModelSelection.switchNote(for: apex, tarasAvailable: false).contains("Tara"))
    }

    func testStrandedAutoMovesToEnglishOnlyWithoutAGeneralModel() throws {
        func profile(selected: String?, hinglishReady: Bool) throws -> (UserDefaults, String) {
            let suite = "Yapper-Stranded-Auto-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            // The saved state after 1.1.2's first migration ran on a fresh 1.1.1 install.
            defaults.set(true, forKey: "hasCompletedOnboarding")
            defaults.set(true, forKey: "didKeepLegacyLanguageDefaults")
            defaults.set("auto", forKey: "transcriptionLanguage")
            defaults.set(false, forKey: "enableAutoEdit")
            if let selected { defaults.set(selected, forKey: ModelSelection.defaultsKey) }
            ModelSelection.registerDefaults(defaults, domain: suite, hinglishReady: { hinglishReady })
            return (defaults, suite)
        }

        let (stranded, strandedSuite) = try profile(selected: nil, hinglishReady: true)
        XCTAssertEqual(stranded.string(forKey: "transcriptionLanguage"), "en")
        XCTAssertEqual(ModelSelection.selectedVariant(stranded), CohereCatalog.nanoVariant)
        XCTAssertFalse(stranded.bool(forKey: "enableAutoEdit"))
        // One time only: a later explicit Auto choice is kept.
        stranded.set("auto", forKey: "transcriptionLanguage")
        ModelSelection.registerDefaults(stranded, domain: strandedSuite, hinglishReady: { true })
        XCTAssertEqual(stranded.string(forKey: "transcriptionLanguage"), "auto")

        let (empty, _) = try profile(selected: "", hinglishReady: true)
        XCTAssertEqual(empty.string(forKey: "transcriptionLanguage"), "en")
        XCTAssertEqual(ModelSelection.selectedVariant(empty), CohereCatalog.nanoVariant)
        XCTAssertEqual(try profile(selected: nil, hinglishReady: false).0.string(forKey: "transcriptionLanguage"), "auto")
        XCTAssertEqual(try profile(selected: AIModel.hinglishVariant, hinglishReady: true).0.string(forKey: "transcriptionLanguage"), "auto")
        let (general, _) = try profile(selected: "openai_whisper-large-v3-v20240930_turbo", hinglishReady: true)
        XCTAssertEqual(general.string(forKey: "transcriptionLanguage"), "auto")
        XCTAssertEqual(ModelSelection.selectedVariant(general), "openai_whisper-large-v3-v20240930_turbo")
    }

    func testSharedMacAndWindowsCleanupContract() throws {
        struct Example: Decodable { let input: String; let expected: String }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Tests/Fixtures/dictation-cleanup.json")
        let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: path))
        for example in examples {
            XCTAssertEqual(DictationCleanup.apply(to: example.input, enabled: true), example.expected, example.input)
            XCTAssertEqual(DictationCleanup.apply(to: example.input, enabled: false), example.input)
        }
    }

    func testSharedDictationCleanupFormatsExplicitCommands() {
        let raw = "um this is a sentence. another one, new paragraph, bullet point apples bullet point bananas"
        XCTAssertEqual(DictationCleanup.apply(to: raw, enabled: true),
            "This is a sentence. Another one\n\n• Apples\n• Bananas")
        XCTAssertEqual(DictationCleanup.apply(
            to: "shopping list number one milk number two eggs number three tea", enabled: true),
            "Shopping list\n1. Milk\n2. Eggs\n3. Tea")
        XCTAssertEqual(DictationCleanup.apply(to: "first idea, scratch that, corrected idea", enabled: true),
            "Corrected idea")
        XCTAssertEqual(DictationCleanup.apply(to: "Keep this sentence. wrong words, scratch that. corrected words", enabled: true),
            "Keep this sentence. Corrected words")
    }

    func testCleanupCommandsRequireTheirOwnClause() {
        XCTAssertEqual(DictationCleanup.apply(to: "I need to scratch that itch", enabled: true),
            "I need to scratch that itch")
        XCTAssertEqual(DictationCleanup.apply(to: "we launched a new line of shoes", enabled: true),
            "We launched a new line of shoes")
        XCTAssertEqual(DictationCleanup.apply(to: "we need a new paragraph for this", enabled: true),
            "We need a new paragraph for this")
        XCTAssertEqual(DictationCleanup.apply(to: "first line. New line. second line", enabled: true),
            "First line.\nSecond line")
        XCTAssertEqual(DictationCleanup.apply(to: "Scratch that. Start over", enabled: true), "Start over")
        XCTAssertEqual(DictationCleanup.apply(to: "Keep this. Wrong words. Scratch that. Right words.", enabled: true),
            "Keep this. Right words.")
        XCTAssertEqual(DictationCleanup.apply(to: "first idea, scratch that", enabled: true), "")
        XCTAssertEqual(DictationCleanup.apply(to: "email foo@example.com scratch that", enabled: true),
            "Email foo@example.com scratch that")
        XCTAssertEqual(DictationCleanup.apply(
            to: "Write to foo@example.com. Wrong address, scratch that, use bar@example.com", enabled: true),
            "Write to foo@example.com. Use bar@example.com")
        XCTAssertEqual(DictationCleanup.apply(to: "Contact foo@example.com, scratch that, call me", enabled: true),
            "Call me")
    }

    func testCleanupCollapsesAccidentalRepeatsCaseInsensitively() {
        XCTAssertEqual(DictationCleanup.apply(to: "The the launch moved. I I I agree", enabled: true),
                       "The launch moved. I agree")
        XCTAssertEqual(DictationCleanup.apply(to: "really really good, one one", enabled: true), "Really really good, one one")
        XCTAssertEqual(DictationCleanup.apply(to: "the the launch", enabled: false), "the the launch")
    }

    func testSpokenAtSignAndRemoveThatAliases() {
        XCTAssertEqual(DictationCleanup.apply(to: "at the rate sam please review", enabled: true), "@sam please review")
        XCTAssertEqual(DictationCleanup.apply(to: "first idea, sorry remove that, second idea", enabled: true), "Second idea")
        XCTAssertEqual(DictationCleanup.apply(to: "wrong idea, delete that", enabled: true), "")
    }

    func testCleanupDoesNotGuessAmbiguousFillersOrLists() {
        let text = "i like this, you know number one reason"
        XCTAssertEqual(DictationCleanup.apply(to: text, enabled: true),
            "I like this, you know number one reason")
        XCTAssertEqual(DictationCleanup.apply(to: text, enabled: false), text)
        XCTAssertEqual(DictationCleanup.apply(to: "visit https://example.com next", enabled: true),
            "Visit https://example.com next")
        XCTAssertEqual(DictationCleanup.apply(to: "me@example.com works on iPhone", enabled: true),
            "me@example.com works on iPhone")
        XCTAssertEqual(DictationCleanup.apply(to: "hello ગુજરાતી 你好", enabled: true),
            "Hello ગુજરાતી 你好")
    }

    func testDetailedDictationSharesCleanupAcrossEnginesAndReportsTiming() async throws {
        let whisper = StubSpeechEngine()
        let parakeet = StubSpeechEngine()
        let manager = TranscriptionManager(whisper: whisper, parakeet: parakeet,
            gate: NativeInferenceGate(), autoEditEnabled: { true })
        let output = try await manager.transcribeDetailed(audioFile: URL(fileURLWithPath: "/unused.wav"),
            variant: "openai_whisper-large-v3-v20240930_turbo", language: "auto")
        XCTAssertEqual(output.text, "Raw words")
        XCTAssertGreaterThanOrEqual(output.timing.queue, 0)
        XCTAssertGreaterThanOrEqual(output.timing.modelPreparation, 0)
        XCTAssertGreaterThanOrEqual(output.timing.inference, 0)
        XCTAssertGreaterThanOrEqual(output.timing.cleanup, 0)
        XCTAssertGreaterThanOrEqual(output.timing.total, output.timing.inference)

        let parakeetOutput = try await manager.transcribeDetailed(
            audioFile: URL(fileURLWithPath: "/unused.wav"), variant: ParakeetCatalog.ultraVariant, language: "en")
        XCTAssertEqual(parakeetOutput.text, "Raw words")
        XCTAssertEqual(manager.currentModelVariant, ParakeetCatalog.ultraVariant)
    }

    func testNativeWhisperAndParakeetUseIsolatedCopies() async throws {
        guard ProcessInfo.processInfo.environment["YAPPER_NATIVE_TESTS"] == "1" else {
            throw XCTSkip("Opt-in local model smoke test")
        }
        let fm = FileManager.default
        let home = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir))
        let fixtures = home.appendingPathComponent("Library/Application Support/Yapper-Dev")
        let root = AppEnvironment.applicationSupportDirectory.appendingPathComponent("NativeSmoke")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let sourceAudio = ProcessInfo.processInfo.environment["YAPPER_NATIVE_AUDIO_FIXTURE"]
            .map(URL.init(fileURLWithPath:))
            ?? fixtures.appendingPathComponent("TestAudio/conversation.wav")
        let copiedAudio = root.appendingPathComponent("conversation")
            .appendingPathExtension(sourceAudio.pathExtension)
        try fm.copyItem(at: sourceAudio, to: copiedAudio)
        let prepared = try await ConversationAudioStorage.prepareForProcessing(copiedAudio)
        defer { prepared.removeTemporaryFile() }
        let audio = prepared.processingURL
        let directories = ["models", "SpeechModels", "FluidAudio"]
        defer {
            for name in directories { try? fm.removeItem(at: AppEnvironment.applicationSupportDirectory.appendingPathComponent(name)) }
        }
        for name in directories {
            let destination = AppEnvironment.applicationSupportDirectory.appendingPathComponent(name)
            XCTAssertFalse(fm.fileExists(atPath: destination.path))
            try fm.copyItem(at: fixtures.appendingPathComponent(name), to: destination)
        }
        let manager = TranscriptionManager.shared
        let variants = (ProcessInfo.processInfo.environment["YAPPER_NATIVE_VARIANT"]).map { [$0] }
            ?? ["openai_whisper-large-v3-v20240930_turbo", AIModel.hinglishVariant, ParakeetCatalog.ultraVariant]
        for variant in variants {
            let words = try await NativeInferenceGate.shared.run {
                try await manager.transcribeConversationWhileLocked(
                    audioFile: audio, variant: variant,
                    language: variant == AIModel.hinglishVariant ? "hinglish" : "en") { _ in }
            }
            XCTAssertFalse(words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if variant == AIModel.hinglishVariant {
                XCTAssertTrue(words.contains { $0.hasReliableTiming || $0.allowsWholeRangeAssignment })
                let text = words.map(\.text).joined()
                XCTAssertFalse(text.unicodeScalars.contains { (0x0900...0x097F).contains(Int($0.value)) })
                let expected = ProcessInfo.processInfo.environment["YAPPER_HINGLISH_EXPECTED"]?
                    .split(separator: ",").map(String.init) ?? []
                for phrase in expected {
                    XCTAssertTrue(text.localizedCaseInsensitiveContains(phrase),
                        "Missing expected phrase: \(phrase)")
                }
            } else {
                XCTAssertTrue(words.contains { $0.hasReliableTiming })
            }
            XCTAssertEqual(manager.currentModelVariant, variant)
        }
        if ProcessInfo.processInfo.environment["YAPPER_SKIP_NATIVE_DIARIZATION"] != "1" {
            XCTAssertTrue(FileManager.default.fileExists(atPath: LocalConversationProcessor.speakerModelURL.path),
                LocalConversationProcessor.speakerModelURL.path)
            let processor = LocalConversationProcessor()
            let first = try await processor.diarize(audio) { _ in }
            let second = try await processor.diarize(audio) { _ in }
            XCTAssertFalse(first.isEmpty)
            XCTAssertEqual(second.map(\.speakerID), first.map(\.speakerID))
            XCTAssertLessThanOrEqual(Set(first.map(\.speakerID)).count, 8)
            XCTAssertTrue(first.allSatisfy { $0.start >= 0 && $0.end > $0.start })
        }
        await NativeInferenceGate.shared.run { await manager.unloadWhileLocked(variant: ParakeetCatalog.ultraVariant) }
    }

    func testNativeDictationHintPreviewAndReloadWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["YAPPER_NATIVE_DICTATION"] == "1" else { throw XCTSkip("Opt-in native dictation smoke") }
        let fm = FileManager.default
        let root = AppEnvironment.applicationSupportDirectory
        let home = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir))
        let source = home.appendingPathComponent("Library/Application Support/Yapper-Dev")
        let variant = AIModel.hinglishVariant
        let model = ModelStorage.transcriptionModelDirectory(for: variant)
        let tokenizer = root.appendingPathComponent("models/openai")
        try fm.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: source.appendingPathComponent("models/shrimalmadhur/whisperkit-hinglish/Oriserve_Whisper-Hindi2Hinglish-Apex"), to: model)
        try fm.copyItem(at: source.appendingPathComponent("models/openai"), to: tokenizer)
        defer { try? fm.removeItem(at: root) }
        let audio = root.appendingPathComponent("fixture.wav")
        try fm.copyItem(at: source.appendingPathComponent("TestAudio/conversation.wav"), to: audio)
        let engine = WhisperService()
        try await engine.loadModel(variant: variant)
        engine.setPreferredWords(["Yapper", "workstation"])
        let first = try await engine.transcribe(audioFile: audio, language: "hinglish")
        XCTAssertFalse(first.isEmpty)
        await engine.unload()
        XCTAssertNil(engine.pipe)
        XCTAssertFalse(engine.isInitialized)
        try await engine.loadModel(variant: variant)
        let second = try await engine.transcribe(audioFile: audio, language: "hinglish")
        XCTAssertFalse(second.isEmpty)
        await engine.unload()
    }

    func testDefaultInitialization() {
        guard let service = service else { return XCTFail("Service should be initialized") }
        XCTAssertFalse(service.isInitialized)
        XCTAssertEqual(service.currentModelVariant, "")
    }
    
    // Note: detailed loadModel tests require mocking the WhisperKit dependency
    // which is external. We test the state management around it.
    
    func testStateFlags() {
        guard let service = service else { return XCTFail("Service should be initialized") }
        XCTAssertFalse(service.isTranscribing)
        // Simulate transcription start
        service.isTranscribing = true
        XCTAssertTrue(service.isTranscribing)
    }

    func testNormalizedTranscriptionRemovesBlankAudioPlaceholders() {
        let normalized = WhisperService.normalizedTranscription(
            from: " [BLANK_AUDIO]  hello   <|nospeech|> [SILENCE] "
        )

        XCTAssertEqual(normalized, "hello")
    }

    func testNormalizedTranscriptionRemovesBracketedNoiseLabels() {
        let normalized = WhisperService.normalizedTranscription(
            from: "[wind blowing] (heartbeat) answer [S]"
        )

        XCTAssertEqual(normalized, "answer")
    }

    func testNormalizedTranscriptionRemovesNoiseOnlyArtifacts() {
        let normalized = WhisperService.normalizedTranscription(
            from: "[wind] (Loud noise) (indistinct)"
        )

        XCTAssertEqual(normalized, "")
    }

    func testNormalizedTranscriptionPreservesParagraphBreaks() {
        let normalized = WhisperService.normalizedTranscription(
            from: " first line  \n \n \n second line "
        )
        XCTAssertEqual(normalized, "first line\n\nsecond line")
    }
}
