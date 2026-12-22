using System.Text;

namespace Yapper.Core;

public sealed record TranscriptSegment(int Id, double Start, double End, string Text, string? SpeakerId = null, string? OriginalText = null);
public sealed record SpeechWord(string Text, double Start, double End, bool Reliable = true);
public sealed record SpeakerTurn(string SpeakerId, double Start, double End);
public sealed record SpeakerSnapshot(string?[] SpeakerIds, Dictionary<string, string> Names, bool DetectionRequested);

public sealed record Transcript
{
    public List<TranscriptSegment> Segments { get; init; } = [];
    public Dictionary<string, string> SpeakerNames { get; init; } = [];
    public bool SpeakerDetectionRequested { get; init; }
    public string? Warning { get; init; }
    public SpeakerSnapshot? SingleSpeakerUndo { get; init; }
    public bool? TimestampsVisible { get; init; }
    [System.Text.Json.Serialization.JsonIgnore]
    public bool ShowsTimestamps => TimestampsVisible ?? true;
    public string PlainText => string.Concat(Segments.Select(s => s.Text));
    public string SpeakerName(string? id) => id is null ? "Needs review" : SpeakerNames.GetValueOrDefault(id, "Speaker " + id);
    public IEnumerable<string> SpeakerIds => Segments.Select(s => s.SpeakerId).OfType<string>().Concat(SpeakerNames.Keys).Distinct();

    public string FormattedText()
    {
        // Each passage is a segment, or a run of segments without a speaker, with the speaker it is read under.
        var passages = new List<(string? Speaker, double Start, double End, string Text, string Marked)>();
        var uncertain = false;
        for (var i = 0; i < Segments.Count; i++)
        {
            var first = Segments[i];
            var end = first.End;
            var text = first.Text;
            var marked = text;
            var speaker = SpeakerDetectionRequested ? first.SpeakerId : null;
            if (SpeakerDetectionRequested && speaker is null)
            {
                while (i + 1 < Segments.Count && Segments[i + 1].SpeakerId is null && Segments[i + 1].Start - end <= 1)
                {
                    var next = Segments[++i];
                    text += next.Text;
                    end = next.End;
                }
                uncertain = true;
                var shortRun = end - first.Start <= 2 && text.Length <= 48 && ParagraphRule.WordCount(text) <= 4;
                if (shortRun && passages.Count > 0 && passages[^1].Speaker is not null && first.Start - passages[^1].End <= 1)
                    speaker = passages[^1].Speaker;
                else if (shortRun && i + 1 < Segments.Count && Segments[i + 1].Start - end <= 1)
                    speaker = Segments[i + 1].SpeakerId;
                var trailing = text.Length - text.TrimEnd().Length;
                marked = text.TrimEnd() + "†" + (trailing > 0 ? text[^trailing..] : "");
            }
            passages.Add((speaker, first.Start, end, text, marked));
        }
        var blocks = new List<(string? Speaker, double Start, bool SameTurn, StringBuilder Text)>();
        var words = 0;
        for (var i = 0; i < passages.Count; i++)
        {
            var passage = passages[i];
            var sameTurn = i > 0 && passages[i - 1].Speaker == passage.Speaker;
            var pause = i > 0 ? passage.Start - passages[i - 1].End : 0;
            if (sameTurn && (ShowsTimestamps ? pause <= 1
                : !ParagraphRule.Breaks(passages[i - 1].Text, pause, words, SpeakerDetectionRequested)))
                blocks[^1].Text.Append(passage.Marked);
            else
            {
                words = 0;
                blocks.Add((passage.Speaker, passage.Start, sameTurn, new StringBuilder(passage.Marked)));
            }
            words += ParagraphRule.WordCount(passage.Text);
        }
        var separator = ShowsTimestamps ? Environment.NewLine : Environment.NewLine + Environment.NewLine;
        // In paragraphs the speaker's name stands once, at the start of the turn.
        var result = string.Join(separator, blocks.Select(b => ShowsTimestamps
            ? $"[{TimeSpan.FromSeconds(Math.Max(0, b.Start)):hh\\:mm\\:ss}]{(SpeakerDetectionRequested ? " " + SpeakerName(b.Speaker) + ":" : "")} {b.Text.ToString().Trim()}"
            : $"{(SpeakerDetectionRequested && !b.SameTurn ? SpeakerName(b.Speaker) + ": " : "")}{b.Text.ToString().Trim()}"));
        return uncertain ? result + "\n\n† Speaker attribution needs review for the marked words." : result;
    }

    public Transcript WithTimestamps(bool visible) => this with { TimestampsVisible = visible };

    public Transcript Rename(string id, string name)
    {
        if (!SpeakerIds.Contains(id)) throw new ArgumentException("Speaker not found.");
        var names = new Dictionary<string, string>(SpeakerNames) { [id] = name.Trim() };
        if (names[id].Length == 0) names.Remove(id);
        return this with { SpeakerNames = names, SingleSpeakerUndo = null };
    }

    public Transcript Edit(int id, string text, string? speakerId)
    {
        var index = Segments.FindIndex(s => s.Id == id);
        if (index < 0) throw new ArgumentException("Passage not found.");
        var old = Segments[index];
        if (speakerId is not null && !SpeakerIds.Contains(speakerId)) throw new ArgumentException("Speaker not found.");
        var segments = Segments.ToList();
        segments[index] = old with { Text = text, SpeakerId = speakerId, OriginalText = old.OriginalText ?? old.Text };
        return this with { Segments = segments, SingleSpeakerUndo = old.SpeakerId == speakerId ? SingleSpeakerUndo : null };
    }

    public Transcript Merge(string from, string into)
    {
        if (from == into || !SpeakerIds.Contains(from) || !SpeakerIds.Contains(into)) throw new ArgumentException("Choose two different speakers.");
        var names = new Dictionary<string, string>(SpeakerNames);
        names.Remove(from);
        return this with { Segments = Segments.Select(s => s.SpeakerId == from ? s with { SpeakerId = into } : s).ToList(), SpeakerNames = names, SingleSpeakerUndo = null };
    }

    public Transcript AddSpeaker(string name)
    {
        var id = 1;
        while (SpeakerIds.Contains(id.ToString())) id++;
        var names = new Dictionary<string, string>(SpeakerNames) { [id.ToString()] = name.Trim().Length == 0 ? "Speaker " + id : name.Trim() };
        return this with { SpeakerNames = names, SingleSpeakerUndo = null };
    }

    public Transcript ConfirmSingleSpeaker()
    {
        if (SingleSpeakerUndo is not null) return this;
        var id = SpeakerIds.FirstOrDefault() ?? "1";
        return this with
        {
            SingleSpeakerUndo = new(Segments.Select(s => s.SpeakerId).ToArray(), new(SpeakerNames), SpeakerDetectionRequested),
            SpeakerDetectionRequested = true,
            Segments = Segments.Select(s => s with { SpeakerId = id }).ToList(),
            SpeakerNames = new() { [id] = SpeakerName(id) }
        };
    }

    public Transcript UndoSingleSpeaker()
    {
        var snapshot = SingleSpeakerUndo ?? throw new InvalidOperationException("No correction to undo.");
        if (snapshot.SpeakerIds.Length != Segments.Count) throw new InvalidOperationException("Passages changed.");
        return this with { Segments = Segments.Select((s, i) => s with { SpeakerId = snapshot.SpeakerIds[i] }).ToList(), SpeakerNames = new(snapshot.Names), SpeakerDetectionRequested = snapshot.DetectionRequested, SingleSpeakerUndo = null };
    }
}

/// Where a new paragraph starts, by the Mac rules (ParagraphRule in ConversationTranscript.swift). With speakers
/// the turns already divide the text, so only a long pause or a long turn does.
public static class ParagraphRule
{
    /// Dictations longer than this many seconds get paragraphs; shorter ones stay one block of text.
    public const double LongDictation = 120;

    public static bool Breaks(string after, double pause, int words, bool speakers) =>
        EndsSentence(after) ? pause >= (speakers ? 2 : .8) || words >= 60 : !speakers && pause >= 2;

    public static bool EndsSentence(string text)
    {
        var end = text.AsSpan().TrimEnd().TrimEnd("\"'”’)]");
        return end.Length > 0 && ".?!।。？！".Contains(end[^1]);
    }

    public static int WordCount(string text) => text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
}

public static class Alignment
{
    /// Segments split at speaker changes, pauses over 1 s and paragraph starts, so the saved segment times are
    /// enough to show paragraphs.
    public static Transcript Align(IReadOnlyList<SpeechWord> words, IReadOnlyList<SpeakerTurn> turns, bool detect, bool single = false)
    {
        var assigned = detect && !single
            ? Speakers(words, turns.Where(t => double.IsFinite(t.Start) && double.IsFinite(t.End) && t.End > t.Start).ToList())
            : new string?[words.Count];
        var names = new Dictionary<string, string>();
        var segments = new List<TranscriptSegment>();
        var paragraphWords = 0;
        for (var index = 0; index < words.Count; index++)
        {
            var word = words[index];
            if (word.Text.Length == 0) continue;
            var start = double.IsFinite(word.Start) ? Math.Max(0, word.Start) : segments.LastOrDefault()?.End ?? 0;
            var end = double.IsFinite(word.End) ? Math.Max(start, word.End) : start;
            string? speaker = single && detect ? "1" : null;
            if (assigned[index] is { } candidate && !names.TryGetValue(candidate, out speaker))
                names[candidate] = speaker = (names.Count + 1).ToString();
            var last = segments.LastOrDefault();
            var newParagraph = last is null || last.SpeakerId != speaker || (StartsWord(word.Text, last.Text)
                && (ParagraphRule.EndsSentence(last.Text) || start - last.End >= 2)
                && ParagraphRule.Breaks(last.Text, start - last.End, paragraphWords + ParagraphRule.WordCount(last.Text), detect));
            // A period that comes late, after the pause, still belongs to the words before it.
            if (last is not null && !newParagraph && start >= last.Start && (start - last.End <= 1 || !HasLetters(word)))
                segments[^1] = last with { Text = last.Text + word.Text, End = Math.Max(end, last.End) };
            else
            {
                paragraphWords = newParagraph ? 0 : paragraphWords + ParagraphRule.WordCount(last!.Text);
                segments.Add(new(segments.Count, start, end, word.Text, speaker));
            }
        }
        return new() { Segments = segments, SpeakerDetectionRequested = detect };
    }

    /// A token without leading space continues its word. Scripts without spaces have no such mark, so any
    /// letter after a sentence end counts there.
    private static bool StartsWord(string token, string after) => char.IsWhiteSpace(token[0]) || char.IsWhiteSpace(after[^1])
        || (ParagraphRule.EndsSentence(after) && char.IsLetter(token[0]) && !char.IsUpper(token[0]) && !char.IsLower(token[0]));

    private static bool HasLetters(SpeechWord word) => word.Text.Any(char.IsLetterOrDigit);

    /// The Mac rule (ConversationAlignment.speakers): the speaker whose turns overlap a word most, else the
    /// nearest turn within 1 s. In overlap the previous speaker keeps the word, and one or two words under
    /// 0.6 s inside the other speaker's flow are relabelled. Sub-word tokens share their word's speaker.
    private static string?[] Speakers(IReadOnlyList<SpeechWord> words, List<SpeakerTurn> turns)
    {
        var groups = new List<(List<int> Indices, double Start, double End)>();
        for (var i = 0; i < words.Count; i++)
        {
            var word = words[i];
            if (word.Text.Length == 0 || !word.Reliable || !double.IsFinite(word.Start) || !double.IsFinite(word.End) || word.End <= word.Start) continue;
            // A token without leading space continues its word; scripts without spaces fall back to ~1 s pieces.
            // Punctuation can come later than that; it joins its word without stretching the word's time.
            if (groups.Count > 0 && !char.IsWhiteSpace(word.Text[0]) && groups[^1].Indices[^1] == i - 1
                && (word.Start - groups[^1].Start <= 1 || !HasLetters(word)))
            {
                var last = groups[^1];
                last.Indices.Add(i);
                groups[^1] = (last.Indices, last.Start, word.Start - last.Start <= 1 ? Math.Max(last.End, word.End) : last.End);
            }
            else groups.Add(([i], word.Start, word.End));
        }
        var labels = new List<string?>();
        foreach (var group in groups)
        {
            var overlap = new Dictionary<string, double>();
            foreach (var turn in turns)
            {
                var shared = Math.Min(turn.End, group.End) - Math.Max(turn.Start, group.Start);
                if (shared > 0) overlap[turn.SpeakerId] = overlap.GetValueOrDefault(turn.SpeakerId) + shared;
            }
            var previous = labels.LastOrDefault(l => l is not null);
            if (overlap.Count > 1 && previous is not null && overlap.ContainsKey(previous)) labels.Add(previous);
            else if (overlap.Count > 0) labels.Add(overlap.OrderByDescending(p => p.Value).ThenBy(p => p.Key, StringComparer.Ordinal).First().Key);
            else labels.Add(turns.Select(t => (t.SpeakerId, Gap: Math.Max(Math.Max(t.Start - group.End, group.Start - t.End), 0)))
                .Where(t => t.Gap <= 1).OrderBy(t => t.Gap).ThenBy(t => t.SpeakerId, StringComparer.Ordinal)
                .Select(t => t.SpeakerId).FirstOrDefault());
        }
        var labelled = Enumerable.Range(0, labels.Count).Where(i => labels[i] is not null).ToList();
        for (var position = 1; position < labelled.Count;)
        {
            var count = labelled.Skip(position).TakeWhile(i => labels[i] == labels[labelled[position]]).Count();
            var after = position + count;
            var (first, last) = (groups[labelled[position]], groups[labelled[after - 1]]);
            // A reply set off by pauses is a real turn, not a flip inside a phrase.
            if (count <= 2 && after < labelled.Count && labels[labelled[position - 1]] == labels[labelled[after]]
                && last.End - first.Start < .6 && first.Start - groups[labelled[position - 1]].End < .5
                && groups[labelled[after]].Start - last.End < .5)
                for (var k = position; k < after; k++) labels[labelled[k]] = labels[labelled[position - 1]];
            position = after;
        }
        MoveChangesToSentenceEnds(labels, groups.Select(g => string.Concat(g.Indices.Select(i => words[i].Text))).ToList());
        var result = new string?[words.Count];
        for (var g = 0; g < groups.Count; g++) foreach (var i in groups[g].Indices) result[i] = labels[g];
        return result;
    }

    /// Speaker turns often start or end a word or two inside a sentence. One to three words cut off from a longer
    /// rest of their sentence join it, as on the Mac.
    private static void MoveChangesToSentenceEnds(List<string?> labels, List<string> texts)
    {
        var counts = texts.Select(t => Math.Max(1, ParagraphRule.WordCount(t))).ToList();
        bool Short(int from, int to, int restFrom, int restTo)
        {
            var words = counts[from..to].Sum();
            return words <= 3 && words < counts[restFrom..restTo].Sum();
        }
        var start = 0;
        for (var index = 0; index < texts.Count; index++)
        {
            if (!ParagraphRule.EndsSentence(texts[index])) continue;
            var end = index + 1;
            var change = labels.FindIndex(start, end - start, l => l != labels[start]);
            if (change >= 0 && labels[start] is not null && labels[change] is { } next && Short(start, change, change, end))
                for (var word = start; word < change; word++) labels[word] = next;
            var last = labels.FindLastIndex(index, end - start, l => l != labels[index]);
            if (last >= 0 && labels[index] is not null && labels[last] is { } previous && Short(last + 1, end, start, last + 1))
                for (var word = last + 1; word < end; word++) labels[word] = previous;
            start = end;
        }
    }
}
