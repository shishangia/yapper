import AVFoundation
import KeyboardShortcuts
import SwiftUI

struct SettingsView: View {
    @Binding var selectedTab: SettingsTab

    var body: some View {
        VStack(spacing: 0) {
            // Header with tabs
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings")
                    .font(Typography.displayLarge)
                    .foregroundStyle(Color.textPrimary)

                // Tab bar
                HStack(spacing: 0) {
                    ForEach(SettingsTab.allCases) { tab in
                        SettingsTabButton(
                            tab: tab,
                            isSelected: selectedTab == tab,
                            action: { selectedTab = tab }
                        )
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, PageLayout.padding)
            .padding(.top, PageLayout.padding)
            .padding(.bottom, 16)

            // Tab content
            switch selectedTab {
            case .general:
                GeneralSettingsTab()
            case .audio:
                AudioSettingsTab()
            case .permissions:
                PermissionsSettingsTab()
            case .models:
                AIModelsView()
            }
        }
        .background(Color.clear)
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case models = "Models"
    case audio = "Audio"
    case permissions = "Permissions"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .audio: return "mic"
        case .permissions: return "shield"
        case .models: return "cpu"
        }
    }
}

struct SettingsTabButton: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: tab.icon)
                    .font(.system(size: 13))
                Text(tab.rawValue)
                    .font(Typography.bodyMedium)
            }
            .foregroundStyle(isSelected ? Color.textPrimary : Color.textMuted)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isSelected ? Color.bgHover : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.tab.\(tab.rawValue.lowercased())")
    }
}

// MARK: - General Settings Tab

struct GeneralSettingsTab: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    @AppStorage("autoUpdate") private var autoUpdate = true
    @AppStorage("selectedHotkey") private var selectedHotkey: HotkeyOption = .fn
    @AppStorage("recordingMode") private var recordingMode: Int = 0  // 0: Hold to record, 1: Toggle
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon: Bool = true
    @AppStorage("alwaysShowRecorderPill") private var alwaysShowRecorderPill: Bool = false
    @AppStorage("transcriptionLanguage") private var transcriptionLanguage: String = ModelSelection.defaultLanguage
    @AppStorage("recentTranscriptionLanguages") private var recentLanguagesString: String = ""

    private var recentLanguageCodes: [String] {
        recentLanguagesString.split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    private var recentLanguages: [(code: String, name: String)] {
        recentLanguageCodes.compactMap { code in Self.whisperLanguages.first { $0.code == code } }
    }

    private func updateRecentLanguages(code: String) {
        guard Self.whisperLanguages.contains(where: { $0.code == code }) else { return }
        var recents = recentLanguageCodes.filter { $0 != code }
        recents.insert(code, at: 0)
        recentLanguagesString = recents.prefix(5).joined(separator: ",")
    }

    @StateObject private var updateService = UpdateService.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Appearance
                SettingsSection {
                    SettingsSectionHeader(icon: "paintpalette", title: "Appearance")

                    HStack(spacing: 20) {
                        ForEach(AppTheme.allCases) { theme in
                            RadioButton(
                                title: theme.rawValue,
                                isSelected: appTheme == theme,
                                action: { appTheme = theme }
                            )
                        }
                    }
                }

                // Shortcuts
                SettingsSection {
                    SettingsSectionHeader(icon: "command", title: "Shortcuts")

                    VStack(spacing: 16) {
                        HStack {
                            Text("Primary hotkey")
                                .font(Typography.bodyMedium)
                                .foregroundStyle(Color.textPrimary)
                            Spacer()
                            Picker("Primary hotkey", selection: $selectedHotkey) {
                                ForEach(HotkeyOption.allCases) { option in
                                    Text(option.displayName).tag(option)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Recording mode")
                                    .font(Typography.bodyMedium)
                                    .foregroundStyle(Color.textPrimary)
                                Spacer()
                                Picker("", selection: $recordingMode) {
                                    Text("Hold to record").tag(0)
                                    Text("Toggle").tag(1)
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 180)
                            }

                            Text(
                                recordingMode == 0
                                    ? "Hold the hotkey down to record, release when done."
                                    : "Press the hotkey to start recording, press again to stop."
                            )
                            .font(Typography.captionSmall)
                            .foregroundStyle(Color.textMuted)
                            .padding(.top, 2)
                        }

                    }
                }

                // Menu bar and recorder
                SettingsSection {
                    SettingsSectionHeader(icon: "menubar.rectangle", title: "Menu bar and recorder")

                    VStack(spacing: 16) {
                        HStack {
                            Text("Show menu bar icon")
                                .font(Typography.bodyMedium)
                                .foregroundStyle(Color.textPrimary)
                            Spacer()
                            Toggle("", isOn: $showMenuBarIcon)
                                .labelsHidden()
                                .accessibilityLabel("Show menu bar icon")
                                .toggleStyle(.switch)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Always show recorder pill")
                                    .font(Typography.bodyMedium)
                                    .foregroundStyle(Color.textPrimary)
                                Spacer()
                                Toggle("", isOn: $alwaysShowRecorderPill)
                                    .labelsHidden()
                                    .accessibilityLabel("Always show recorder pill")
                                    .toggleStyle(.switch)
                                    .onChange(of: alwaysShowRecorderPill) {
                                        NotificationCenter.default.post(
                                            name: .recorderIdleVisibilityChanged, object: nil)
                                    }
                            }

                            Text(
                                alwaysShowRecorderPill
                                    ? "The small floating recorder stays on screen even when you're not dictating."
                                    : "The floating recorder appears only while you're dictating and hides when idle."
                            )
                            .font(Typography.captionSmall)
                            .foregroundStyle(Color.textMuted)
                        }
                    }
                }

                DictationPerformanceSettings()
                CleanupSettings()

                // Spoken Language
                SettingsSection {
                    SettingsSectionHeader(
                        icon: "globe", title: "Spoken language",
                        subtitle: "Hint for the language you are speaking")

                    HStack {
                        Text("Speech language")
                            .font(Typography.bodyMedium)
                            .foregroundStyle(Color.textPrimary)
                        Spacer()
                        // Recent languages sit above the full list; each tag appears once.
                        Picker("Speech language", selection: Binding(get: { transcriptionLanguage }, set: { code in
                            LanguageSwitchPrompt.shared.pick(code) { transcriptionLanguage = code }
                        })) {
                            Text(ModelSelection.languageName(for: "en")).tag("en")
                            if ModelSelection.tarasAvailable {
                                Text(ModelSelection.languageName(for: ModelSelection.hindiEnglishLanguage))
                                    .tag(ModelSelection.hindiEnglishLanguage)
                            }
                            Text(ModelSelection.languageName(for: "hinglish")).tag("hinglish")
                            Text(ModelSelection.languageName(for: "auto")).tag("auto")
                            if !recentLanguages.filter({ $0.code != "en" }).isEmpty {
                                Divider()
                                ForEach(recentLanguages.filter { $0.code != "en" }, id: \.code) { Text($0.name).tag($0.code) }
                            }
                            Divider()
                            ForEach(Self.whisperLanguages.filter { $0.code != "en" && !recentLanguageCodes.contains($0.code) }, id: \.code) {
                                Text($0.name).tag($0.code)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                        .onChange(of: transcriptionLanguage) { updateRecentLanguages(code: transcriptionLanguage) }
                    }

                    Text("The language picks the model. English uses your English model in Settings > Models. Hindi and English writes Hindi in Devanagari and English in Latin script; Hinglish writes both in Latin script. Other languages switch to a model that supports them. Nothing is translated.")
                        .font(Typography.captionSmall)
                        .foregroundStyle(Color.textMuted)
                        .padding(.top, 4)

                    Text("If this does not match the language you actually speak, the result can be inaccurate or even come back in the wrong language. When unsure, choose Detect automatically.")
                        .font(Typography.captionSmall)
                        .foregroundStyle(Color.textMuted)
                        .padding(.top, 4)
                }

                // Updates
                SettingsSection {
                    SettingsSectionHeader(
                        icon: "arrow.down.circle", title: "Updates",
                        subtitle: "Yapper \(AppVersion.currentVersion)")

                    VStack(spacing: 16) {
                        HStack {
                            Text(AppEnvironment.updatesEnabled ? "Automatically check for updates" : "Local build: automatic updates disabled")
                                .font(Typography.bodyMedium)
                                .foregroundStyle(Color.textPrimary)
                            Spacer()
                            Toggle("", isOn: $autoUpdate)
                                .labelsHidden()
                                .accessibilityLabel("Automatically check for updates")
                                .toggleStyle(.switch)
                                .disabled(!AppEnvironment.updatesEnabled)
                        }

                        Button(action: {
                            Task {
                                await updateService.checkForUpdates()
                            }
                        }) {
                            HStack(spacing: 6) {
                                if updateService.isCheckingForUpdates {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                        .frame(width: 14, height: 14)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 12))
                                }
                                Text(
                                    updateService.isCheckingForUpdates
                                        ? "Checking…" : "Check for updates"
                                )
                                .font(Typography.labelMedium)
                            }
                            .foregroundStyle(Color.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color.bgHover)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(!AppEnvironment.updatesEnabled || updateService.isCheckingForUpdates)
                        if !updateService.checkStatus.isEmpty {
                            Text(updateService.checkStatus).font(Typography.bodySmall).foregroundStyle(Color.textSecondary)
                        }
                        if let update = updateService.availableUpdate {
                            Button("Download and install \(update.version)") { updateService.installUpdate(url: update.downloadURL) }
                                .buttonStyle(.stSecondary)
                                .disabled(updateService.isInstalling)
                        }
                        if let error = updateService.installError {
                            Text(error).font(Typography.bodySmall).foregroundStyle(Color.accentError)
                        }
                        if updateService.isInstalling {
                            Text(updateService.installStatus).font(Typography.bodySmall)
                            ProgressView(value: updateService.installProgress)
                        }
                    }
                }

            }
            .padding(PageLayout.padding)
        }
    }

    // All languages supported by Whisper, sorted alphabetically
    static let whisperLanguages: [(code: String, name: String)] = [
        ("af", "Afrikaans"), ("sq", "Albanian"), ("am", "Amharic"), ("ar", "Arabic"),
        ("hy", "Armenian"), ("as", "Assamese"), ("az", "Azerbaijani"), ("ba", "Bashkir"),
        ("eu", "Basque"), ("be", "Belarusian"), ("bn", "Bengali"), ("bs", "Bosnian"),
        ("br", "Breton"), ("bg", "Bulgarian"), ("yue", "Cantonese"), ("ca", "Catalan"),
        ("zh", "Chinese"), ("hr", "Croatian"), ("cs", "Czech"), ("da", "Danish"),
        ("nl", "Dutch"), ("en", "English"), ("et", "Estonian"), ("fo", "Faroese"),
        ("fi", "Finnish"), ("fr", "French"), ("gl", "Galician"), ("ka", "Georgian"),
        ("de", "German"), ("el", "Greek"), ("gu", "Gujarati"), ("ht", "Haitian Creole"),
        ("ha", "Hausa"), ("haw", "Hawaiian"), ("he", "Hebrew"), ("hi", "Hindi"),
        ("hu", "Hungarian"), ("is", "Icelandic"), ("id", "Indonesian"), ("it", "Italian"),
        ("ja", "Japanese"), ("jw", "Javanese"), ("kn", "Kannada"), ("kk", "Kazakh"),
        ("km", "Khmer"), ("ko", "Korean"), ("lo", "Lao"), ("la", "Latin"),
        ("lv", "Latvian"), ("ln", "Lingala"), ("lt", "Lithuanian"), ("lb", "Luxembourgish"),
        ("mk", "Macedonian"), ("mg", "Malagasy"), ("ms", "Malay"), ("ml", "Malayalam"),
        ("mt", "Maltese"), ("mi", "Maori"), ("mr", "Marathi"), ("mn", "Mongolian"),
        ("my", "Myanmar"), ("ne", "Nepali"), ("no", "Norwegian"), ("nn", "Nynorsk"),
        ("oc", "Occitan"), ("ps", "Pashto"), ("fa", "Persian"), ("pl", "Polish"),
        ("pt", "Portuguese"), ("pa", "Punjabi"), ("ro", "Romanian"), ("ru", "Russian"),
        ("sa", "Sanskrit"), ("sr", "Serbian"), ("sn", "Shona"), ("sd", "Sindhi"),
        ("si", "Sinhala"), ("sk", "Slovak"), ("sl", "Slovenian"), ("so", "Somali"),
        ("es", "Spanish"), ("su", "Sundanese"), ("sw", "Swahili"), ("sv", "Swedish"),
        ("tl", "Tagalog"), ("tg", "Tajik"), ("ta", "Tamil"), ("tt", "Tatar"),
        ("te", "Telugu"), ("th", "Thai"), ("bo", "Tibetan"), ("tr", "Turkish"),
        ("tk", "Turkmen"), ("uk", "Ukrainian"), ("ur", "Urdu"), ("uz", "Uzbek"),
        ("vi", "Vietnamese"), ("cy", "Welsh"), ("yi", "Yiddish"), ("yo", "Yoruba"),
    ]
}

// MARK: - Audio Settings Tab

struct AudioSettingsTab: View {
    @StateObject private var audioRecorder = AudioRecordingService.shared

    private var currentDeviceName: String? {
        audioRecorder.availableDevices.first { $0.uniqueID == audioRecorder.selectedDeviceId }?.localizedName
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                SettingsSection {
                    SettingsSectionHeader(icon: "mic", title: "Input device")

                    VStack(spacing: 12) {
                        if audioRecorder.availableDevices.isEmpty {
                            Text("No input devices found")
                                .font(Typography.bodyMedium)
                                .foregroundStyle(Color.textMuted)
                                .padding(.vertical, 20)
                        } else {
                            // Automatic follows the system input, except that an open MacBook
                            // keeps its built-in mic when AirPods would drop to call quality.
                            // Only the device in use is marked Active; Automatic names it instead.
                            Button { audioRecorder.useAutomaticInput() } label: {
                                DeviceRow(
                                    name: "Automatic (recommended)",
                                    subtitle: audioRecorder.isAutomaticSelection ? currentDeviceName.map { "Using \($0)" } : nil,
                                    isActive: false,
                                    isSelected: audioRecorder.isAutomaticSelection
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(audioRecorder.isAutomaticSelection ? .isSelected : [])
                            ForEach(audioRecorder.availableDevices, id: \.uniqueID) { device in
                                Button { audioRecorder.selectedDeviceId = device.uniqueID } label: {
                                    DeviceRow(
                                        name: device.localizedName,
                                        isActive: audioRecorder.selectedDeviceId == device.uniqueID,
                                        isSelected: !audioRecorder.isAutomaticSelection
                                            && audioRecorder.selectedDeviceId == device.uniqueID
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(!audioRecorder.isAutomaticSelection
                                    && audioRecorder.selectedDeviceId == device.uniqueID ? .isSelected : [])
                            }
                        }
                    }

                    Button(action: { audioRecorder.fetchAvailableDevices() }) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12))
                            Text("Refresh devices")
                                .font(Typography.labelMedium)
                        }
                        .foregroundStyle(Color.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.bgHover)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                }
            }
            .padding(PageLayout.padding)
        }
        .onAppear {
            audioRecorder.fetchAvailableDevices()
        }
    }
}

// MARK: - Permissions Settings Tab

struct PermissionsSettingsTab: View {
    @State private var micStatus: AVAuthorizationStatus = .notDetermined
    @State private var accessibilityStatus: Bool = false
    @State private var timer: Timer?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                SettingsSection {
                    SettingsSectionHeader(icon: "shield", title: "App permissions")

                    VStack(spacing: 10) {
                        SettingsPermissionItem(
                            icon: "mic.fill",
                            color: Color.textSecondary,
                            title: "Microphone access",
                            desc: "Record your voice for transcription",
                            isGranted: micStatus == .authorized,
                            action: { openSettings(for: "Privacy_Microphone") }
                        )

                        SettingsPermissionItem(
                            icon: "hand.raised.fill",
                            color: Color.textSecondary,
                            title: "Accessibility access",
                            desc: "Paste transcribed text directly",
                            isGranted: accessibilityStatus,
                            action: {
                                ClipboardService.shared.openAccessibilitySettings()
                            }
                        )
                        if !accessibilityStatus {
                            Text("Auto-paste is unavailable; transcripts stay on your clipboard. If Yapper already appears enabled in System Settings, remove that entry, add the current app from Applications, and enable it again. This can be needed after a signing-certificate change.")
                                .font(Typography.bodySmall)
                                .foregroundStyle(Color.textSecondary)
                                .accessibilityIdentifier("accessibilityRecovery")
                        }
                    }
                }
            }
            .padding(PageLayout.padding)
        }
        .onAppear {
            checkPermissions()
            startPolling()
        }
        .onDisappear {
            timer?.invalidate()
        }
    }

    private func startPolling() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            checkPermissions()
        }
    }

    private func checkPermissions() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        accessibilityStatus = AXIsProcessTrusted()
    }

    private func openSettings(for pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
        {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Supporting Components

struct SettingsSectionHeader: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(Color.textMuted)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Typography.labelLarge)
                    .foregroundStyle(Color.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(Typography.captionSmall)
                        .foregroundStyle(Color.textMuted)
                }
            }

            Spacer()
        }
        .padding(.bottom, 16)
    }
}

struct SettingsSection<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .themedCard(padding: 24)
    }
}

struct ToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(title)
                .font(Typography.bodyMedium)
                .foregroundStyle(Color.textPrimary)
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .accessibilityLabel(title)
                .toggleStyle(.switch)
        }
    }
}

struct RadioButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .strokeBorder(
                            isSelected ? Color.accentPrimary : Color.textMuted, lineWidth: 1.5
                        )
                        .frame(width: 18, height: 18)

                    if isSelected {
                        Circle()
                            .fill(Color.accentPrimary)
                            .frame(width: 10, height: 10)
                    }
                }

                Text(title)
                    .font(Typography.bodyMedium)
                    .foregroundStyle(Color.textPrimary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct SettingsPermissionItem: View {
    let icon: String
    let color: Color
    let title: String
    let desc: String
    let isGranted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .foregroundStyle(Color.textMuted)
                .font(.system(size: 16))
                .frame(width: 32, height: 32)
                .background(Color.bgHover)
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(Typography.bodyMedium)
                    .foregroundStyle(Color.textPrimary)
                Text(desc)
                    .font(Typography.captionSmall)
                    .foregroundStyle(Color.textMuted)
            }

            Spacer()

            if isGranted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.textSecondary)
                    .font(.system(size: 20))
            } else {
                Button("Enable") {
                    action()
                }
                .font(Typography.labelSmall)
                .foregroundStyle(Color.textPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.bgHover)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color.bgCard)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.border.opacity(0.5), lineWidth: 1)
        )
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case light = "Light"
    case dark = "Dark"
    case system = "System"

    var id: String { rawValue }
}
