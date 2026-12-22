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

    /// Runs the launch migrations. Returns the model to download now when an update changed the model
    /// dictation uses and it is not on this Mac, so the first dictation after the update works.
    static func migrateAtLaunch(
        _ defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier,
        hinglishReady: () -> Bool = { ModelStorage.transcriptionModelReady(AIModel.hinglishVariant) },
        modelReady: (String) -> Bool = { ModelStorage.transcriptionModelReady($0) }
    ) -> String? {
        // Registered first, so a removed model of an install without a saved language moves to the English default.
        let changed = registerDefaults(defaults, domain: domain, hinglishReady: hinglishReady)
        let migrated = AIModel.migrateRemovedSelection(defaults)
        let variant = selectedVariant(defaults)
        return (changed || migrated) && !variant.isEmpty && !modelReady(variant) ? variant : nil
    }

    /// Existing explicit language choices remain untouched by registered defaults. Returns true when
    /// an earlier install moved from its unsaved Hinglish default to English, or to the new English model.
    @discardableResult
    static func registerDefaults(
        _ defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier,
        hinglishReady: () -> Bool = { ModelStorage.transcriptionModelReady(AIModel.hinglishVariant) }
    ) -> Bool {
        var changed = false
        if let domain {
            let earlierInstall = !(defaults.persistentDomain(forName: domain) ?? [:]).isEmpty
            keepLegacyDefaults(defaults, domain: domain)
            repairStrandedAuto(defaults, domain: domain, hinglishReady: hinglishReady)
            changed = useEnglishForEarlierInstalls(defaults, domain: domain, earlierInstall: earlierInstall)
            changed = useNanoForAutomaticPicks(defaults, domain: domain, earlierInstall: earlierInstall) || changed
        }
        defaults.register(defaults: [
            "transcriptionLanguage": defaultLanguage,
            defaultsKey: AIModel.recommendedModel().variant,
            "enableAutoEdit": true,
        ])
        return changed
    }

    /// From 1.1.1 to 1.3.x installs defaulted to Hinglish without saving it. From 1.4.1 they dictate in
    /// English like new installs. 1.4.0 saved Hinglish for them instead (`didKeepHinglishDefault`), and
    /// that stays: nothing tells it apart from a person who chose Hinglish. An install that never saved a
    /// general model, or saved a Hindi one, gets the English default, so English never lands on
    /// "No model selected" or a Hindi model. Runs once, after the older migrations.
    private static func useEnglishForEarlierInstalls(_ defaults: UserDefaults, domain: String, earlierInstall: Bool) -> Bool {
        let migratedKey = "didUseEnglishDefault"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[migratedKey] == nil else { return false }
        defaults.set(true, forKey: migratedKey)
        guard earlierInstall, stored["didKeepHinglishDefault"] == nil, stored["transcriptionLanguage"] == nil else { return false }
        if let selected = stored[defaultsKey] as? String,
           selected.isEmpty || AIModel.availableModels.contains(where: { $0.variant == selected && $0.languageCode != nil }) {
            defaults.set(AIModel.recommendedModel().variant, forKey: defaultsKey)
        }
        return true
    }

    /// 1.4.0 and 1.4.1 made Parakeet TDT v2 the English default and saved it whenever they picked the
    /// model for someone (the 1.4.1 English move, the move off removed models). Earlier catalogs had no
    /// v2, so a saved v2 is one of those automatic picks or someone choosing the default again in those
    /// two versions; it moves to Cohere Transcribe 2.0 Nano once. A v2 chosen from 1.4.2 on stays, and so
    /// does v2 on an install with preferred words, which Nano ignores. An earlier install that never saved
    /// a model now gets Nano through the registered default.
    private static func useNanoForAutomaticPicks(_ defaults: UserDefaults, domain: String, earlierInstall: Bool) -> Bool {
        let migratedKey = "didUseNanoDefault"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[migratedKey] == nil else { return false }
        defaults.set(true, forKey: migratedKey)
        guard earlierInstall else { return false }
        switch stored[defaultsKey] as? String {
        case ParakeetCatalog.v2Variant?:
            guard DictationPreferences.words(defaults).isEmpty else { return false }
            defaults.set(CohereCatalog.nanoVariant, forKey: defaultsKey)
            return true
        case nil: return true
        default: return false
        }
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
    /// saved a general model, leaving dictation with "No model selected". Remove that "auto" once, only
    /// when the Hinglish model is downloaded and no general model was ever chosen: such an install never
    /// chose a language, so it gets the English default like the others.
    private static func repairStrandedAuto(_ defaults: UserDefaults, domain: String, hinglishReady: () -> Bool) {
        let repairedKey = "didRepairStrandedAutoLanguage"
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        guard stored[repairedKey] == nil else { return }
        defaults.set(true, forKey: repairedKey)
        guard stored["transcriptionLanguage"] as? String == "auto",
              (stored[defaultsKey] as? String ?? none).isEmpty, hinglishReady() else { return }
        defaults.removeObject(forKey: "transcriptionLanguage")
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

    /// The spoken language after someone picks a general model. A Hindi language would keep routing to
    /// its own model, so it becomes English rather than Detect automatically, which goes to Whisper Turbo.
    static func languageAfterChoosingGeneralModel(current: String) -> String {
        AIModel.availableModels.contains { $0.languageCode == current } ? defaultLanguage : current
    }

    /// The model to confirm before the spoken language changes, or nil to change it at once. A Hindi
    /// model (Hinglish or Tara) always asks unless it is already in use; English asks only while its
    /// model is not on this Mac. Other languages change at once.
    static func modelToConfirm(
        language: String, current: String, selected: String,
        ready: (String) -> Bool, tarasAvailable: Bool = tarasAvailable
    ) -> AIModel? {
        let variant = resolvedVariant(selected, language: language, tarasAvailable: tarasAvailable)
        guard language != current, let model = AIModel.availableModels.first(where: { $0.variant == variant }) else { return nil }
        if model.languageCode != nil {
            let inUse = variant == resolvedVariant(selected, language: current, tarasAvailable: tarasAvailable)
            return inUse && ready(variant) ? nil : model
        }
        return language == "en" && !ready(variant) ? model : nil
    }

    /// What the confirmed model writes and what it costs, in one line.
    static func switchNote(for model: AIModel, tarasAvailable: Bool = tarasAvailable) -> String {
        if model.isTara {
            return "Tara writes Hindi in Devanagari and English in Latin script, without punctuation. It makes fewer mistakes than Hinglish on mixed speech but is about 7 times slower."
        }
        if model.isHinglish {
            return "It writes Hindi and English in Latin script, the way you would type them. For English alone, English is much faster."
                + (tarasAvailable ? " Hindi and English (Tara) makes fewer mistakes on mixed speech but is about 7 times slower." : "")
        }
        return model.details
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
