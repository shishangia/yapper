using System.IO;
using System.Net.Http;
using System.Security.Cryptography;
using SharpCompress.Common;
using SharpCompress.Readers;

namespace Yapper.Windows;

public sealed record ModelAsset(string File, string Url, string Sha256, long Size, bool Archive = false);
public sealed record SpeechModel(string Id, string Name, string Description, double Speed, double Accuracy, ModelAsset[] Assets, string[] Required, bool Hidden = false)
{
    public override string ToString() => Name;
}

public sealed class ModelStore
{
    private const string Whisper = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/";
    // A Hugging Face commit never changes. sherpa-onnx replaced its v3 release tarball in place on
    // 2026-12-14, which broke the pinned size and checksum of earlier Yapper downloads. That upload keeps
    // the encoder's depthwise and subsampling convolutions in float32 (sherpa-onnx #4510: 4.49% against
    // 5.41% English WER for the earlier int8 file). The int8 Ultra and v2 files predate that fix (#4179
    // measured int8 Ultra about two points worse than float32), so Windows stays on the fixed v3.
    private const string Parakeet = "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/47ae16ffe8296c615b38407145d645adf5f9e8c0/";
    /// English first; Hinglish last.
    public static readonly SpeechModel[] Catalog =
    [
        new("parakeet-v3-2026-12", "Parakeet TDT v3", "English default · fastest · 24 more European languages · 670 MB", 9.8, 9.3,
            [new("encoder.int8.onnx", Parakeet + "encoder.int8.onnx", "269c3819b33395c9a85b68afa6378d76cb52ccb2f38cb9e657285c23e0a1ebe8", 653312901),
             new("decoder.int8.onnx", Parakeet + "decoder.int8.onnx", "0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5", 11845274),
             new("joiner.int8.onnx", Parakeet + "joiner.int8.onnx", "cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98", 6355277),
             new("tokens.txt", Parakeet + "tokens.txt", "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d", 93939)],
            ["encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt"]),
        new("whisper-turbo", "Whisper Large v3 Turbo", "About 100 languages and auto-detect · 1.6 GB · needs more memory and time on CPU", 7, 8.8,
            [new("ggml-large-v3-turbo.bin", Whisper + "ggml-large-v3-turbo.bin", "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", 1624555275)], ["ggml-large-v3-turbo.bin"]),
        new("whisper-hinglish", "Whisper Hinglish Turbo", "Hindi and English · natural Latin script · 624 MB", 7.5, 8.8,
            [new("ggml-hindi2hinglish-apex-q5_1.bin",
                "https://huggingface.co/voquill/whisper-hindi2hinglish-apex-ggml/resolve/c088f27bb726fd6335eab0041787564045c1ef48/ggml-hindi2hinglish-apex-q5_1.bin",
                "be4392ef7d61721933868bbf7824a2c06f341f22238616067a2719ef62b79d1d", 624065675)],
            ["ggml-hindi2hinglish-apex-q5_1.bin"]),
        // Hidden from the model picker, but kept by id for the CI native smoke test.
        new("whisper-tiny", "Whisper Tiny", "Multilingual · 78 MB · quickest CPU option", 9.5, 6,
            [new("ggml-tiny.bin", Whisper + "ggml-tiny.bin", "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21", 77691713)], ["ggml-tiny.bin"], Hidden: true),
    ];
    public static readonly SpeechModel[] Visible = Catalog.Where(m => !m.Hidden).ToArray();
    /// Resolves a saved model id. Removed ids move to the closest kept model: the earlier Parakeet v3 file to
    /// the fixed one, and the full Whisper Large v3 (it dropped text on long dictations) to Parakeet for
    /// English, otherwise Turbo.
    public static SpeechModel Resolve(string id, string language = "") => Catalog.FirstOrDefault(m => m.Id == id && !m.Hidden)
        ?? Catalog.Single(m => m.Id == (id.Contains("parakeet") || (id == "whisper-large" && language == "en") ? "parakeet-v3-2026-12" : "whisper-turbo"));
    /// The spoken language picks the model: Hinglish uses its own model, and a language Parakeet cannot
    /// handle (Hindi, Gujarati, Chinese) uses Whisper Turbo.
    public static SpeechModel ForLanguage(SpeechModel selected, string language) => language == "hinglish"
        ? Catalog.Single(m => m.Id == "whisper-hinglish")
        : selected.Id.StartsWith("parakeet") && language is not ("auto" or "en") ? Catalog.Single(m => m.Id == "whisper-turbo") : selected;
    private const string Nemotron = "https://huggingface.co/onnx-community/Nemotron-3-Diarization-ONNX/resolve/353b6f8ad2cac3580e982d7fbdf0a010786b0406/onnx/";
    public static readonly ModelAsset NemotronGraph = new("model_quantized.onnx", Nemotron + "model_quantized.onnx",
        "fff7d18c7439c9fdc1c6c4dfec924cb42d3344264ca879780dfaf7ee886e6c1e", 364375);
    public static readonly ModelAsset NemotronWeights = new("model_quantized.onnx_data", Nemotron + "model_quantized.onnx_data",
        "002d7483e1c865c35c82220fdb378f185ff213c6d35922b38ae421c8ec72c338", 120479872);
    public string Root { get; }
    private static readonly HttpClient Client = new() { Timeout = Timeout.InfiniteTimeSpan };
    public ModelStore(string root) { Root = Path.Combine(root, "Models"); Directory.CreateDirectory(Root); }
    public string DirectoryFor(string id) => Path.Combine(Root, id);
    public string PathFor(SpeechModel model, string file) => Path.Combine(DirectoryFor(model.Id), file);
    public bool Ready(SpeechModel model) => model.Required.All(f => File.Exists(PathFor(model, f))) && File.Exists(Path.Combine(DirectoryFor(model.Id), ".complete"));
    public bool SpeakersReady => File.Exists(Path.Combine(DirectoryFor("speakers-nemotron"), NemotronGraph.File))
        && File.Exists(Path.Combine(DirectoryFor("speakers-nemotron"), NemotronWeights.File))
        && File.Exists(Path.Combine(DirectoryFor("speakers-nemotron"), ".complete"));

    /// Model folders on disk that no longer match any catalog id or the speaker model, e.g. left
    /// over from a model removed from the catalog. Returns their paths and total size in bytes.
    public (string[] Paths, long Bytes) FindUnused()
    {
        if (!Directory.Exists(Root)) return ([], 0);
        var known = Catalog.Select(m => m.Id).Append("speakers-nemotron").ToHashSet();
        var paths = Directory.EnumerateDirectories(Root)
            .Where(dir => !known.Contains(Path.GetFileName(dir)) && !Path.GetFileName(dir).StartsWith(".download-"))
            .ToArray();
        var bytes = paths.Sum(dir => Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories).Sum(f => new FileInfo(f).Length));
        return (paths, bytes);
    }
    public void DeleteUnused(string[] paths) { foreach (var path in paths) if (Directory.Exists(path)) Directory.Delete(path, true); }

    public async Task Download(SpeechModel model, bool speakers, IProgress<(string Stage, double Value)> progress, CancellationToken cancellation)
    {
        if (!Ready(model)) await DownloadSet(model.Id, model.Assets, model.Required, progress, cancellation);
        if (speakers && !SpeakersReady)
        {
            await DownloadSet("speakers-nemotron", [NemotronGraph, NemotronWeights],
                [NemotronGraph.File, NemotronWeights.File], progress, cancellation);
        }
    }

    private async Task DownloadSet(string id, ModelAsset[] assets, string[] required, IProgress<(string, double)> progress, CancellationToken cancellation)
    {
        var destination = DirectoryFor(id);
        var staging = Path.Combine(Root, ".download-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(staging);
        long finished = 0, all = assets.Sum(a => a.Size);
        try
        {
            foreach (var asset in assets)
            {
                var download = Path.Combine(staging, asset.File);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
                timeout.CancelAfter(TimeSpan.FromHours(2));
                using var request = new HttpRequestMessage(HttpMethod.Get, asset.Url);
                request.Headers.UserAgent.ParseAdd("Yapper-Windows/0.1");
                using var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
                response.EnsureSuccessStatusCode();
                await using var source = await response.Content.ReadAsStreamAsync(timeout.Token);
                await using (var output = new FileStream(download, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, true))
                {
                    var buffer = new byte[81920];
                    long total = 0;
                    int read;
                    while ((read = await source.ReadAsync(buffer, timeout.Token)) > 0)
                    {
                        total += read;
                        if (total > asset.Size) throw new InvalidDataException("Model download exceeded its expected size.");
                        await output.WriteAsync(buffer.AsMemory(0, read), timeout.Token);
                        progress.Report(("Downloading " + id, Math.Min(.95, (double)(finished + total) / all * .95)));
                    }
                    if (total != asset.Size) throw new InvalidDataException("Model download was incomplete.");
                    finished += total;
                }
                await using (var file = File.OpenRead(download))
                {
                    var hash = Convert.ToHexString(await SHA256.HashDataAsync(file, cancellation));
                    if (!hash.Equals(asset.Sha256, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Model checksum mismatch. Please retry.");
                }
                if (asset.Archive)
                {
                    progress.Report(("Extracting " + id, .96));
                    using var stream = File.OpenRead(download);
                    using var reader = ReaderFactory.OpenReader(stream);
                    long expanded = 0;
                    while (reader.MoveToNextEntry())
                    {
                        cancellation.ThrowIfCancellationRequested();
                        if (reader.Entry.IsDirectory) continue;
                        if (!string.IsNullOrEmpty(reader.Entry.LinkTarget)) throw new InvalidDataException("Links are not allowed in model archives.");
                        var name = Path.GetFileName((reader.Entry.Key ?? "").Replace('\\', '/'));
                        if (string.IsNullOrEmpty(name) || !required.Contains(name)) continue;
                        expanded += reader.Entry.Size;
                        if (expanded > 4L * 1024 * 1024 * 1024) throw new InvalidDataException("Model archive is too large.");
                        reader.WriteEntryToFile(Path.Combine(staging, name), new ExtractionOptions { Overwrite = false });
                    }
                }
            }
            if (!required.All(f => File.Exists(Path.Combine(staging, f)))) throw new InvalidDataException("Required model files were missing.");
            cancellation.ThrowIfCancellationRequested();
            await File.WriteAllTextAsync(Path.Combine(staging, ".complete"), string.Join('\n', assets.Select(a => a.Sha256)), cancellation);
            if (Directory.Exists(destination)) throw new IOException("The model folder already exists. Remove that model through Settings before retrying.");
            foreach (var asset in assets.Where(a => a.Archive)) File.Delete(Path.Combine(staging, asset.File));
            Directory.Move(staging, destination);
            progress.Report(("Model ready", 1));
        }
        finally { if (Directory.Exists(staging)) Directory.Delete(staging, true); }
    }
}
