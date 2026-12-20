//
//  ModelSelection.swift
//  Yapper
//
//  Single source of truth for the user's selected transcription model.
//
//  The selection is stored once, in UserDefaults under `selectedModelVariant`, and
//  read via @AppStorage from every screen. Previously an unused `AppSettings.selectedModel`
//  enum shadowed this, and the @AppStorage default diverged between screens (the
//  dashboard defaulted to a concrete variant while others defaulted to empty), so
//  "no model selected" meant different things in different places.
//

import Foundation

enum ModelSelection {
    /// UserDefaults key backing the user's chosen model variant.
    static let defaultsKey = "selectedModelVariant"

    /// Value meaning "no model selected yet" — the single shared default.
    static let none = ""
    /// New installs dictate in English with the best English model; Hinglish is a choice in Settings.
    static let defaultLanguage = "en"
    static let hinglishLanguage = "hinglish"
    static let hindiEnglishLanguage = "hindi-english"
    /// Tara is 3.1 GB and needs a Mac with 16 GB of memory.
    static var tarasAvailable: Bool { DeviceCapability.current.ramGB >= 16 }

    /// The spoken language picks the model. Hinglish and Hindi with English are backed by their specialist
    /// models (Hindi alone uses Tara too). A language the selected model cannot handle goes to Parakeet Ultra
    /// for European languages and Whisper Turbo for the rest; automatic detection goes to Turbo.
    static func resolvedVariant(_ selected: String, language: String, tarasAvailable: Bool = tarasAvailable) -> String {
        if language == hinglishLanguage { return AIModel.hinglishVariant }
        if language == hindiEnglishLanguage { return tarasAvailable ? AIModel.taraVariant : AIModel.hinglishVariant }
        if language == "hi", tarasAvailable { return AIModel.taraVariant }
        guard let model = AIModel.availableModels.first(where: { $0.variant == selected }),
              !model.supports(language: language) else { return selected }
        let turbo = "openai_whisper-large-v3-v20240930_turbo"
        let fallbacks = language == "auto" ? [turbo] : [ParakeetCatalog.ultraVariant, turbo]
        return fallbacks.first { variant in
            AIModel.availableModels.first { $0.variant == variant }?.supports(language: language) == true
        } ?? selected
    }

    /// Existing explicit language choices remain untouched by registered defaults.
    static func registerDefaults(
        _ defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier,
        hinglishReady: () -> Bool = { ModelStorage.transcriptionModelReady(AIModel.hinglishVariant) }
    ) {
        if let domain {
            let earlierInstall = !(defaults.persistentDomain(forName: domain) ?? [:]).isEmpty
            keepLegacyDefaults(defaults, domain: domain)
            repairStrandedAuto(defaults, domain: domain, hinglishReady: hinglishReady)
            keepHinglishForEarlierInstalls(defaults, domain: domain, earlierInstall: earlierInstall)
        }
        defaults.register(defaults: [
            "transcriptionLanguage": defaultLanguage,
            defaultsKey: AIModel.recommendedModel().variant,
            "enableAutoEdit": true,
        ])
    }

    /// From 1.1.1 to 1.3.x installs defaulted to Hinglish without saving it. Those installs keep
    /// Hinglish rather than switching silently; only new installs start in English. Runs once, after
    /// the older migrations, so a saved Auto or explicit language is left alone.
    private static func keepHinglishForEarlierInstalls(_ defaults: UserDefaults, domain: String, earlierInstall: Bool) {
        let migratedKey = "didKeepHinglishDefault"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[migratedKey] == nil else { return }
        defaults.set(true, forKey: migratedKey)
        guard earlierInstall, stored["transcriptionLanguage"] == nil else { return }
        defaults.set(hinglishLanguage, forKey: "transcriptionLanguage")
    }

    /// Before 1.1.1, "auto" and Auto Edit off were unsaved @AppStorage fallbacks. Persist them
    /// once for installs that predate this check, so the new registered defaults only reach
    /// fresh installs. Reads the persistent domain because registered defaults are process-wide.
    private static func keepLegacyDefaults(_ defaults: UserDefaults, domain: String) {
        let migratedKey = "didKeepLegacyLanguageDefaults"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[migratedKey] == nil else { return }
        defaults.set(true, forKey: migratedKey)
        // Before Hinglish routing, a working install needed an explicit general model.
        // Onboarding/history alone also describe a fresh 1.1.1 Hinglish install, which
        // never saved a general model. Changing that profile to Auto leaves it unusable.
        // For ambiguous profiles without a usable saved choice, keep the new defaults;
        // registered defaults still cannot override an explicit language or Auto Edit value.
        guard let selected = stored[defaultsKey] as? String,
              !selected.isEmpty, selected != AIModel.hinglishVariant else { return }
        if stored["transcriptionLanguage"] == nil { defaults.set("auto", forKey: "transcriptionLanguage") }
        if stored["enableAutoEdit"] == nil { defaults.set(false, forKey: "enableAutoEdit") }
    }

    /// 1.1.2's first migration persisted "auto" for fresh 1.1.1 Hinglish installs, which never
    /// saved a general model, leaving dictation with "No model selected". Restore Hinglish once,
    /// only when its model is already downloaded and no general model was ever chosen.
    private static func repairStrandedAuto(_ defaults: UserDefaults, domain: String, hinglishReady: () -> Bool) {
        let repairedKey = "didRepairStrandedAutoLanguage"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[repairedKey] == nil else { return }
        defaults.set(true, forKey: repairedKey)
        guard stored["transcriptionLanguage"] as? String == "auto",
              (stored[defaultsKey] as? String ?? none).isEmpty, hinglishReady() else { return }
        defaults.set(hinglishLanguage, forKey: "transcriptionLanguage")
    }

    /// The one name for each spoken-language choice, shared by Settings,
    /// Transcribe audio and the recorder.
    static func languageName(for code: String) -> String {
        switch code {
        case "auto": return "Detect automatically"
        case hinglishLanguage: return "Hinglish (Latin script)"
        case hindiEnglishLanguage: return "Hindi and English"
        case "mixed": return "Hindi, Gujarati and English (experimental)"
        default: return GeneralSettingsTab.whisperLanguages.first { $0.code == code }?.name ?? code
        }
    }

    static func selectedVariant(
        _ defaults: UserDefaults = .standard, language: String? = nil
    ) -> String {
        let output = language ?? defaults.string(forKey: "transcriptionLanguage") ?? defaultLanguage
        return resolvedVariant(defaults.string(forKey: defaultsKey) ?? none, language: output)
    }

    static func displayedVariant(
        _ selected: String, language: String
    ) -> String {
        resolvedVariant(selected, language: language)
    }
}
