import XCTest
@testable import Yapper

/// Opt-in: downloads the English default (Cohere Transcribe 2.0 Nano) and the Parakeet models through
/// the app's own download and load code, then dictates and transcribes a conversation from a spoken
/// clip. Models land in the test's temporary store, so each run downloads them again (about 1.9 GB).
/// YAPPER_SMOKE_VARIANT picks one model, such as cohere-transcribe-2.0 (4.3 GB).
///
///     YAPPER_MODEL_DOWNLOAD_TESTS=1 YAPPER_SPEECH_FIXTURE=/path/clip.wav \
///     YAPPER_SPEECH_EXPECTED=tomorrow,afternoon bash scripts/test.sh
@MainActor
final class EnglishModelSmokeTests: XCTestCase {
    func testEnglishModelsDownloadAndTranscribeSpeech() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["YAPPER_MODEL_DOWNLOAD_TESTS"] == "1", let fixture = environment["YAPPER_SPEECH_FIXTURE"] else {
            throw XCTSkip("Opt-in model download test")
        }
        let expected = (environment["YAPPER_SPEECH_EXPECTED"] ?? "tomorrow").split(separator: ",").map(String.init)
        let audio = URL(fileURLWithPath: fixture)
        let defaults = UserDefaults.standard
        let savedWords = defaults.string(forKey: DictationPreferences.preferredWordsKey)
        let wordList = environment["YAPPER_SMOKE_WORDS"] ?? "Yapper,Santana Row"
        defaults.set(wordList.split(separator: ",").joined(separator: "\n"), forKey: DictationPreferences.preferredWordsKey)
        defer { defaults.set(savedWords, forKey: DictationPreferences.preferredWordsKey) }
        let variants = environment["YAPPER_SMOKE_VARIANT"].map { [$0] }
            ?? [CohereCatalog.nanoVariant, ParakeetCatalog.v2Variant, ParakeetCatalog.ultraVariant]
        for variant in variants {
            try await ModelDownloadService.shared.downloadAndWait(variant: variant) { _ in }
            XCTAssertTrue(ModelStorage.transcriptionModelReady(variant), variant)
            let first = try await TranscriptionManager.shared.transcribeDetailed(
                audioFile: audio, variant: variant, language: "en")
            let output = try await TranscriptionManager.shared.transcribeDetailed(
                audioFile: audio, variant: variant, language: "en")
            for phrase in expected {
                XCTAssertTrue(output.text.localizedCaseInsensitiveContains(phrase), "\(variant): \(output.text)")
            }
            let words = try await NativeInferenceGate.shared.run {
                try await TranscriptionManager.shared.transcribeConversationWhileLocked(
                    audioFile: audio, variant: variant, language: "en") { _ in }
            }
            XCTAssertTrue(words.contains { $0.hasReliableTiming }, "\(variant) returned no word timings")
            let summary = String(format: "MODEL-SMOKE %@ load %.1fs first %.2fs warm %.2fs: %@", variant,
                first.timing.modelPreparation, first.timing.inference, output.timing.inference, output.text)
            print(summary)
            let attachment = XCTAttachment(string: summary)
            attachment.name = "MODEL-SMOKE \(variant)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
