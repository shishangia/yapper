import Foundation

struct ConversationSegment: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let start: TimeInterval
    var end: TimeInterval
    var text: String
    var speakerID: String?
    var originalText: String? = nil
}

/// A laugh in the recording. It is kept beside the words, so word counts, search and previews never see it.
nonisolated struct ConversationLaugh: Codable, Equatable, Sendable {
    static let tag = "(laughter)"
    let start: TimeInterval
    let end: TimeInterval
    var middle: TimeInterval { (start + end) / 2 }
}

struct ConversationTranscript: Codable, Equatable, Sendable {
    var segments: [ConversationSegment]
    var speakerNames: [String: String] = [:]
    var speakerDetectionRequested: Bool
    var warning: String?
    var singleSpeakerUndo: SpeakerAssignmentSnapshot? = nil
    /// Optional for backward-compatible decoding. Existing transcripts keep
    /// the timestamped presentation they were saved with before this setting.
    var timestampsVisible: Bool? = nil
    /// Optional for the same reason; nil also when no laugh was found.
    var laughs: [ConversationLaugh]? = nil

    var plainText: String { segments.map(\.text).joined() }
    /// One line of spoken words for list rows: no timestamps, labels, or review marks.
    var previewText: String { plainText.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    var speakerIDs: [String] {
        (segments.compactMap(\.speakerID) + speakerNames.keys.sorted()).reduce(into: []) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }
    }

    func speakerName(for id: String?) -> String {
        guard let id else { return "Needs review" }
        return speakerNames[id] ?? "Speaker \(id)"
    }

    var unassignedCount: Int { speakerDetectionRequested ? segments.filter { $0.speakerID == nil }.count : 0 }
    var showsTimestamps: Bool { timestampsVisible ?? true }

    var readingBlocks: [ConversationReadingBlock] {
        var blocks: [ConversationReadingBlock] = []
        var index = 0
        func isContinuous(_ previous: ConversationSegment, _ next: ConversationSegment) -> Bool {
            next.start >= previous.start && next.start - previous.end <= 1
        }
        while index < segments.count {
            let first = segments[index]
            if speakerDetectionRequested && first.speakerID == nil {
                var passage = [first]
                index += 1
                while index < segments.count, segments[index].speakerID == nil,
                      isContinuous(passage[passage.count - 1], segments[index]) {
                    passage.append(segments[index])
                    index += 1
                }
                let text = passage.map(\.text).joined()
                let last = passage[passage.count - 1]
                let isShort = last.end - first.start <= 2 && text.count <= 48
                    && text.split(whereSeparator: \.isWhitespace).count <= 4
                if isShort, let previous = blocks.last, previous.speakerID != nil,
                   let previousEnd = previous.segments.last, isContinuous(previousEnd, first) {
                    blocks[blocks.count - 1].segments.append(contentsOf: passage)
                } else if isShort, index < segments.count, let speaker = segments[index].speakerID,
                          isContinuous(last, segments[index]) {
                    passage.append(segments[index])
                    blocks.append(ConversationReadingBlock(segments: passage, speakerID: speaker))
                    index += 1
                } else {
                    blocks.append(ConversationReadingBlock(segments: passage, speakerID: nil))
                }
            } else {
                if let previous = blocks.last, let last = previous.segments.last,
                   (!speakerDetectionRequested || previous.speakerID == first.speakerID),
                   isContinuous(last, first) {
                    blocks[blocks.count - 1].segments.append(first)
                } else {
                    blocks.append(ConversationReadingBlock(segments: [first], speakerID: first.speakerID))
                }
                index += 1
            }
        }
        return blocks
    }

    /// Paragraph mode starts a paragraph at each speaker change and, inside a turn or a transcript
    /// without speakers, where `ParagraphRule` finds a break.
    var paragraphBlocks: [ConversationReadingBlock] {
        let passages = speakerDetectionRequested || segments.isEmpty
            ? readingBlocks : [ConversationReadingBlock(segments: segments, speakerID: nil)]
        var blocks: [ConversationReadingBlock] = []
        var words = 0
        for passage in passages {
            for segment in passage.segments {
                let previous = blocks.last
                let sameTurn = previous?.speakerID == passage.speakerID
                if sameTurn, let last = previous?.segments.last,
                   !ParagraphRule.breaks(after: last.text, pause: segment.start - last.end, words: words,
                                         speakers: speakerDetectionRequested) {
                    blocks[blocks.count - 1].segments.append(segment)
                } else {
                    words = 0
                    blocks.append(ConversationReadingBlock(segments: [segment], speakerID: passage.speakerID,
                                                           continuesTurn: previous != nil && sameTurn))
                }
                words += ParagraphRule.wordCount(segment.text)
            }
        }
        return blocks
    }

    var displayedBlocks: [ConversationReadingBlock] {
        var blocks = showsTimestamps ? readingBlocks : paragraphBlocks
        guard let laughs, !laughs.isEmpty, !blocks.isEmpty else { return blocks }
        let spans = segments.map { (start: $0.start, end: $0.end) }
        let gaps = Set(laughs.map { ConversationAlignment.nearestGap(to: $0.middle, in: spans) })
        let followers = Set(gaps.filter { $0 < segments.count }.map { segments[$0].id })
        for index in blocks.indices {
            blocks[index].laughsBefore = followers.intersection(blocks[index].segments.map(\.id))
        }
        blocks[blocks.count - 1].endsWithLaugh = gaps.contains(segments.count)
        return blocks
    }

    func readingText(for block: ConversationReadingBlock) -> String {
        block.segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var formattedText: String {
        var lines: [String] = []
        for block in displayedBlocks {
            if block.startsWithLaugh { lines.append(ConversationLaugh.tag) }
            let passage = block.segments.reduce(into: "") { text, segment in
                if block.hasLaugh(before: segment) {
                    text += (text.last?.isWhitespace == true ? "" : " ") + ConversationLaugh.tag
                        + (segment.text.first?.isWhitespace == true ? "" : " ")
                }
                guard speakerDetectionRequested && segment.speakerID == nil else { text += segment.text; return }
                let trailing = String(segment.text.reversed().prefix(while: \.isWhitespace).reversed())
                text += String(segment.text.dropLast(trailing.count)) + "†" + trailing
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            let speaker = block.speakerID.map { speakerName(for: $0) } ?? "Needs review"
            if showsTimestamps {
                lines.append("[\(Self.timestamp(block.start))]\(speakerDetectionRequested ? " \(speaker):" : "") \(passage)")
            } else {
                lines.append(speakerDetectionRequested && !block.continuesTurn ? "\(speaker): \(passage)" : passage)
            }
            if block.endsWithLaugh { lines.append(ConversationLaugh.tag) }
        }
        let text = lines.joined(separator: showsTimestamps ? "\n" : "\n\n")
        return unassignedCount > 0 ? text + "\n\n† Speaker attribution needs review for the marked words." : text
    }

    static func timestamp(_ seconds: TimeInterval) -> String {
        let value = seconds.isFinite ? Int(max(0, seconds)) : 0
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
}

struct SpeakerAssignmentSnapshot: Codable, Equatable, Sendable {
    let segmentIDs: [Int]
    let speakerIDs: [String?]
    let speakerNames: [String: String]
    let speakerDetectionRequested: Bool
}

struct ConversationReadingBlock: Identifiable {
    var segments: [ConversationSegment]
    let speakerID: String?
    /// A later paragraph of the same turn, shown without repeating the speaker's name.
    var continuesTurn = false
    /// IDs of the segments a laugh comes right before.
    var laughsBefore: Set<Int> = []
    var endsWithLaugh = false
    var id: Int { segments[0].id }
    var start: TimeInterval { segments[0].start }
    /// A laugh between two blocks gets its own line; one inside a block stays between its words.
    var startsWithLaugh: Bool { laughsBefore.contains(id) }
    func hasLaugh(before segment: ConversationSegment) -> Bool {
        segment.id != id && laughsBefore.contains(segment.id)
    }
}

/// Where a new paragraph starts. With speakers the turns already divide the text, so only a long pause or
/// a long turn does. Windows applies the same rules (`ParagraphRule` in Yapper.Core/Transcript.cs).
enum ParagraphRule {
    static let longPause: TimeInterval = 2
    static let sentencePause: TimeInterval = 0.8
    static let longParagraph = 60

    static func breaks(after text: String, pause: TimeInterval, words: @autoclosure () -> Int, speakers: Bool) -> Bool {
        guard endsSentence(text) else { return !speakers && pause >= longPause }
        return pause >= (speakers ? longPause : sentencePause) || words() >= longParagraph
    }

    static func endsSentence(_ text: String) -> Bool {
        text.last { !$0.isWhitespace && !"\"'”’)]".contains($0) }.map { ".?!।。？！".contains($0) } ?? false
    }

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }
}

struct ConversationWord: Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    var hasReliableTiming = true
    /// A model without word-alignment heads may still provide a trustworthy
    /// timestamp for the whole segment. Attribute it only when one speaker turn
    /// covers that complete range.
    var allowsWholeRangeAssignment = false
}

struct ConversationSpeakerTurn: Sendable {
    let speakerID: String
    let start: TimeInterval
    let end: TimeInterval
}

enum ConversationAlignment {
    static func speechChunks(_ regions: [Range<Int>], sampleCount: Int, maxSamples: Int) -> [Range<Int>] {
        guard sampleCount > 0, maxSamples > 0, !regions.isEmpty else { return [] }
        if sampleCount <= maxSamples { return [0..<sampleCount] }
        var chunks: [Range<Int>] = []
        for region in regions {
            var lower = max(chunks.last?.upperBound ?? 0, max(0, region.lowerBound))
            let upper = min(sampleCount, region.upperBound)
            guard lower < upper else { continue }
            if let last = chunks.last, upper - last.lowerBound <= maxSamples {
                chunks[chunks.count - 1] = last.lowerBound..<upper
                continue
            }
            while lower < upper {
                let end = min(upper, lower + maxSamples)
                chunks.append(lower..<end)
                lower = end
            }
        }
        return chunks
    }

    /// Segments split at speaker changes, pauses over 1 s, paragraph starts and laughs, so the saved segment
    /// times are enough to show paragraphs and to place each laugh between the right words.
    static func align(words: [ConversationWord], turns: [ConversationSpeakerTurn], detectSpeakers: Bool,
                      laughs: [ConversationLaugh] = []) -> ConversationTranscript {
        let sortedTurns = turns.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
            .sorted { $0.start == $1.start ? $0.speakerID < $1.speakerID : $0.start < $1.start }
        var validTurns: [ConversationSpeakerTurn] = []
        for turn in sortedTurns {
            if let previous = validTurns.last, previous.speakerID == turn.speakerID, turn.start - previous.end <= 0.5,
               !sortedTurns.contains(where: { $0.speakerID != turn.speakerID && $0.start < turn.end && $0.end > previous.start }) {
                validTurns[validTurns.count - 1] = ConversationSpeakerTurn(speakerID: turn.speakerID,
                    start: previous.start, end: max(previous.end, turn.end))
            } else {
                validTurns.append(turn)
            }
        }
        let assigned = detectSpeakers ? speakers(for: words, turns: validTurns) : Array(repeating: nil, count: words.count)
        let laughStarts = wordsAfterLaughs(laughs, words: words)
        var names: [String: String] = [:]
        var segments: [ConversationSegment] = []
        var paragraphWords = 0
        for (index, (word, candidate)) in zip(words, assigned).enumerated() where !word.text.isEmpty {
            var speaker: String?
            if let candidate {
                if names[candidate] == nil { names[candidate] = String(names.count + 1) }
                speaker = names[candidate]
            }
            let start = word.start.isFinite ? max(0, word.start) : (segments.last?.end ?? 0)
            let end = word.end.isFinite ? max(start, word.end) : start
            let last = segments.last
            let newParagraph = last.map { last in
                last.speakerID != speaker || (startsWord(word, after: last.text) && ParagraphRule.breaks(
                    after: last.text, pause: start - last.end,
                    words: paragraphWords + ParagraphRule.wordCount(last.text), speakers: detectSpeakers))
            } ?? true
            // A period that comes late, after the pause, still belongs to the words before it.
            let followsOn = start - (last?.end ?? start) <= 1 || !hasLetters(word)
            if let last, !newParagraph, start >= last.start, followsOn, !laughStarts.contains(index) {
                segments[segments.count - 1].text += word.text
                segments[segments.count - 1].end = max(last.end, end)
            } else {
                paragraphWords = newParagraph ? 0 : paragraphWords + ParagraphRule.wordCount(last?.text ?? "")
                segments.append(ConversationSegment(id: segments.count, start: start, end: end, text: word.text, speakerID: speaker))
            }
        }
        return ConversationTranscript(segments: segments, speakerDetectionRequested: detectSpeakers,
                                      laughs: laughs.isEmpty ? nil : laughs)
    }

    /// A token without leading space continues its word. Scripts without spaces have no such mark, so any
    /// token that is not punctuation counts there.
    private static func startsWord(_ word: ConversationWord, after text: String) -> Bool {
        guard let first = word.text.first, let last = text.last else { return true }
        if first.isWhitespace || last.isWhitespace { return true }
        return ParagraphRule.endsSentence(text) && first.isLetter && !first.isCased
    }

    private static func hasLetters(_ word: ConversationWord) -> Bool {
        word.text.contains { $0.isLetter || $0.isNumber }
    }

    /// The gap between spans nearest `time`: 0 is before the first span, `spans.count` after the last.
    static func nearestGap(to time: TimeInterval, in spans: [(start: TimeInterval, end: TimeInterval)]) -> Int {
        var nearest = (gap: 0, distance: TimeInterval.infinity)
        for gap in 0...spans.count {
            let before = gap == 0 ? 0 : spans[gap - 1].end - time
            let after = gap == spans.count ? 0 : time - spans[gap].start
            let distance = max(before, after, 0)
            if distance < nearest.distance { nearest = (gap, distance) }
        }
        return nearest.gap
    }

    /// Indices of the tokens that start the word after each laugh.
    private static func wordsAfterLaughs(_ laughs: [ConversationLaugh], words: [ConversationWord]) -> Set<Int> {
        guard !laughs.isEmpty else { return [] }
        var starts: [Int] = []
        var spans: [(start: TimeInterval, end: TimeInterval)] = []
        var previous = ""
        for (index, word) in words.enumerated() where !word.text.isEmpty {
            if starts.isEmpty || startsWord(word, after: previous) {
                starts.append(index)
                spans.append((word.start, word.end))
            } else {
                spans[spans.count - 1].end = max(spans[spans.count - 1].end, word.end)
            }
            previous = word.text
        }
        return Set(laughs.map { nearestGap(to: $0.middle, in: spans) }.filter { $0 < starts.count }.map { starts[$0] })
    }

    /// Dictations longer than this get paragraphs; shorter ones stay one block of text.
    static let longDictation: TimeInterval = 120

    /// The paragraphs of a dictation, by the rules for a transcript without speakers.
    static func paragraphs(in words: [ConversationWord]) -> [String] {
        let transcript = align(words: words, turns: [], detectSpeakers: false)
        return transcript.paragraphBlocks.map(transcript.readingText).filter { !$0.isEmpty }
    }

    /// Gives each word the speaker whose turns overlap it most, or the nearest turn within 1 s.
    /// Measured on 16 AMI meetings, this labels 98% of words correctly against 73% for the old
    /// "one turn must cover the word" rule. In overlap the previous speaker keeps the word, and
    /// islands of one or two words under 0.6 s inside the same other speaker's flow are
    /// relabelled, which cuts label flips by a third. Sub-word tokens share their word's speaker.
    private static func speakers(for words: [ConversationWord], turns: [ConversationSpeakerTurn]) -> [String?] {
        var groups: [(indices: [Int], start: TimeInterval, end: TimeInterval)] = []
        for (index, word) in words.enumerated() where !word.text.isEmpty {
            guard (word.hasReliableTiming || word.allowsWholeRangeAssignment),
                  word.start.isFinite, word.end.isFinite, word.end > word.start else { continue }
            // A token without leading space continues its word; scripts without spaces fall back to ~1 s pieces.
            // Punctuation can come later than that; it joins its word without stretching the word's time.
            if let last = groups.last, let first = word.text.first, !first.isWhitespace, last.indices.last == index - 1,
               word.start - last.start <= 1 || !hasLetters(word) {
                groups[groups.count - 1] = (last.indices + [index], last.start,
                                            word.start - last.start <= 1 ? max(last.end, word.end) : last.end)
            } else {
                groups.append(([index], word.start, word.end))
            }
        }
        var labels: [String?] = []
        for group in groups {
            var overlap: [String: TimeInterval] = [:]
            for turn in turns {
                let shared = min(turn.end, group.end) - max(turn.start, group.start)
                if shared > 0 { overlap[turn.speakerID, default: 0] += shared }
            }
            let previous = labels.last { $0 != nil } ?? nil
            if overlap.count > 1, let previous, overlap[previous] != nil {
                labels.append(previous)
            } else if let best = overlap.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }) {
                labels.append(best.key)
            } else {
                let gaps: [(speaker: String, gap: TimeInterval)] = turns.map { turn in
                    (turn.speakerID, max(turn.start - group.end, group.start - turn.end, 0))
                }
                let nearest = gaps.filter { $0.gap <= 1 }
                    .min { $0.gap == $1.gap ? $0.speaker < $1.speaker : $0.gap < $1.gap }
                labels.append(nearest?.speaker)
            }
        }
        let labelled = labels.indices.filter { labels[$0] != nil }
        var position = 1
        while position < labelled.count {
            let island = labelled[position...].prefix { labels[$0] == labels[labelled[position]] }
            let after = position + island.count
            // A reply set off by pauses is a real turn, not a flip inside a phrase.
            if island.count <= 2, after < labelled.count, labels[labelled[position - 1]] == labels[labelled[after]],
               groups[island.last!].end - groups[island.first!].start < 0.6,
               groups[island.first!].start - groups[labelled[position - 1]].end < 0.5,
               groups[labelled[after]].start - groups[island.last!].end < 0.5 {
                for index in island { labels[index] = labels[labelled[position - 1]] }
            }
            position = after
        }
        moveChangesToSentenceEnds(&labels, texts: groups.map { group in group.indices.map { words[$0].text }.joined() })
        var result = [String?](repeating: nil, count: words.count)
        for (group, label) in zip(groups, labels) {
            for index in group.indices { result[index] = label }
        }
        return result
    }

    /// Speaker turns often start or end a word or two inside a sentence. One to three words cut off from a
    /// longer rest of their sentence join it. On AMI meetings this took speaker changes in the middle of a
    /// sentence from 1.6 to 0.7 per 100 words, and words with the right speaker from 98.3% to 98.1% (2026-12-21).
    private static func moveChangesToSentenceEnds(_ labels: inout [String?], texts: [String]) {
        let counts = texts.map { max(1, ParagraphRule.wordCount($0)) }
        func isShort(_ part: Range<Int>, beside rest: Range<Int>) -> Bool {
            let words = counts[part].reduce(0, +)
            return words <= 3 && words < counts[rest].reduce(0, +)
        }
        var start = 0
        for index in texts.indices where ParagraphRule.endsSentence(texts[index]) {
            let end = index + 1
            defer { start = end }
            if let change = (start..<end).first(where: { labels[$0] != labels[start] }),
               labels[start] != nil, let next = labels[change], isShort(start..<change, beside: change..<end) {
                for word in start..<change { labels[word] = next }
            }
            if let last = (start..<end).last(where: { labels[$0] != labels[index] }),
               labels[index] != nil, let previous = labels[last], isShort(last + 1..<end, beside: start..<last + 1) {
                for word in last + 1..<end { labels[word] = previous }
            }
        }
    }

    static func preservingText(_ text: String, words: [ConversationWord], start: TimeInterval, end: TimeInterval) -> [ConversationWord] {
        guard !text.isEmpty else { return [] }
        var cursor = text.startIndex
        var output: [ConversationWord] = []
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            guard let range = text.range(of: token, range: cursor..<text.endIndex) else { break }
            let gap = String(text[cursor..<range.lowerBound])
            let whitespaceOnly = gap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !whitespaceOnly {
                output.append(ConversationWord(text: gap, start: output.last?.end ?? start, end: word.start, hasReliableTiming: false))
            }
            output.append(ConversationWord(text: (whitespaceOnly ? gap : "") + String(text[range]), start: word.start, end: word.end,
                hasReliableTiming: word.hasReliableTiming, allowsWholeRangeAssignment: word.allowsWholeRangeAssignment))
            cursor = range.upperBound
        }
        if cursor < text.endIndex {
            output.append(ConversationWord(text: String(text[cursor...]), start: output.last?.end ?? start, end: end, hasReliableTiming: false))
        }
        return output
    }
}
