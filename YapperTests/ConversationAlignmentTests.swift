import XCTest
import WhisperKit
@testable import Yapper

@MainActor
final class ConversationAlignmentTests: XCTestCase {
    func testRepeatedTurnsAndOverlapPreserveEveryWord() {
        let words = [
            ConversationWord(text: " Hello", start: 0, end: 0.4),
            ConversationWord(text: " yes", start: 1, end: 1.2),
            ConversationWord(text: " again", start: 2, end: 2.5),
            ConversationWord(text: " overlap", start: 3, end: 3.5),
            ConversationWord(text: " unassigned", start: 4, end: 4.3)
        ]
        let turns = [
            ConversationSpeakerTurn(speakerID: "a", start: 0, end: 0.8),
            ConversationSpeakerTurn(speakerID: "b", start: 1, end: 1.5),
            ConversationSpeakerTurn(speakerID: "a", start: 2, end: 3.8),
            ConversationSpeakerTurn(speakerID: "b", start: 3, end: 3.8)
        ]
        let result = ConversationAlignment.align(words: words, turns: turns, detectSpeakers: true)
        XCTAssertEqual(result.plainText, words.map(\.text).joined())
        // The overlapped word stays with the previous speaker; the stray word joins the nearest turn.
        XCTAssertEqual(result.segments.map(\.speakerID), ["1", "2", "1"])
        XCTAssertEqual(result.speakerIDs, ["1", "2"])
        XCTAssertFalse(result.formattedText.contains("Speaker uncertain"))
        XCTAssertFalse(result.formattedText.contains("†"))
    }

    func testSingleSpeakerAndShortReply() {
        let words = [ConversationWord(text: " Yes", start: 0, end: 0.15), ConversationWord(text: ", hello", start: 0.2, end: 1)]
        let result = ConversationAlignment.align(words: words, turns: [.init(speakerID: "a", start: 0, end: 1)], detectSpeakers: true)
        XCTAssertEqual(result.segments.count, 1)
        XCTAssertEqual(result.segments[0].text, " Yes, hello")
        XCTAssertEqual(result.segments[0].speakerID, "1")
    }

    func testSilenceAndInvalidTimingsRemainUnattributed() {
        XCTAssertTrue(ConversationAlignment.align(words: [], turns: [], detectSpeakers: true).segments.isEmpty)
        for word in [
            ConversationWord(text: "word", start: 1, end: 1),
            ConversationWord(text: "word", start: .nan, end: .infinity),
            ConversationWord(text: "word", start: 0, end: 1, hasReliableTiming: false)
        ] {
            let result = ConversationAlignment.align(words: [word], turns: [.init(speakerID: "a", start: 0, end: 3)], detectSpeakers: true)
            XCTAssertEqual(result.plainText, "word")
            XCTAssertNil(result.segments.first?.speakerID)
            XCTAssertTrue(result.segments[0].start.isFinite)
            XCTAssertTrue(result.segments[0].end.isFinite)
        }
    }

    func testBoundaryWordGoesToTheSpeakerWithMoreOverlap() {
        let turns: [ConversationSpeakerTurn] = [.init(speakerID: "a", start: 0, end: 1), .init(speakerID: "b", start: 1, end: 2)]
        let result = ConversationAlignment.align(words: [
            .init(text: " reply", start: 0.95, end: 1.15), .init(text: " sure", start: 1.3, end: 1.6)
        ], turns: turns, detectSpeakers: true)
        XCTAssertEqual(result.segments.map(\.speakerID), ["1"])
        XCTAssertEqual(result.plainText, " reply sure")
    }

    func testWordJustOutsideItsTurnGetsTheSpeakerAndDistantWordNeedsReview() {
        let turns: [ConversationSpeakerTurn] = [.init(speakerID: "a", start: 1, end: 2)]
        let late = ConversationAlignment.align(words: [.init(text: " done", start: 1.9, end: 2.1)], turns: turns, detectSpeakers: true)
        XCTAssertEqual(late.segments.first?.speakerID, "1")
        let gap = ConversationAlignment.align(words: [.init(text: " later", start: 2.6, end: 2.9)], turns: turns, detectSpeakers: true)
        XCTAssertEqual(gap.segments.first?.speakerID, "1")
        let distant = ConversationAlignment.align(words: [.init(text: " far", start: 4, end: 4.3)], turns: turns, detectSpeakers: true)
        XCTAssertNil(distant.segments.first?.speakerID)
    }

    func testShortFlipInsideAPhraseIsRelabelledButAPausedReplyIsKept() {
        let turns: [ConversationSpeakerTurn] = [
            .init(speakerID: "a", start: 0, end: 1.0), .init(speakerID: "b", start: 1.0, end: 1.3),
            .init(speakerID: "a", start: 1.3, end: 3), .init(speakerID: "b", start: 3.6, end: 3.9),
            .init(speakerID: "a", start: 4.6, end: 6),
        ]
        let words: [ConversationWord] = [
            .init(text: " we", start: 0.5, end: 0.9), .init(text: " should", start: 1.0, end: 1.3),
            .init(text: " go", start: 1.3, end: 1.7), .init(text: " yes", start: 3.6, end: 3.9),
            .init(text: " okay", start: 4.6, end: 5.0),
        ]
        let result = ConversationAlignment.align(words: words, turns: turns, detectSpeakers: true)
        XCTAssertEqual(result.segments.map(\.speakerID), ["1", "2", "1"])
        XCTAssertEqual(result.segments.map(\.text), [" we should go", " yes", " okay"])
    }

    func testSubwordTokensShareTheirWordsSpeaker() {
        let turns: [ConversationSpeakerTurn] = [.init(speakerID: "a", start: 0, end: 1.2), .init(speakerID: "b", start: 1.2, end: 3)]
        let words: [ConversationWord] = [
            .init(text: " Hello", start: 0.2, end: 0.6), .init(text: " intern", start: 0.9, end: 1.15),
            .init(text: "ational", start: 1.2, end: 1.4), .init(text: " friends", start: 1.6, end: 2.0),
            .init(text: " today", start: 2.1, end: 2.5),
        ]
        let result = ConversationAlignment.align(words: words, turns: turns, detectSpeakers: true)
        XCTAssertEqual(result.segments.map(\.text), [" Hello international", " friends today"])
        XCTAssertEqual(result.segments.map(\.speakerID), ["1", "2"])
    }

    func testWholeSegmentUsesTheSameOverlapRule() {
        let segment = ConversationWord(
            text: " Whole phrase", start: 1, end: 3, hasReliableTiming: false,
            allowsWholeRangeAssignment: true)
        let covered = ConversationAlignment.align(words: [segment],
            turns: [.init(speakerID: "a", start: 0.5, end: 3.5)], detectSpeakers: true)
        XCTAssertEqual(covered.segments.first?.speakerID, "1")
        let boundary = ConversationAlignment.align(words: [segment, .init(text: " next", start: 3.1, end: 3.4)], turns: [
            .init(speakerID: "a", start: 0.5, end: 1.5), .init(speakerID: "b", start: 1.5, end: 3.5)
        ], detectSpeakers: true)
        XCTAssertEqual(boundary.segments.map(\.speakerID), ["1"])
        let distant = ConversationAlignment.align(words: [segment],
            turns: [.init(speakerID: "a", start: 4.5, end: 6)], detectSpeakers: true)
        XCTAssertNil(distant.segments.first?.speakerID)
    }

    func testPartialWordMetadataPreservesAllSourceText() {
        let text = "  um hello, missing words world!  "
        for words in [
            [ConversationWord(text: "hello,", start: 1, end: 2), .init(text: "world!", start: 3, end: 4)],
            [ConversationWord(text: "unmatched", start: 1, end: 2)],
            []
        ] {
            let recovered = ConversationAlignment.preservingText(text, words: words, start: 0, end: 5)
            XCTAssertEqual(recovered.map(\.text).joined(), text)
            XCTAssertTrue(recovered.contains { !$0.hasReliableTiming })
        }
    }

    func testMultilingualTextAndNamesRoundTrip() throws {
        let text = " नमस्ते ગુજરાતી 你好 English"
        let words = ConversationAlignment.preservingText(text, words: [], start: 0, end: 8)
        let transcript = ConversationAlignment.align(words: words, turns: [], detectSpeakers: false)
        let decoded = try JSONDecoder().decode(ConversationTranscript.self, from: JSONEncoder().encode(transcript))
        XCTAssertEqual(decoded.plainText, text)
        XCTAssertFalse(decoded.formattedText.contains("Speaker uncertain"))
        XCTAssertEqual(ConversationTranscript.timestamp(3661), "01:01:01")
    }

    func testLegacyTranscriptDefaultsToTimestampedPresentation() throws {
        let raw = #"{"segments":[{"id":0,"start":0,"end":1,"text":" Hello","speakerID":null}],"speakerNames":{},"speakerDetectionRequested":false}"#
        let decoded = try JSONDecoder().decode(ConversationTranscript.self, from: Data(raw.utf8))
        XCTAssertTrue(decoded.showsTimestamps)
        XCTAssertTrue(decoded.formattedText.hasPrefix("[00:00:00] Hello"))
        XCTAssertNil(decoded.laughs)
    }

    func testParagraphPresentationPreservesTextAndGroupsBySpeaker() {
        let segments = [
            ConversationSegment(id: 0, start: 0, end: 1, text: " Hello", speakerID: "1"),
            ConversationSegment(id: 1, start: 4, end: 5, text: " again", speakerID: "1"),
            ConversationSegment(id: 2, start: 7, end: 8, text: " Reply", speakerID: "2"),
            ConversationSegment(id: 3, start: 8, end: 8.2, text: " yes", speakerID: nil),
        ]
        var transcript = ConversationTranscript(segments: segments, speakerNames: ["1": "Alice"],
            speakerDetectionRequested: true, timestampsVisible: false)
        XCTAssertFalse(transcript.showsTimestamps)
        XCTAssertEqual(transcript.paragraphBlocks.map(\.speakerID), ["1", "2"] )
        XCTAssertEqual(transcript.paragraphBlocks.flatMap(\.segments), segments)
        XCTAssertFalse(transcript.formattedText.contains("[00:"))
        XCTAssertTrue(transcript.formattedText.contains("Alice: Hello again"))
        XCTAssertTrue(transcript.formattedText.contains("Speaker 2: Reply yes†"))

        // Without speakers the pauses of 3 s and 2 s start new paragraphs.
        transcript.speakerDetectionRequested = false
        XCTAssertEqual(transcript.paragraphBlocks.flatMap(\.segments), segments)
        XCTAssertEqual(transcript.formattedText, "Hello\n\nagain\n\nReply yes")
        XCTAssertEqual(transcript.plainText, segments.map(\.text).joined())
    }

    /// Words of 0.3 s, one every 0.4 s, after the given extra pauses.
    private func spoken(_ text: String, pauses: [Int: TimeInterval] = [:]) -> [ConversationWord] {
        var time = 0.0
        return text.split(separator: " ").enumerated().map { index, word in
            time += pauses[index] ?? 0
            defer { time += 0.4 }
            return ConversationWord(text: " " + word, start: time, end: time + 0.3)
        }
    }

    private func paragraphs(_ words: [ConversationWord], turns: [ConversationSpeakerTurn]? = nil) -> [String] {
        var transcript = ConversationAlignment.align(words: words, turns: turns ?? [], detectSpeakers: turns != nil)
        transcript.timestampsVisible = false
        XCTAssertEqual(transcript.plainText, words.map(\.text).joined())
        return transcript.formattedText.components(separatedBy: "\n\n")
    }

    func testParagraphsWithoutSpeakersFollowSentenceEndsAndPauses() {
        // A sentence end needs a pause of 0.8 s; anywhere else it takes 2 s.
        XCTAssertEqual(paragraphs(spoken("One two. Three four. Five", pauses: [2: 0.8, 4: 0.5])), ["One two.", "Three four. Five"])
        XCTAssertEqual(paragraphs(spoken("One two three four", pauses: [1: 1.5, 2: 2.1])), ["One two", "three four"])
        let sentence = Array(repeating: "word", count: 24).joined(separator: " ") + " end. "
        XCTAssertEqual(paragraphs(spoken(sentence + sentence + sentence + sentence)).map(ParagraphRule.wordCount), [75, 25])
    }

    func testParagraphsWithSpeakersBreakAtTurnsAndInsideLongTurns() {
        let turns = [ConversationSpeakerTurn(speakerID: "a", start: 0, end: 5.9), .init(speakerID: "b", start: 6, end: 9)]
        let words = spoken("One two. Three four. Five six. Seven eight.", pauses: [2: 1, 4: 2.1, 6: 0.5])
        XCTAssertEqual(paragraphs(words, turns: turns), ["Speaker 1: One two. Three four.", "Five six.", "Speaker 2: Seven eight."])
        // A pause alone, inside a sentence, does not divide a turn.
        XCTAssertEqual(paragraphs(spoken("One two three", pauses: [2: 3]), turns: [.init(speakerID: "a", start: 0, end: 9)]),
                       ["Speaker 1: One two three"])
        let sentence = Array(repeating: "word", count: 24).joined(separator: " ") + " end. "
        XCTAssertEqual(paragraphs(spoken(sentence + sentence + sentence + sentence), turns: [.init(speakerID: "a", start: 0, end: 60)]).count, 2)
    }

    func testParagraphsKeepTimestampedPassagesTogether() {
        let words = spoken("One two. Three four.", pauses: [2: 0.85])
        let transcript = ConversationAlignment.align(words: words, turns: [], detectSpeakers: false)
        XCTAssertEqual(transcript.segments.count, 2)
        XCTAssertEqual(transcript.formattedText, "[00:00:00] One two. Three four.")
    }

    func testLatePunctuationStaysWithItsWord() {
        let words: [ConversationWord] = [.init(text: " Done", start: 0, end: 0.3), .init(text: ".", start: 2.5, end: 2.6),
                                         .init(text: " Next", start: 2.7, end: 3)]
        XCTAssertEqual(paragraphs(words), ["Done. Next"])
    }

    func testScriptsWithoutSpacesGetParagraphsAtTheirSentenceEnds() {
        let words: [ConversationWord] = [.init(text: "你好", start: 0, end: 0.5), .init(text: "。", start: 0.5, end: 0.6),
                                         .init(text: "再见", start: 1.6, end: 2)]
        XCTAssertEqual(paragraphs(words), ["你好。", "再见"])
    }

    func testSpeakerChangeNearASentenceEndMovesThere() {
        func labels(_ text: String, change: TimeInterval) -> [String] {
            let words = spoken(text)
            return ConversationAlignment.align(words: words, turns: [
                .init(speakerID: "a", start: 0, end: change), .init(speakerID: "b", start: change, end: 20),
            ], detectSpeakers: true).segments.map { "\($0.speakerID ?? "-"):\($0.text)" }
        }
        // The change after "What" or before "you" was a few words early or late.
        XCTAssertEqual(labels("I see. What would it be called?", change: 1.15), ["1: I see.", "2: What would it be called?"])
        XCTAssertEqual(labels("How are you today? Fine, thanks.", change: 1.15), ["1: How are you today?", "2: Fine, thanks."])
        // A change in the middle of a sentence, and text without sentence ends, stay as they are.
        XCTAssertEqual(labels("One two three four five six seven eight.", change: 1.55), ["1: One two three four", "2: five six seven eight."])
        XCTAssertEqual(labels("What would it be called", change: 0.35), ["1: What", "2: would it be called"])
    }

    func testLateCommaStaysWithItsWordsSpeaker() {
        // It comes more than 1 s after its word started, when the other person is already speaking.
        let words: [ConversationWord] = [.init(text: " We", start: 0, end: 0.3), .init(text: " agree", start: 0.4, end: 0.8),
                                         .init(text: ",", start: 1.6, end: 1.7), .init(text: " mostly", start: 1.8, end: 2.2)]
        let result = ConversationAlignment.align(words: words, turns: [
            .init(speakerID: "a", start: 0, end: 1), .init(speakerID: "b", start: 1.5, end: 3),
        ], detectSpeakers: true)
        XCTAssertEqual(result.segments.map(\.text), [" We agree,", " mostly"])
    }

    func testLaughsAppearBetweenWordsAndBetweenParagraphsButNotInPlainText() throws {
        let words = spoken("That was so funny today. Next topic now.", pauses: [5: 1])
        // One in the middle of a paragraph, one in the pause between the two, one after the last word.
        let laughs = [ConversationLaugh(start: 1, end: 1.2), .init(start: 2, end: 2.8), .init(start: 9, end: 10)]
        var transcript = ConversationAlignment.align(words: words, turns: [], detectSpeakers: false, laughs: laughs)
        transcript.timestampsVisible = false
        XCTAssertEqual(transcript.formattedText,
            "That was so (laughter) funny today.\n\n(laughter)\n\nNext topic now.\n\n(laughter)")
        XCTAssertEqual(transcript.plainText, " That was so funny today. Next topic now.")
        XCTAssertFalse(transcript.previewText.contains("laughter"))
        transcript.timestampsVisible = true
        XCTAssertEqual(transcript.formattedText,
            "[00:00:00] That was so (laughter) funny today.\n(laughter)\n[00:00:03] Next topic now.\n(laughter)")
        let reopened = try JSONDecoder().decode(ConversationTranscript.self, from: JSONEncoder().encode(transcript))
        XCTAssertEqual(reopened, transcript)
    }

    func testLaughWithoutWordTimesUsesTheNearestSegmentEdge() {
        let words: [ConversationWord] = [
            .init(text: " First whole segment.", start: 0, end: 4, hasReliableTiming: false, allowsWholeRangeAssignment: true),
            .init(text: " Second one", start: 4.2, end: 8, hasReliableTiming: false, allowsWholeRangeAssignment: true),
        ]
        var transcript = ConversationAlignment.align(words: words, turns: [], detectSpeakers: false, laughs: [.init(start: 2.5, end: 3.5)])
        transcript.timestampsVisible = false
        XCTAssertEqual(transcript.formattedText, "First whole segment. (laughter) Second one")
    }

    func testDictationParagraphsSurviveTheNameStepAndCleanup() {
        let words = spoken("Open the code x page. Then we go on. Ask santa anna row today.", pauses: [5: 1, 9: 1])
        let paragraphs = ConversationAlignment.paragraphs(in: words)
        XCTAssertEqual(paragraphs, ["Open the code x page.", "Then we go on.", "Ask santa anna row today."])
        // Two words became one name, then three words became two.
        let text = ParakeetEngine.keepingParagraphs(paragraphs,
            in: "Open the Codex page. Then we go on. Ask Santana Row today.", replacements: [(2..<4, 1), (10..<13, 2)])
        XCTAssertEqual(text, "Open the Codex page.\n\nThen we go on.\n\nAsk Santana Row today.")
        let normalized = WhisperService.normalizedTranscription(from: text)
        XCTAssertEqual(DictationCleanup.apply(to: normalized, enabled: true), text)
        XCTAssertEqual(DictationCleanup.apply(to: normalized, enabled: false), text)
        // Words that do not add up, or a replacement without a position, leave one block.
        for replacements: [(range: Range<Int>?, words: Int)] in [[(2..<4, 2)], [(nil, 1), (10..<13, 2)]] {
            XCTAssertEqual(ParakeetEngine.keepingParagraphs(paragraphs, in: "Open the Codex page. Then", replacements: replacements),
                           "Open the Codex page. Then")
        }
    }

    func testPreviewTextIsOneLineWithoutTimestampsOrReviewMarks() {
        let transcript = ConversationTranscript(segments: [
            .init(id: 0, start: 0, end: 1, text: " Hello\n\n", speakerID: "1"),
            .init(id: 1, start: 9, end: 10, text: " there", speakerID: nil),
        ], speakerNames: ["1": "Alice"], speakerDetectionRequested: true)
        XCTAssertTrue(transcript.formattedText.contains("[00:"))
        XCTAssertTrue(transcript.formattedText.contains("†"))
        XCTAssertEqual(transcript.previewText, "Hello there")
        let item = HistoryItem(id: UUID(), date: Date(), transcript: "First line\n\n  second", duration: 1,
            audioFileURL: nil, modelUsed: nil, transcriptionTime: nil)
        XCTAssertEqual(item.previewText, "First line second")
    }

    func testSpeechChunksPreserveRegionsWithinAudioBounds() {
        let ranges = ConversationAlignment.speechChunks([0..<10, 12..<20, 18..<35, 40..<100], sampleCount: 55, maxSamples: 20)
        XCTAssertEqual(ranges, [0..<20, 20..<35, 40..<55])
        XCTAssertTrue(ConversationAlignment.speechChunks([], sampleCount: 0, maxSamples: 20).isEmpty)
        XCTAssertTrue(ConversationAlignment.speechChunks([0..<10], sampleCount: 10, maxSamples: 0).isEmpty)
    }

    func testShortAudioPreservesLeadingContext() {
        XCTAssertEqual(ConversationAlignment.speechChunks([106..<3232], sampleCount: 3232, maxSamples: 12000), [0..<3232])
        XCTAssertTrue(ConversationAlignment.speechChunks([], sampleCount: 3232, maxSamples: 12000).isEmpty)
    }

    func testShortPauseWithinSameSpeakerDoesNotSplitGreeting() {
        let words = [ConversationWord(text: "Hi,", start: 2.34, end: 2.90),
                     .init(text: " how's it going?", start: 3.06, end: 3.92)]
        let turns = [ConversationSpeakerTurn(speakerID: "a", start: 0.96, end: 2.4),
                     .init(speakerID: "a", start: 2.8, end: 4.88)]
        let transcript = ConversationAlignment.align(words: words, turns: turns, detectSpeakers: true)
        XCTAssertEqual(transcript.segments.count, 1)
        XCTAssertEqual(transcript.segments[0].speakerID, "1")
        XCTAssertEqual(transcript.plainText, "Hi, how's it going?")
        let overlap = turns + [.init(speakerID: "b", start: 2.5, end: 2.7)]
        let blip = ConversationAlignment.align(words: words, turns: overlap, detectSpeakers: true)
        XCTAssertEqual(blip.plainText, "Hi, how's it going?")
        XCTAssertTrue(blip.segments.allSatisfy { $0.speakerID != nil })
    }

    func testReadingBlocksPreserveEvidenceAndMarkUnassignedText() throws {
        let segments = [
            ConversationSegment(id: 7, start: 0, end: 1, text: "Hello", speakerID: "1"),
            ConversationSegment(id: 9, start: 1, end: 1.4, text: " there", speakerID: nil),
            ConversationSegment(id: 12, start: 1.4, end: 2, text: ", friend.", speakerID: "1"),
            ConversationSegment(id: 14, start: 2.2, end: 3, text: " Yes.", speakerID: "2")
        ]
        var transcript = ConversationTranscript(segments: segments, speakerDetectionRequested: true)
        XCTAssertEqual(transcript.readingBlocks.count, 2)
        XCTAssertEqual(transcript.readingBlocks.flatMap(\.segments), segments)
        XCTAssertEqual(transcript.plainText, "Hello there, friend. Yes.")
        XCTAssertEqual(transcript.readingText(for: transcript.readingBlocks[0]), "Hello there, friend.")
        XCTAssertTrue(transcript.formattedText.contains(" there†, friend."))
        XCTAssertFalse(transcript.formattedText.contains("unassigned:"))
        transcript.speakerNames["1"] = "Alice"
        XCTAssertTrue(transcript.formattedText.contains("Alice:"))
        XCTAssertNil(transcript.segments[1].speakerID)
        let reopened = try JSONDecoder().decode(ConversationTranscript.self, from: JSONEncoder().encode(transcript))
        XCTAssertEqual(reopened.formattedText, transcript.formattedText)
    }

    func testReadingBlocksDoNotBridgeSpeakerChangesOrLongPauses() {
        for (nextSpeaker, pause, expected) in [("2", 0.1, 2), ("1", 3.0, 2)] {
            let transcript = ConversationTranscript(segments: [
                .init(id: 0, start: 0, end: 1, text: "One", speakerID: "1"),
                .init(id: 1, start: 1, end: 1.3, text: " unclear", speakerID: nil),
                .init(id: 2, start: 1.3 + pause, end: 5, text: " next", speakerID: nextSpeaker)
            ], speakerDetectionRequested: true)
            XCTAssertEqual(transcript.readingBlocks.count, expected)
            XCTAssertEqual(transcript.readingBlocks.flatMap(\.segments), transcript.segments)
        }
        let unknown = ConversationTranscript(segments: [.init(id: 0, start: 0, end: 1, text: "Unknown", speakerID: nil)], speakerDetectionRequested: true)
        XCTAssertEqual(unknown.readingBlocks.count, 1)
        XCTAssertTrue(unknown.formattedText.contains("Needs review"))
        XCTAssertTrue(unknown.formattedText.contains("Unknown†"))
    }

    func testBriefUncertaintyAtStartMiddleAndEndKeepsReadingFlow() {
        let segments: [ConversationSegment] = [
            .init(id: 0, start: 0, end: 0.2, text: "Well, ", speakerID: nil),
            .init(id: 1, start: 0.2, end: 1, text: "I think", speakerID: "1"),
            .init(id: 2, start: 1, end: 1.2, text: " so.", speakerID: nil),
            .init(id: 3, start: 1.2, end: 2, text: " Yes", speakerID: "2"),
            .init(id: 4, start: 2, end: 2.2, text: ", exactly.", speakerID: nil)
        ]
        let transcript = ConversationTranscript(segments: segments, speakerDetectionRequested: true)
        XCTAssertEqual(transcript.readingBlocks.count, 2)
        XCTAssertEqual(transcript.readingBlocks.map(\.speakerID), ["1", "2"])
        XCTAssertEqual(transcript.readingBlocks.flatMap(\.segments), segments)
        XCTAssertEqual(transcript.readingBlocks.map { transcript.readingText(for: $0) }, ["Well, I think so.", "Yes, exactly."])
        XCTAssertEqual(transcript.segments.map(\.speakerID), [nil, "1", nil, "2", nil])
        XCTAssertTrue(transcript.formattedText.contains("Well,† I think so.†"))
        XCTAssertFalse(transcript.formattedText.contains("Needs review:"))
    }

    func testLongUnknownPassageStaysSeparateAndTextRemainsExact() {
        let segments: [ConversationSegment] = [
            .init(id: 0, start: 0, end: 1, text: "Hello", speakerID: "1"),
            .init(id: 1, start: 1, end: 6, text: " नमस्ते ગુજરાતી 你好 unsure passage here", speakerID: nil),
            .init(id: 2, start: 6, end: 7, text: " again", speakerID: "2")
        ]
        let transcript = ConversationTranscript(segments: segments, speakerDetectionRequested: true)
        XCTAssertEqual(transcript.readingBlocks.count, 3)
        XCTAssertEqual(transcript.readingBlocks.flatMap(\.segments), segments)
        XCTAssertEqual(transcript.plainText, segments.map(\.text).joined())
        XCTAssertTrue(transcript.formattedText.contains("Needs review:"))
    }

    func testSingleSpeakerDecodeSkipsWordAlignmentButKeepsSegmentTimes() {
        let options = WhisperService.conversationDecodingOptions(wordTimestamps: false)
        XCTAssertFalse(options.wordTimestamps)
        XCTAssertFalse(options.withoutTimestamps)
        XCTAssertTrue(options.detectLanguage)
        XCTAssertEqual(options.task, .transcribe)
    }

    func testConversationUsesAutomaticLanguageAndWordTimestamps() {
        let options = WhisperService.conversationDecodingOptions()
        XCTAssertNil(options.language)
        XCTAssertTrue(options.detectLanguage)
        XCTAssertTrue(options.wordTimestamps)
        XCTAssertFalse(options.withoutTimestamps)
        XCTAssertEqual(options.task, .transcribe)
        XCTAssertEqual(options.concurrentWorkerCount, 1)
        XCTAssertTrue(AIModel.availableModels.contains { $0.variant == "openai_whisper-large-v3-v20240930_turbo" })
    }
}
