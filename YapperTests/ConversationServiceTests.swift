import XCTest
import AVFoundation
import FluidAudio
import SoundAnalysis
@testable import Yapper

@MainActor
private final class ControlledConversationProcessor: ConversationProcessing {
    var words = [ConversationWord(text: " um German", start: 0, end: 1)]
    var turns = [ConversationSpeakerTurn(speakerID: "a", start: 0, end: 1)]
    var transcribeError: Error?
    var diarizeError: Error?
    var transcriptionStarted: XCTestExpectation?
    var diarizationStarted: XCTestExpectation?
    var holdTranscription = false
    var holdDiarization = false
    var release: CheckedContinuation<Void, Never>?
    var diarizationCount = 0
    var requestedWordTimestamps: [Bool] = []
    var laughs: Result<[ConversationLaugh], Error> = .success([])

    func transcribe(_ url: URL, variant: String, language: String, wordTimestamps: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationWord] {
        requestedWordTimestamps.append(wordTimestamps)
        transcriptionStarted?.fulfill()
        if holdTranscription { await withCheckedContinuation { release = $0 } }
        if let transcribeError { throw transcribeError }
        progress(1)
        return words
    }

    func diarize(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> [ConversationSpeakerTurn] {
        diarizationCount += 1
        diarizationStarted?.fulfill()
        if holdDiarization { await withCheckedContinuation { release = $0 } }
        if let diarizeError { throw diarizeError }
        return turns
    }

    func laughs(in url: URL) async throws -> [ConversationLaugh] { try laughs.get() }
}

@MainActor
final class ConversationServiceTests: XCTestCase {
    private let audio = URL(fileURLWithPath: "/unused-test-fixture.wav")

    func testSuccessAndDiarizationDisabled() async throws {
        let processor = ControlledConversationProcessor()
        let service = ConversationService(processor: processor, gate: NativeInferenceGate())
        let result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true)
        XCTAssertEqual(result.plainText, " um German")
        XCTAssertEqual(result.speakerIDs, ["1"])
        XCTAssertFalse(service.isProcessing)
        let unlabeled = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: false)
        XCTAssertFalse(unlabeled.speakerDetectionRequested)
        XCTAssertEqual(unlabeled.plainText, result.plainText)
        XCTAssertEqual(processor.diarizationCount, 1)
        XCTAssertEqual(processor.requestedWordTimestamps, [true, false])
    }

    func testSpeakerFailurePreservesUnlabeledTranscript() async throws {
        let processor = ControlledConversationProcessor()
        processor.diarizeError = ConversationError.invalidSpeakerModels
        let service = ConversationService(processor: processor, gate: NativeInferenceGate())
        let result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true)
        XCTAssertEqual(result.plainText, " um German")
        XCTAssertTrue(result.speakerIDs.isEmpty)
        XCTAssertTrue(result.warning?.contains("full unlabeled transcript was kept") == true)
        XCTAssertFalse(service.isProcessing)
    }

    func testLaughsAreMarkedAndAFailedSearchKeepsTheTranscript() async throws {
        let processor = ControlledConversationProcessor()
        processor.laughs = .success([ConversationLaugh(start: 1.5, end: 2.5)])
        let service = ConversationService(processor: processor, gate: NativeInferenceGate())
        for speakers in [true, false] {
            var result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: speakers)
            result.timestampsVisible = false
            XCTAssertEqual(result.formattedText, (speakers ? "Speaker 1: " : "") + "um German\n\n(laughter)")
            XCTAssertEqual(result.plainText, " um German")
        }
        processor.laughs = .failure(ConversationError.invalidAudio)
        let result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true)
        XCTAssertEqual(result.plainText, " um German")
        XCTAssertNil(result.laughs)
        XCTAssertNil(result.warning)
    }

    func testOverlappingLaughterWindowsAreOneLaugh() {
        let windows = [ConversationLaugh(start: 3, end: 4), .init(start: 0, end: 1), .init(start: 0.5, end: 1.5), .init(start: 1.5, end: 2.5)]
        XCTAssertEqual(LaughterDetector.join(windows), [.init(start: 0, end: 1.5), .init(start: 1.5, end: 2.5), .init(start: 3, end: 4)])
    }

    func testSoundClassifierKnowsTheLaughterSoundsAndHearsNoneInSilence() async throws {
        let known = try SNClassifySoundRequest(classifierIdentifier: .version1).knownClassifications
        XCTAssertTrue(LaughterDetector.sounds.isSubset(of: known), "\(LaughterDetector.sounds.subtracting(known))")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let laughs = try await LaughterDetector.laughs(in: url)
        XCTAssertTrue(laughs.isEmpty)
    }

    func testTranscriptionFailureAndSilence() async throws {
        let processor = ControlledConversationProcessor()
        processor.transcribeError = ConversationError.invalidAudio
        let service = ConversationService(processor: processor, gate: NativeInferenceGate())
        do {
            _ = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true)
            XCTFail("Expected the transcription error")
        } catch { XCTAssertFalse(service.isProcessing) }
        processor.transcribeError = nil
        processor.words = []
        let result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true)
        XCTAssertTrue(result.segments.isEmpty)
        XCTAssertEqual(processor.diarizationCount, 0)
    }

    func testCancellationWaitsForNativeInferenceAndRejectsAnotherJob() async throws {
        for duringDiarization in [false, true] {
            let processor = ControlledConversationProcessor()
            let started = expectation(description: "native inference started")
            processor.holdTranscription = !duringDiarization
            processor.holdDiarization = duringDiarization
            if duringDiarization { processor.diarizationStarted = started }
            else { processor.transcriptionStarted = started }
            let gate = NativeInferenceGate()
            let service = ConversationService(processor: processor, gate: gate)
            let task = Task { try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true) }
            await fulfillment(of: [started], timeout: 3)
            service.cancel()
            XCTAssertTrue(service.isProcessing)
            XCTAssertTrue(service.cancellationRequested)
            do {
                _ = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: false)
                XCTFail("Must reject overlapping job")
            } catch { XCTAssertEqual(error.localizedDescription, ConversationError.busy.localizedDescription) }
            var nextInferenceStarted = false
            let next = Task { await gate.run { nextInferenceStarted = true } }
            await Task.yield()
            XCTAssertFalse(nextInferenceStarted)
            processor.release?.resume()
            processor.release = nil
            do {
                _ = try await task.value
                XCTFail("Canceled results must be discarded")
            } catch { XCTAssertEqual(error.localizedDescription, ConversationError.cancelled.localizedDescription) }
            await next.value
            XCTAssertTrue(nextInferenceStarted)
            XCTAssertFalse(service.isProcessing)
            XCTAssertEqual(processor.diarizationCount, duringDiarization ? 1 : 0)
        }
    }

    func testSingleSpeakerBypassesDiarizerWithoutChangingText() async throws {
        let processor = ControlledConversationProcessor()
        processor.words.append(.init(text: " again", start: 3, end: 4, hasReliableTiming: false))
        let service = ConversationService(processor: processor, gate: NativeInferenceGate())
        let result = try await service.process(audio, variant: "openai_whisper-large-v3-v20240930_turbo", detectSpeakers: true, singleSpeaker: true)
        XCTAssertEqual(result.plainText, " um German again")
        XCTAssertEqual(result.segments.map(\.speakerID), ["1", "1"])
        XCTAssertEqual(processor.diarizationCount, 0)
        XCTAssertTrue(result.speakerDetectionRequested)
        XCTAssertEqual(result.unassignedCount, 0)
        XCTAssertEqual(processor.requestedWordTimestamps, [false])
    }

    func testMissingModelsFailWithoutDownload() async throws {
        XCTAssertTrue(AppEnvironment.usesIsolatedStorage)
        XCTAssertFalse(LocalConversationProcessor.transcriptionModelsReady(variant: "openai_whisper-large-v3-v20240930_turbo"))
        let processor = LocalConversationProcessor()
        do {
            _ = try await processor.transcribe(audio, variant: "openai_whisper-large-v3-v20240930_turbo", language: "auto", wordTimestamps: true) { _ in }
            XCTFail("Missing models must not trigger a download")
        } catch { XCTAssertEqual(error.localizedDescription, ConversationError.modelsMissing.localizedDescription) }
    }

    func testNemotronSpeakerModelContractUsesEightSpeakerCheckpoint() {
        XCTAssertEqual(LocalConversationProcessor.speakerConfig.numSpeakers, 8)
        XCTAssertEqual(LocalConversationProcessor.speakerConfig.modelFileName,
            "Nemotron3Diarizer_fast128.mlmodelc")
        XCTAssertTrue(LocalConversationProcessor.speakerModelURL.path.contains("nemotron-3-diarization"))
        XCTAssertEqual(LocalConversationProcessor.speakerVersionURL.lastPathComponent,
            ModelNames.Nemotron3.weightsVersionFile)
    }
}
