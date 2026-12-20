using System.Text.Json;
using Yapper.Core;

var tests = new (string Name, Action Run)[]
{
    ("lossless alignment and overlap", () =>
    {
        var words = new[] { new SpeechWord("Hello", 0, .5), new SpeechWord(" there", .5, 1), new SpeechWord(" friend", 1, 1.5) };
        var transcript = Alignment.Align(words, [new("a", 0, 1.5), new("b", .6, .9)], true);
        Equal("Hello there friend", transcript.PlainText);
        // The overlapped word stays with the previous speaker instead of needing review.
        True(transcript.Segments.All(s => s.SpeakerId == "1"));
    }),
    ("speaker rule: more overlap, nearby words, short flips and sub-word tokens", () =>
    {
        SpeakerTurn[] ab = [new("a", 0, 1), new("b", 1, 2)];
        var boundary = Alignment.Align([new(" reply", .95, 1.15), new(" sure", 1.3, 1.6)], ab, true);
        Equal(1, boundary.Segments.Count);
        Equal("1", boundary.Segments[0].SpeakerId);
        SpeakerTurn[] one = [new("a", 1, 2)];
        Equal("1", Alignment.Align([new(" later", 2.6, 2.9)], one, true).Segments[0].SpeakerId);
        True(Alignment.Align([new(" far", 4, 4.3)], one, true).Segments[0].SpeakerId is null);
        var flips = Alignment.Align(
            [new(" we", .5, .9), new(" should", 1, 1.3), new(" go", 1.3, 1.7), new(" yes", 3.6, 3.9), new(" okay", 4.6, 5)],
            [new("a", 0, 1), new("b", 1, 1.3), new("a", 1.3, 3), new("b", 3.6, 3.9), new("a", 4.6, 6)], true);
        Equal("1,2,1", string.Join(",", flips.Segments.Select(s => s.SpeakerId)));
        Equal(" we should go", flips.Segments[0].Text);
        var tokens = Alignment.Align(
            [new(" Hello", .2, .6), new(" intern", .9, 1.15), new("ational", 1.2, 1.4), new(" friends", 1.6, 2), new(" today", 2.1, 2.5)],
            [new("a", 0, 1.2), new("b", 1.2, 3)], true);
        Equal(" Hello international| friends today", string.Join("|", tokens.Segments.Select(s => s.Text)));
        Equal("1,2", string.Join(",", tokens.Segments.Select(s => s.SpeakerId)));
    }),
    ("single speaker and reading continuity", () =>
    {
        var transcript = new Transcript { SpeakerDetectionRequested = true, Segments = [new(0, 0, 1, "Hello", "1"), new(1, 1, 1.2, " um"), new(2, 1.2, 2, " there", "1")] };
        Equal(1, transcript.FormattedText().Split("[00:").Length - 1);
        True(transcript.FormattedText().Contains("um†"));
        True(transcript.Segments[1].SpeakerId is null);
        var corrected = transcript.ConfirmSingleSpeaker();
        True(corrected.Segments.All(s => s.SpeakerId == "1"));
        Equal(transcript.PlainText, corrected.PlainText);
        Equal(transcript.FormattedText(), corrected.UndoSingleSpeaker().FormattedText());
    }),
    ("paragraph presentation preserves words and timestamps can return", () =>
    {
        var transcript = new Transcript { SpeakerDetectionRequested = true, Segments =
            [new(0, 0, 1, "Hello", "1"), new(1, 4, 5, " again", "1"), new(2, 7, 8, " Reply", "2")] };
        var paragraph = transcript.WithTimestamps(false);
        True(!paragraph.FormattedText().Contains("[00:"));
        True(paragraph.FormattedText().Contains("Speaker 1: Hello again"));
        Equal(transcript.PlainText, paragraph.PlainText);
        True(paragraph.WithTimestamps(true).FormattedText().Contains("[00:00:00]"));
        var legacy = JsonSerializer.Deserialize<Transcript>("{\"segments\":[],\"speakerDetectionRequested\":false}")!;
        True(legacy.ShowsTimestamps);
    }),
    ("rename edit merge and persisted undo", () =>
    {
        var transcript = new Transcript { SpeakerDetectionRequested = true, Segments = [new(0, 0, 1, "One", "1"), new(1, 2, 3, " two", "2")] };
        var named = transcript.Rename("1", "Alice");
        True(named.FormattedText().Contains("Alice:"));
        True(!transcript.FormattedText().Contains("Alice:"));
        var edited = named.ConfirmSingleSpeaker().Edit(0, "Corrected", "1");
        var reopened = JsonSerializer.Deserialize<Transcript>(JsonSerializer.Serialize(edited))!;
        var undone = reopened.UndoSingleSpeaker();
        Equal("Corrected", undone.Segments[0].Text);
        Equal("One", undone.Segments[0].OriginalText);
        Equal("2", undone.Segments[1].SpeakerId);
        True(undone.Merge("2", "1").Segments.All(s => s.SpeakerId == "1"));
    }),
    ("history updates do not duplicate statistics", () =>
    {
        WithLibrary(root =>
        {
            var store = new LibraryStore(root);
            var id = Guid.NewGuid();
            store.Add(new(id, DateTimeOffset.UtcNow, "Hello", 1, "fixture.wav", "test", new() { SpeakerDetectionRequested = true, Segments = [new(0, 0, 1, "Hello", "1")] }));
            store.UpdateConversation(id, t => t.Rename("1", "Alice"));
            var reopened = new LibraryStore(root);
            Equal(1, reopened.Data.Recordings.Count); Equal(1, reopened.Data.Usage.Count);
            True(reopened.Data.Recordings[0].DisplayText.Contains("Alice:"));
            reopened.Delete(id);
            Equal(0, reopened.Data.Recordings.Count); Equal(1, reopened.Data.Usage.Count);
        });
    }),
    ("legacy history without conversation", () =>
    {
        WithLibrary(root =>
        {
            File.WriteAllText(Path.Combine(root, "library.json"), "{\"Version\":1,\"Recordings\":[{\"Id\":\"" + Guid.NewGuid() + "\",\"Date\":\"2026-01-01T00:00:00Z\",\"Text\":\"Legacy\",\"Duration\":2,\"AudioPath\":\"a.wav\",\"Model\":\"test\"}]}");
            Equal("Legacy", new LibraryStore(root).Data.Recordings[0].DisplayText);
        });
    }),
    ("dictionary literal replacement and punctuation", () =>
    {
        Equal("me@example.com", DictationText.Process("my email.", [new("my email", "me@example.com")], true, false));
        Equal("$1\\folder", DictationText.Process("path", [new("path", "$1\\folder")], false, false));
        foreach (var text in new[] { "A full sentence.", "U.S.", "Wait...", "Really?" }) Equal(text, DictationText.Process(text, [], true, false));
        Equal("3.14", DictationText.Process("3.14.", [], true, false));
        Equal("Hello.", DictationText.Process("Hello.", [], false, false));
        Equal("This is a sentence. Another one\n\n• Apples\n• Bananas", DictationText.Process(
            "um this is a sentence. another one, new paragraph, bullet point apples bullet point bananas", [], false, true));
        Equal("Shopping list\n1. Milk\n2. Eggs\n3. Tea", DictationText.Process(
            "shopping list number one milk number two eggs number three tea", [], false, true));
        Equal("Keep this sentence. Corrected words", DictationText.Process(
            "Keep this sentence. wrong words, scratch that. corrected words", [], false, true));
        Equal("I like this, you know number one reason", DictationText.Process(
            "i like this, you know number one reason", [], false, true));
        Equal("me@example.com works on iPhone", DictationText.Process(
            "me@example.com works on iPhone", [], false, true));
    }),
    ("shared Mac and Windows cleanup contract", () =>
    {
        using var cases = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "dictation-cleanup.json")));
        foreach (var item in cases.RootElement.EnumerateArray())
        {
            var input = item.GetProperty("input").GetString()!;
            Equal(item.GetProperty("expected").GetString(), DictationText.Process(input, [], false, true));
            Equal(input.Replace("\r\n", "\n").Replace('\r', '\n'), DictationText.Process(input, [], false, false));
        }
    }),
    ("repetition collapse, at-sign and scratch-that aliases", () =>
    {
        Equal("The launch went well", DictationText.Process("the the launch went well", [], false, true));
        Equal("Can you tell me", DictationText.Process("can you can you tell me", [], false, true));
        Equal("It was a very very long wait", DictationText.Process("it was a very very long wait", [], false, true));
        Equal("I know that that is true", DictationText.Process("I know that that is true", [], false, true));
        Equal("Room 22 22 is down the hall", DictationText.Process("room 22 22 is down the hall", [], false, true));
        Equal("Email john@gmail.com", DictationText.Process("email john at the rate gmail.com", [], false, true));
        Equal("Reach me@example.com", DictationText.Process("reach me at sign example.com", [], false, true));
        Equal("", DictationText.Process("first idea, sorry, remove that", [], false, true));
        Equal("Keep this. Right words.", DictationText.Process("Keep this. Wrong words. Delete that. Right words.", [], false, true));
    }),
    ("preferred word learner accepts a small correction and rejects the rest", () =>
    {
        Equal("Jaimin", PreferredWordLearner.Learn("the meeting is with jamin tomorrow", "the meeting is with Jaimin tomorrow"));
        Equal("Jon Smyth", PreferredWordLearner.Learn("contact john smith please", "contact Jon Smyth please"));
        True(PreferredWordLearner.Learn("He has did it", "He has done it") is null); // grammar-only edit
        True(PreferredWordLearner.Learn("Hello there", "Hello there") is null); // no change
        True(PreferredWordLearner.Learn("I think we should go to the park", "Let us visit the museum instead") is null); // whole rewrite
        True(PreferredWordLearner.Learn("I like banana today", "I like xylophone today") is null); // too dissimilar
        True(PreferredWordLearner.Learn("see you tomorrow", "see you tomorrow afternoon") is null); // pure insertion
    }),
    ("cancellation keeps busy ownership and rejects stale finish", () =>
    {
        var gate = new JobGate(); var first = gate.Begin(); gate.Cancel();
        True(gate.IsBusy); True(!gate.CanCommit(first));
        Throws(() => gate.Begin()); gate.Finish(first); var second = gate.Begin(); gate.Finish(first);
        True(gate.IsBusy); True(gate.CanCommit(second)); gate.Finish(second); True(!gate.IsBusy);
    }),
    ("theme and automatic-check preferences survive old libraries", () =>
    {
        var preferences = JsonSerializer.Deserialize<Preferences>("{\"SelectedModel\":\"whisper-small\"}")!;
        Equal("System", preferences.Theme); True(preferences.AutoCheckUpdates); True(!preferences.IncludeTimestamps);
        Equal("en", preferences.Language);
        Equal("en", new Preferences().Language); Equal("parakeet-v3-2026-12", new Preferences().SelectedModel); True(new Preferences().AutoEdit);
        var explicitChoices = JsonSerializer.Deserialize<Preferences>("{\"Language\":\"auto\",\"AutoEdit\":false}")!;
        Equal("auto", explicitChoices.Language); True(!explicitChoices.AutoEdit);
        WithLibrary(root =>
        {
            var store = new LibraryStore(root);
            store.Save(store.Data with { Preferences = preferences with { Theme = "Dark", AutoCheckUpdates = false } });
            var reopened = new LibraryStore(root);
            Equal("Dark", reopened.Data.Preferences.Theme); True(!reopened.Data.Preferences.AutoCheckUpdates);
        });
    }),
    ("processing timing is optional and survives persistence", () =>
    {
        WithLibrary(root =>
        {
            var store = new LibraryStore(root);
            var oldId = Guid.NewGuid();
            store.Add(new(oldId, DateTimeOffset.UtcNow, "Legacy", 1, "old.wav", "test"));
            var timing = new ProcessingTiming(.1, .2, .3, .4, .5, .6);
            store.Add(new(Guid.NewGuid(), DateTimeOffset.UtcNow, "Measured", 1, "new.wav", "test", Timing: timing));
            var reopened = new LibraryStore(root);
            True(reopened.Data.Recordings.First(r => r.Id == oldId).Timing is null);
            Equal(timing, reopened.Data.Recordings.First().Timing);
            Equal(2, reopened.Data.Usage.Count);
        });
    }),
    ("updates select only verified newer Windows assets", () =>
    {
        ReleaseInfo Release(string version, bool prerelease = true)
        {
            var tag = "windows-v" + version; var name = "Yapper-" + version + "-win-x64-setup.exe";
            return new(tag, "notes", false, prerelease, [new(name, $"https://github.com/shishangia/yapper/releases/download/{tag}/{name}", 100, "sha256:" + new string('a', 64))]);
        }
        var newer = Release("0.1.0-preview.3");
        Equal("0.1.0-preview.3", UpdatePolicy.Select([Release("0.1.0-preview.1"), newer], "0.1.0-preview.2")!.Version);
        True(UpdatePolicy.Select([newer], "0.1.0") is null);
        True(UpdatePolicy.Select([newer with { Draft = true }], "0.1.0-preview.2") is null);
        True(UpdatePolicy.Select([newer with { Tag = "v1.0.3" }], "0.1.0-preview.2") is null);
        True(UpdatePolicy.Select([newer with { Assets = [newer.Assets[0] with { Digest = null }] }], "0.1.0-preview.2") is null);
        True(UpdatePolicy.Select([newer with { Assets = [newer.Assets[0] with { Url = "https://example.com/update.exe" }] }], "0.1.0-preview.2") is null);
        Equal("0.1.0", UpdatePolicy.Select([Release("0.1.0", false)], "0.1.0-preview.2")!.Version);
        var shared = newer with { Tag = "v1.1.1", Prerelease = false,
            Assets = [new("Yapper-1.1.1-win-x64-setup.exe", "https://github.com/shishangia/yapper/releases/download/v1.1.1/Yapper-1.1.1-win-x64-setup.exe", 100, "sha256:" + new string('b', 64))] };
        Equal("1.1.1", UpdatePolicy.Select([shared], "0.1.0-preview.2")!.Version);
        Equal("v1.1.1", UpdatePolicy.Select([shared], "0.1.0-preview.2")!.Tag);
        True(!UpdatePolicy.TrustedAsset("https://github.com.evil.test/shishangia/yapper/releases/download/a/b", "a", "b"));
    }),
    ("corrupt library is not overwritten", () =>
    {
        WithLibrary(root => { File.WriteAllText(Path.Combine(root, "library.json"), "{\"Preferences\":{\"LivePreview\":true,\"Language\":\"auto\"}}"); Equal("auto", new LibraryStore(root).Data.Preferences.Language); });
        WithLibrary(root => { var path = Path.Combine(root, "library.json"); File.WriteAllText(path, "broken"); Throws(() => new LibraryStore(root)); Equal("broken", File.ReadAllText(path)); });
    })
};
var failures = 0;
foreach (var (name, run) in tests)
{
    try { run(); Console.WriteLine("PASS " + name); }
    catch (Exception error) { failures++; Console.Error.WriteLine("FAIL " + name + ": " + error); }
}
Console.WriteLine($"{tests.Length - failures}/{tests.Length} checks passed");
return failures == 0 ? 0 : 1;
static void Equal<T>(T expected, T actual) { if (!EqualityComparer<T>.Default.Equals(expected, actual)) throw new Exception($"Expected {expected}, got {actual}"); }
static void True(bool condition) { if (!condition) throw new Exception("Assertion failed"); }
static void Throws(Action action) { try { action(); } catch { return; } throw new Exception("Expected exception"); }
static void WithLibrary(Action<string> test)
{
    var root = Path.Combine(Path.GetTempPath(), "Yapper-test-" + Guid.NewGuid()); Directory.CreateDirectory(root);
    try { test(root); } finally { Directory.Delete(root, true); }
}
