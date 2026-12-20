import Foundation
import WhisperKit
import FluidAudio
import CoreML
import ArgmaxCore

@Observable
class WhisperService {
    // Shared singleton instance - use this everywhere
    static let shared = WhisperService()
    private static let placeholderPatterns = [
        #"\[(?:BLANK_AUDIO|SILENCE)\]"#,
        #"<\|nospeech\|>"#,
        #"\[\s*S\s*\]"#,
    ]
    private static let noiseLabelTerms = [
        "applause",
        "background noise",
        "blank audio",
        "breathing",
        "cough",
        "coughing",
        "exhale",
        "heartbeat",
        "indistinct",
        "inaudible",
        "inhale",
        "laughing",
        "laughter",
        "loud noise",
        "muffled speech",
        "music",
        "noise",
        "silence",
        "sigh",
        "sighs",
        "sniffing",
        "static",
        "unclear speech",
        "unintelligible",
        "wind",
        "wind blowing",
        "wind noise",
    ]
    private static let bracketedNoisePattern: String = {
        let escaped = noiseLabelTerms.map(NSRegularExpression.escapedPattern(for:)).joined(
            separator: "|")
        return #"[\[\(]\s*(?:"# + escaped + #")\s*[\]\)]"#
    }()

    var pipe: WhisperKit?
    var isInitialized = false
    var isTranscribing = false
    var isLoading = false
    var loadingStage: String = ""  // Descriptive stage for UI
    var loadingModelVariant: String = ""
    var loadingStartedAt: Date?

    var currentModelVariant: String = ""  // No default - must be explicitly set
    private var lastLoadDuration: TimeInterval?

    @MainActor private var activeLoadTask: Task<Void, Error>?
    @MainActor private var activeLoadVariant: String = ""
    @MainActor private var activeLoadToken: UUID?

    /// Device RAM in GB (cached on init)
    static let deviceRAMGB: Int = {
        Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
    }()

    enum TranscriptionError: Error, LocalizedError {
        case notInitialized
        case fileNotFound
        case alreadyLoading
        case loadingTimeout

        var errorDescription: String? {
            switch self {
            case .notInitialized: return "Model is not initialized"
            case .fileNotFound: return "Audio file not found"
            case .alreadyLoading: return "Model loading already in progress"
            case .loadingTimeout:
                return "Model loading timed out — your Mac may not have enough RAM for this model"
            }
        }
    }

    // Init is internal to allow testing, but prefer using .shared in production
    init() {}

    // Default initialization (loads default or saved model)
    @MainActor
    func initialize() async throws {
        try await loadModel(variant: currentModelVariant)
    }

    // Dynamic model loading with optimized WhisperKitConfig
    @MainActor
    func loadModel(variant: String) async throws {
        // Already loaded this exact model
        if isInitialized && variant == currentModelVariant && pipe != nil {
            print("✅ Model \(variant) already loaded, skipping")
            return
        }

        if let activeLoadTask {
            let inFlightVariant = activeLoadVariant

            if inFlightVariant == variant {
                loadingStage = "Model is still warming up..."
                print("⏳ Model \(variant) load already in progress, waiting for completion")
                try await activeLoadTask.value
                return
            }

            loadingStage = "Finishing current model load..."
            print("⏳ Waiting for current model load (\(inFlightVariant)) to finish before loading \(variant)")
            do {
                try await activeLoadTask.value
            } catch {
                // If another model failed to warm up, still try the model the caller asked for.
                print(
                    "⚠️ In-flight model load (\(inFlightVariant)) failed while waiting: \(error.localizedDescription). Continuing with \(variant)."
                )
            }

            if isInitialized && variant == currentModelVariant && pipe != nil {
                print("✅ Model \(variant) became ready while waiting, skipping duplicate load")
                return
            }
        }

        let token = UUID()
        let task = Task { @MainActor in
            try await self.performModelLoad(variant: variant)
        }
        activeLoadTask = task
        activeLoadVariant = variant
        activeLoadToken = token

        defer {
            if activeLoadToken == token {
                activeLoadTask = nil
                activeLoadVariant = ""
                activeLoadToken = nil
            }
        }

        try await task.value
    }

    @MainActor
    private func performModelLoad(variant: String) async throws {
        let ramGB = Self.deviceRAMGB
        print("🔄 Initializing WhisperKit with model: \(variant)...")
        print("💻 Device RAM: \(ramGB) GB")

        if let model = AIModel.availableModels.first(where: { $0.variant == variant }),
            ramGB < model.minimumRAMGB
        {
            print(
                "⚠️ WARNING: Model \(variant) recommends \(model.minimumRAMGB)GB+ RAM, device has \(ramGB)GB. Loading may fail or be very slow."
            )
        }

        isLoading = true
        isInitialized = false
        loadingModelVariant = variant
        loadingStartedAt = Date()
        loadingStage = "Preparing \(modelDisplayName(for: variant))..."

        // Release existing model to free memory
        if pipe != nil {
            loadingStage = "Switching models and freeing memory..."
            print("🗑️ Releasing previous model from memory...")
            pipe = nil
        }

        do {
            // Prefer the current Application Support location; fall back to the legacy
            // Documents location so users who downloaded before the move keep working.
            let newModelFolder = ModelStorage.transcriptionModelDirectory(for: variant)
            var modelFolder = newModelFolder
            if !FileManager.default.fileExists(atPath: newModelFolder.path),
                let legacyFolder = ModelStorage.legacyModelsDir?.appendingPathComponent(variant),
                FileManager.default.fileExists(atPath: legacyFolder.path)
            {
                modelFolder = legacyFolder
            }

            guard ModelStorage.transcriptionModelReady(variant),
                  let tokenizer = ModelStorage.tokenizerDirectory(for: variant) else {
                throw ConversationError.modelsMissing
            }
            _ = try await AutoTokenizerWrapper.from(modelFolder: tokenizer)

            // Use WhisperKitConfig with optimized settings.
            // `downloadBase` keeps any tokenizer configs WhisperKit fetches out of
            // ~/Documents (the root cause of model-load failures on macOS 15, #38).
            let tara = variant == AIModel.taraVariant
            let config = WhisperKitConfig(
                model: variant,
                downloadBase: ModelStorage.whisperKitBase,
                modelFolder: modelFolder.path,
                // Tara brings its own tokenizer with `<|mixedcode|>`.
                tokenizerFolder: tara ? tokenizer : ModelStorage.whisperKitBase,
                // Tara's conversion keeps the 1.3 GB encoder on the GPU: the Neural Engine compiler can
                // take an hour on it. Its decoder is faster on the Neural Engine.
                computeOptions: tara
                    ? ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndNeuralEngine)
                    : ModelComputeOptions(),  // Uses GPU + Neural Engine
                verbose: false,
                logLevel: .error,
                // The UI warms the selected model before recording. Avoid WhisperKit's
                // load-unload-load prewarm cycle, which roughly doubles every cold load.
                prewarm: false,
                load: true,
                download: false  // Already downloaded via ModelDownloadService
            )

            loadingStage = "Loading model into memory..."

            // Start a watchdog timer that will flag a timeout
            let loadStart = Date()

            let loaded = try await WhisperKit(config)
            if tara { loaded.textDecoder = MixedCodeDecoder(inner: loaded.textDecoder) }
            pipe = loaded

            let loadDuration = Date().timeIntervalSince(loadStart)
            lastLoadDuration = loadDuration
            print("⏱️ Model loaded in \(String(format: "%.1f", loadDuration))s")

            currentModelVariant = variant
            isInitialized = true
            isLoading = false
            loadingStage = ""
            loadingModelVariant = ""
            loadingStartedAt = nil
            print("✅ WhisperKit initialized and prewarmed with \(variant)")
        } catch {
            isLoading = false
            loadingStage = ""
            loadingModelVariant = ""
            loadingStartedAt = nil
            print(
                "❌ Failed to initialize WhisperKit with \(variant): \(error.localizedDescription)")
            throw error
        }
    }

    private func modelDisplayName(for variant: String) -> String {
        AIModel.availableModels.first(where: { $0.variant == variant })?.name ?? variant
    }

    private var preferredWords: [String] = []
    func setPreferredWords(_ words: [String]) { preferredWords = words }

    func transcribe(audioFile: URL, language: String = "auto") async throws -> String {
        guard let pipe = pipe, isInitialized else {
            throw TranscriptionError.notInitialized
        }

        guard FileManager.default.fileExists(atPath: audioFile.path) else {
            throw TranscriptionError.fileNotFound
        }

        isTranscribing = true
        defer { isTranscribing = false }

        print("Starting transcription for: \(audioFile.lastPathComponent)")

        do {
            let tara = currentModelVariant == AIModel.taraVariant
            var options = decodingOptions(for: language)
            // Whisper reads long recordings in voice-activity pieces: on one 26 minute file Turbo dropped 8% of
            // the words, and with chunking it kept a 9.6 minute dictation whole (2026-12-17). Tara is cut below.
            if !tara { options.chunkingStrategy = .vad }
            // Tara has the full Large v3 decoder, where the word-list prompt dropped text in long dictations.
            if !tara, !preferredWords.isEmpty, let tokenizer = pipe.tokenizer {
                options.promptTokens = Array(tokenizer.encode(text: preferredWords.joined(separator: ", ")).prefix(192))
            }
            let samples = try await Task.detached(priority: .userInitiated) {
                Self.trimmingLongSilences(try AudioConverter().resampleAudioFile(audioFile))
            }.value
            var texts: [String] = []
            // Tara's decoder window stops at 224 tokens and Devanagari takes about 8 a second.
            for range in tara ? Self.dictationPieces(samples) : [samples.indices] {
                let piece = Array(samples[range])
                var pieceOptions = options
                if tara {
                    let detected = try await pipe.detectLangauge(audioArray: piece).language
                    pieceOptions.language = Self.taraLanguage(detected)
                }
                let results = try await pipe.transcribe(audioArray: piece, decodeOptions: pieceOptions)
                texts.append(results.map { $0.text }.joined(separator: " "))
            }
            let text = Self.normalizedTranscription(from: texts.joined(separator: " "))

            print("Transcription complete: \(text.count) characters")
            return text
        } catch {
            print("Transcription failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Transcribe a background audio chunk without affecting the global `isTranscribing` flag.
    /// Chunk files are automatically deleted after transcription.
    func transcribeChunk(audioFile: URL, language: String = "auto") async throws -> String {
        guard let pipe = pipe, isInitialized else {
            throw TranscriptionError.notInitialized
        }

        guard FileManager.default.fileExists(atPath: audioFile.path) else {
            // Chunk file may have been cleaned up already - return empty gracefully
            return ""
        }

        print("🔪 Chunk transcription started: \(audioFile.lastPathComponent)")

        let results = try await pipe.transcribe(
            audioPath: audioFile.path,
            decodeOptions: decodingOptions(for: language)
        )
        let text = Self.normalizedTranscription(from: results.map { $0.text }.joined(separator: " "))

        print("🔪 Chunk done: \(text.count) characters")
        // Clean up temp chunk file after transcription
        try? FileManager.default.removeItem(at: audioFile)
        return text
    }

    @MainActor
    func transcribeConversation(audioFile: URL, language: String = "auto", wordTimestamps: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        guard let pipe, isInitialized else { throw TranscriptionError.notInitialized }
        isTranscribing = true
        defer { isTranscribing = false }
        let samples = try await Task.detached(priority: .userInitiated) {
            try AudioConverter().resampleAudioFile(audioFile)
        }.value
        guard samples.contains(where: { $0 != 0 }) else { return [] }
        let modelURL = LocalConversationProcessor.speechModelURL
        let speech = try await Task.detached(priority: .userInitiated) {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let model = try MLModel(contentsOf: modelURL, configuration: configuration)
            let vad = VadManager(config: VadConfig(defaultThreshold: 0.5), vadModel: model)
            return try await vad.segmentSpeech(samples,
                config: VadSegmentationConfig(minSpeechDuration: 0.15, minSilenceDuration: 0.5,
                    maxSpeechDuration: 10, speechPadding: 0.15))
        }.value
        let tara = currentModelVariant == AIModel.taraVariant
        let ranges: [Range<Int>]
        if !wordTimestamps && language != "mixed" && !tara {
            ranges = speech.isEmpty ? [] : [0..<samples.count]
        } else {
            ranges = ConversationAlignment.speechChunks(
                speech.map { $0.startSample(sampleRate: 16000)..<$0.endSample(sampleRate: 16000) },
                sampleCount: samples.count, maxSamples: 12 * 16000)
        }
        var output: [ConversationWord] = []
        for (index, range) in ranges.enumerated() {
            let audio = Array(samples[range])
            let offset = Double(range.lowerBound) / 16000
            let end = Double(range.upperBound) / 16000
            var options = Self.conversationDecodingOptions(wordTimestamps: wordTimestamps)
            if tara {
                options = Self.taraDecodingOptions(options)
                options.withoutTimestamps = true
                options.wordTimestamps = false
                let detected = try await pipe.detectLangauge(audioArray: audio).language
                options.language = Self.taraLanguage(detected)
            } else if currentModelVariant == AIModel.hinglishVariant {
                // This fine-tune uses Whisper's English token to emit Roman-script
                // Hindi/English rather than translating speech into English.
                options.language = "en"
                options.detectLanguage = false
            } else if AIModel.availableModels.first(where: { $0.variant == currentModelVariant })?.isEnglishOnly == true {
                options.language = "en"
                options.detectLanguage = false
            } else if language == "mixed" {
                let detected = try await pipe.detectLangauge(audioArray: audio)
                options.language = detected.langProbs.filter { ["en", "hi", "gu"].contains($0.key) }
                    .max(by: { $0.value < $1.value })?.key
                options.detectLanguage = false
            } else if language != "auto" {
                options.language = language
                options.detectLanguage = false
            }
            let results = try await pipe.transcribe(audioArray: audio, decodeOptions: options)
            if tara {
                // Tara gives no word timings, so the whole piece (at most 12 s) goes to the speaker it overlaps most.
                let text = Self.normalizedTranscription(from: results.map(\.text).joined(separator: " "))
                if !text.isEmpty {
                    output.append(ConversationWord(text: (output.isEmpty ? "" : " ") + text, start: offset, end: end,
                        hasReliableTiming: false, allowsWholeRangeAssignment: true))
                }
                progress(Double(index + 1) / Double(max(1, ranges.count)))
                continue
            }
            for result in results where !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let words = result.segments.flatMap { segment -> [ConversationWord] in
                    if !wordTimestamps {
                        return [ConversationWord(text: segment.text, start: offset + Double(segment.start),
                            end: offset + Double(segment.end), hasReliableTiming: false)]
                    }
                    let timedWords = (segment.words ?? []).map {
                            ConversationWord(text: $0.word, start: offset + Double($0.start), end: offset + Double($0.end))
                        }
                    if timedWords.isEmpty {
                        return [ConversationWord(
                            text: segment.text, start: offset + Double(segment.start),
                            end: offset + Double(segment.end), hasReliableTiming: false,
                            allowsWholeRangeAssignment: true)]
                    }
                    return ConversationAlignment.preservingText(
                        segment.text, words: timedWords, start: offset + Double(segment.start),
                        end: offset + Double(segment.end))
                }
                let preserved = ConversationAlignment.preservingText(
                    (output.isEmpty ? "" : " ") + result.text, words: words, start: offset, end: end)
                output.append(contentsOf: preserved.map { word in
                    let reliable = word.start >= offset && word.end <= end + 0.2 && word.end > word.start
                    return ConversationWord(text: word.text, start: min(end, max(offset, word.start)),
                        end: min(end, max(offset, word.end)),
                        hasReliableTiming: word.hasReliableTiming && reliable,
                        allowsWholeRangeAssignment: word.allowsWholeRangeAssignment)
                })
            }
            progress(Double(index + 1) / Double(max(1, ranges.count)))
        }
        return output
    }

    /// Shortens pauses over 2 s to 0.3 s on each side, since long non-speech stretches make
    /// Whisper hallucinate (arXiv:2402.08021). A simple energy gate avoids loading a VAD model
    /// for every dictation; it errs toward keeping audio when the room is noisy.
    nonisolated static func trimmingLongSilences(_ samples: [Float], sampleRate: Int = 16000) -> [Float] {
        let frame = sampleRate / 50
        let levels = stride(from: 0, to: samples.count, by: frame).map { start -> Float in
            let chunk = samples[start..<min(start + frame, samples.count)]
            return (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
        }
        guard let peak = levels.max(), peak > 0 else { return samples }
        let threshold = max(0.002, peak * 0.02)
        guard peak >= threshold else { return samples }
        let maxPause = 100, context = 15  // 2 s and 0.3 s in 20 ms frames
        var output: [Float] = []
        output.reserveCapacity(samples.count)
        func append(_ frames: Range<Int>) {
            output += samples[frames.lowerBound * frame..<min(frames.upperBound * frame, samples.count)]
        }
        var start = 0
        while start < levels.count {
            let quiet = levels[start] < threshold
            var end = start
            while end < levels.count, (levels[end] < threshold) == quiet { end += 1 }
            if quiet, end - start > maxPause {
                append(start..<start + context)
                append(end - context..<end)
            } else {
                append(start..<end)
            }
            start = end
        }
        return output
    }

    /// An all-zero recording means a muted or wrong input, not a quiet speaker (an idea from Handy).
    nonisolated static func isDigitalSilence(_ url: URL) async -> Bool {
        let samples = try? await Task.detached(priority: .userInitiated) { try AudioConverter().resampleAudioFile(url) }.value
        return samples.map { !$0.isEmpty && $0.allSatisfy { $0 == 0 } } ?? false
    }

    /// Cuts audio longer than 18 s at the quietest 100 ms between 10 and 18 s into each piece.
    nonisolated static func dictationPieces(_ samples: [Float], sampleRate: Int = 16000) -> [Range<Int>] {
        let (shortest, longest, frame) = (10 * sampleRate, 18 * sampleRate, sampleRate / 10)
        var pieces: [Range<Int>] = []
        var start = 0
        while samples.count - start > longest {
            var cut = start + longest
            var quietest = Float.infinity
            for frameStart in stride(from: start + shortest, through: start + longest - frame, by: frame / 2) {
                let energy = samples[frameStart..<frameStart + frame].reduce(0) { $0 + $1 * $1 }
                if energy < quietest { quietest = energy; cut = frameStart + frame / 2 }
            }
            pieces.append(start..<cut)
            start = cut
        }
        if start < samples.count { pieces.append(start..<samples.count) }
        return pieces
    }

    /// Trelis Tara as tested through WhisperKit 1.1.0 on 2026-12-20 (work Mac): each piece is decoded once,
    /// greedily, in the language `taraLanguage` picks. Devanagari is 3 bytes a letter, so the default
    /// compression-ratio check fires on normal Hindi and the temperature fallback then samples garbled words;
    /// the log-probability and no-speech checks misfire the same way. Pieces are cut beforehand.
    static func taraDecodingOptions(_ base: DecodingOptions = DecodingOptions()) -> DecodingOptions {
        var options = base
        options.task = .transcribe
        options.language = "hi"
        options.detectLanguage = false
        options.skipSpecialTokens = true
        options.chunkingStrategy = ChunkingStrategy.none
        options.compressionRatioThreshold = nil
        options.logProbThreshold = nil
        options.firstTokenLogProbThreshold = nil
        options.noSpeechThreshold = nil
        options.temperatureFallbackCount = 0
        return options
    }

    /// The language WhisperKit's standalone detection finds for a piece picks Tara's mode: English stays
    /// English, anything else (Hindi, or an Urdu or Chinese guess on Hindi speech) becomes Hindi mixed-code,
    /// which MixedCodeDecoder marks with `<|mixedcode|>`. Detection inside `transcribe` returned Chinese for
    /// Hindi speech; forcing Hindi everywhere translated English sentences (19.7% word errors on conversation
    /// in PyTorch, against 8.8% with per-clip detection).
    static func taraLanguage(_ detected: String) -> String { detected == "en" ? "en" : "hi" }

    static func conversationDecodingOptions(wordTimestamps: Bool = true) -> DecodingOptions {
        var options = DecodingOptions()
        options.task = .transcribe
        options.language = nil
        options.detectLanguage = true
        options.wordTimestamps = wordTimestamps
        options.skipSpecialTokens = true
        options.withoutTimestamps = false
        options.concurrentWorkerCount = 1
        return options
    }

    @MainActor
    func unload() async {
        await pipe?.unloadModels()
        pipe = nil
        isInitialized = false
        currentModelVariant = ""
    }

    private func decodingOptions(for language: String) -> DecodingOptions {
        if currentModelVariant == AIModel.taraVariant {
            var options = Self.taraDecodingOptions()
            options.withoutTimestamps = true
            return options
        }
        if currentModelVariant == AIModel.hinglishVariant {
            return Self.dictationDecodingOptions(language: "en")
        }
        let englishOnly = AIModel.availableModels.first { $0.variant == currentModelVariant }?.isEnglishOnly == true
        return Self.dictationDecodingOptions(language: language, englishOnly: englishOnly)
    }

    static func dictationDecodingOptions(language: String, englishOnly: Bool = false) -> DecodingOptions {
        var options = DecodingOptions()
        options.task = .transcribe
        if language == "hinglish" {
            options.language = "en"
            options.detectLanguage = false
        } else if englishOnly {
            options.language = "en"
            options.detectLanguage = false
        } else if language == "auto" {
            options.language = nil
            options.detectLanguage = true
        } else {
            options.language = language
            options.detectLanguage = false
        }
        return options
    }

    static func normalizedTranscription(from rawText: String) -> String {
        var normalized = rawText

        for pattern in placeholderPatterns {
            normalized = normalized.replacingOccurrences(
                of: pattern,
                with: " ",
                options: .regularExpression
            )
        }

        normalized = normalized.replacingOccurrences(
            of: bracketedNoisePattern,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )

        normalized = normalized.replacingOccurrences(of: "\r\n", with: "\n")
        normalized = normalized.replacingOccurrences(of: "\r", with: "\n")
        normalized = normalized.replacingOccurrences(
            of: #"[ \t]+"#, with: " ", options: .regularExpression)
        normalized = normalized.replacingOccurrences(
            of: #" *\n *"#, with: "\n", options: .regularExpression)
        normalized = normalized.replacingOccurrences(
            of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)

        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
