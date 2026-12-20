import AppKit
import SwiftUI

/// Asks before the spoken language moves to a Hindi model, or to English while its model is not on this
/// Mac. Switch downloads the model with progress and changes the language once it is ready; Cancel keeps
/// the previous language. Settings, the recorder, Transcribe audio and the model lists share it.
@MainActor
@Observable
final class LanguageSwitchPrompt {
    static let shared = LanguageSwitchPrompt()

    private(set) var language = ""
    private(set) var model: AIModel?
    private(set) var needsDownload = false
    private(set) var progress: Double?
    private(set) var error: String?
    @ObservationIgnored private var apply: () -> Void = {}
    /// The running download; `startedDownload` when this prompt started it rather than joined one.
    @ObservationIgnored private var downloadID: UUID?
    @ObservationIgnored private var startedDownload = false
    @ObservationIgnored private var window: NSWindow?

    /// Changes the language through `apply`, at once or after the person confirms.
    func pick(_ language: String, current: String? = nil, apply: @escaping () -> Void) {
        close()
        let defaults = UserDefaults.standard
        guard let model = ModelSelection.modelToConfirm(
            language: language,
            current: current ?? defaults.string(forKey: "transcriptionLanguage") ?? ModelSelection.defaultLanguage,
            selected: defaults.string(forKey: ModelSelection.defaultsKey) ?? ModelSelection.none,
            ready: { ModelStorage.transcriptionModelReady($0) })
        else { apply(); return }
        self.language = language
        self.model = model
        self.apply = apply
        needsDownload = !ModelStorage.transcriptionModelReady(model.variant)
        progress = nil
        error = nil
        let window = NSWindow(contentViewController: NSHostingController(rootView: LanguageSwitchView(prompt: self)))
        window.title = "Spoken language"
        window.styleMask = [.titled]
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func confirm() {
        guard let model, downloadID == nil else { return }
        guard needsDownload else { finish(); return }
        let id = UUID()
        downloadID = id
        startedDownload = ModelDownloadService.shared.isDownloading[model.variant] != true
        error = nil
        progress = 0
        Task {
            do {
                try await ModelDownloadService.shared.downloadAndWait(variant: model.variant) { value in
                    Task { @MainActor in if self.downloadID == id { self.progress = value } }
                }
                guard downloadID == id else { return }
                downloadID = nil
                finish()
            } catch {
                guard downloadID == id else { return }
                downloadID = nil
                progress = nil
                if !(error is CancellationError) { self.error = ModelDownloadService.message(for: error) }
            }
        }
    }

    /// Keeps the previous language and stops a download this prompt started.
    func cancel() { close() }

    private func finish() {
        let apply = apply
        close()
        apply()
        TranscriptionManager.shared.warmSelectedModel()
    }

    private func close() {
        if downloadID != nil, startedDownload, let model {
            ModelDownloadService.shared.cancelDownload(for: model.variant)
        }
        downloadID = nil
        apply = {}
        window?.close()
        window = nil
    }
}

struct LanguageSwitchView: View {
    let prompt: LanguageSwitchPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Switch to \(ModelSelection.languageName(for: prompt.language))?")
                .font(Typography.headlineMedium)
            if let model = prompt.model {
                VStack(alignment: .leading, spacing: 8) {
                    Text(prompt.needsDownload
                        ? "Yapper will use \(model.name), a \(model.size) download."
                        : "Yapper will use \(model.name), which is on this Mac.")
                        .font(Typography.bodySmall)
                    Text(ModelSelection.switchNote(for: model))
                        .font(Typography.bodySmall).foregroundStyle(Color.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let progress = prompt.progress {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress).tint(Color.accentPrimary)
                        .accessibilityLabel("Downloading \(prompt.model?.name ?? "model")")
                    Text("Downloading… \(Int(progress * 100))%. Yapper keeps your current language until it finishes.")
                        .font(Typography.caption).foregroundStyle(Color.textSecondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error = prompt.error {
                Text(error).font(Typography.bodySmall).foregroundStyle(Color.accentError)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: prompt.cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("languageSwitch.cancel")
                Button("Switch", action: prompt.confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(prompt.progress != nil)
                    .accessibilityIdentifier("languageSwitch.switch")
            }
        }
        .foregroundStyle(Color.textPrimary)
        .padding(24)
        .frame(width: 440)
    }
}
