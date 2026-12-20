import FluidAudio
import SwiftUI

struct AIModel: Identifiable, Equatable {
    static let hinglishVariant = "oriserve_whisper-hindi2hinglish-apex"
    static let taraVariant = "trelis_whisper-hinglish-tara"

    var id: String { variant }
    let name: String
    let variant: String
    let details: String
    let size: String
    // Relative bars for Settings > Models, not measured performance.
    let speed: Double
    let accuracy: Double
    let expectedSizeBytes: Int64  // Minimum expected size in bytes for validation
    let minimumRAMGB: Int  // Minimum device RAM in GB for reliable loading
    /// Which backend runs this model. Defaults to `.whisper` so existing
    /// catalog entries and call sites are unaffected. (Declared `var` so it is
    /// part of the synthesized memberwise initializer with a default.)
    var engine: TranscriptionEngineKind = .whisper
    /// Explicit English-only flag for engines that don't encode it in the
    /// variant name (e.g. Parakeet). When nil, falls back to the Whisper
    /// `.en` suffix convention.
    var englishOnlyOverride: Bool? = nil
    /// Specialist models are shown in the catalog but are not suggested as a
    /// general-purpose default for languages they were not trained on.
    var isSpecialized: Bool = false
    var downloadRepository: String? = nil
    var downloadRevision: String? = nil
    var downloadFolder: String? = nil

    var languageSupportLabel: String {
        if isHinglish { return "Hindi + English · Latin script" }
        if isTara { return "Hindi + English · Devanagari and Latin" }
        if isEnglishOnly { return "English-only" }
        switch engine {
        case .parakeet: return "English + 24 European languages"
        case .cohere: return "English + 13 languages"
        case .whisper: return "Multilingual"
        }
    }

    var isHinglish: Bool { variant == Self.hinglishVariant }
    var isTara: Bool { variant == Self.taraVariant }

    /// The spoken-language choice that a specialist model serves; choosing the model sets it.
    var languageCode: String? {
        if isHinglish { return ModelSelection.hinglishLanguage }
        if isTara { return ModelSelection.hindiEnglishLanguage }
        return nil
    }

    var isEnglishOnly: Bool {
        englishOnlyOverride ?? variant.hasSuffix(".en")
    }

    /// Whisper takes preferred words as a prompt and Parakeet checks them against the audio. Tara skips
    /// the prompt: on its full Large v3 decoder the prompt dropped text in long dictations.
    var usesPreferredWords: Bool { engine != .cohere && !isTara }

    private static let parakeetLanguages: Set<String> = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu",
        "it", "lv", "lt", "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk"]

    func supports(language: String) -> Bool {
        if isHinglish { return ["auto", "en", "hi", "hinglish", "mr", "mixed"].contains(language) }
        if isTara { return [ModelSelection.hindiEnglishLanguage, "hi"].contains(language) }
        if isEnglishOnly { return language == "en" }
        if language == "auto" { return true }
        switch engine {
        case .parakeet: return Self.parakeetLanguages.contains(language)
        case .cohere: return CohereCatalog.languages.contains(language)
        case .whisper: return language == "mixed" || GeneralSettingsTab.whisperLanguages.contains { $0.code == language }
        }
    }

    /// English models first, Hindi-English last.
    static let availableModels: [AIModel] = [
        // Yapper uses Nano for English only: its language detection and other languages are untested here.
        AIModel(
            name: "Cohere Transcribe 2.0 Nano",
            variant: CohereCatalog.nanoVariant,
            details: "The default for English: accurate and small. It cannot use your preferred words.",
            size: "0.6 GB",
            speed: 8.5,
            accuracy: 9.7,
            expectedSizeBytes: 450_000_000,
            minimumRAMGB: 4,
            engine: .cohere,
            englishOnlyOverride: true
        ),
        AIModel(
            name: "Parakeet TDT v2",
            variant: ParakeetCatalog.v2Variant,
            details: "The fastest, and it learns your preferred words. English only.",
            size: "0.6 GB",
            speed: 9.9,
            accuracy: 9.5,
            expectedSizeBytes: 460_000_000,
            minimumRAMGB: 4,
            engine: .parakeet,
            englishOnlyOverride: true
        ),
        AIModel(
            name: "Cohere Transcribe 2.0",
            variant: CohereCatalog.variant,
            details: "The most accurate English on benchmarks, plus 13 more languages. It cannot use your preferred words.",
            size: "4.3 GB",
            speed: 7.5,
            accuracy: 9.8,
            expectedSizeBytes: 4_000_000_000,
            minimumRAMGB: 16,
            engine: .cohere
        ),
        AIModel(
            name: "Parakeet Ultra",
            variant: ParakeetCatalog.ultraVariant,
            details: "For 24 European languages besides English, and fast. It learns your preferred words in English.",
            size: "0.7 GB",
            speed: 9.8,
            accuracy: 9.3,
            expectedSizeBytes: 600_000_000,
            minimumRAMGB: 4,
            engine: .parakeet
        ),
        AIModel(
            name: "Whisper Large v3 Turbo",
            variant: "openai_whisper-large-v3-v20240930_turbo",
            details: "For other languages and automatic language detection, about 100 in all.",
            size: "1.6 GB",
            speed: 7.0,
            accuracy: 9.2,
            expectedSizeBytes: 1_500_000_000,
            minimumRAMGB: 8
        ),
        AIModel(
            name: "Hindi and English (Tara)",
            variant: taraVariant,
            details: "The most accurate for mixed Hindi and English: Hindi in Devanagari, English in Latin, without punctuation. Slower than Hinglish Turbo.",
            size: "3.1 GB",
            speed: 5.0,
            accuracy: 9.3,
            expectedSizeBytes: 3_000_000_000,
            minimumRAMGB: 16,
            isSpecialized: true,
            downloadRepository: ModelStorage.taraRepository,
            downloadRevision: ModelStorage.taraRevision
        ),
        AIModel(
            name: "Whisper Hinglish Turbo",
            variant: hinglishVariant,
            details: "Writes mixed Hindi and English speech in Latin script, the way you would type it.",
            size: "1.6 GB",
            speed: 7.0,
            accuracy: 8.8,
            expectedSizeBytes: 1_500_000_000,
            minimumRAMGB: 8,
            isSpecialized: true,
            downloadRepository: ModelStorage.hinglishRepository,
            downloadRevision: ModelStorage.hinglishRevision,
            downloadFolder: ModelStorage.hinglishFolder
        ),
    ]

    /// Selections from models removed in 1.3.0 and 1.4.0 move to the closest kept model.
    /// Their files stay on disk until the user removes them in Settings > Models.
    static let removedVariantReplacements: [String: String] = [
        "openai_whisper-large-v3_turbo": "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-medium": "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-small.en": "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-base.en": "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-tiny": "openai_whisper-large-v3-v20240930_turbo",
        "openai_whisper-large-v3": "openai_whisper-large-v3-v20240930_turbo",
        ParakeetCatalog.v3Variant: ParakeetCatalog.ultraVariant,
        ParakeetCatalog.ctc110mVariant: ParakeetCatalog.v2Variant,
    ]

    /// Returns true when the saved selection moved. The full Whisper Large v3 dropped text on long
    /// dictations with the preferred-words prompt (2026-12-17), and Parakeet v3 trails Ultra and v2, so
    /// English speakers on either move to the English default; others go to Turbo or Ultra.
    @discardableResult
    static func migrateRemovedSelection(_ defaults: UserDefaults = .standard) -> Bool {
        guard let selected = defaults.string(forKey: ModelSelection.defaultsKey),
              var replacement = removedVariantReplacements[selected] else { return false }
        if ["openai_whisper-large-v3", ParakeetCatalog.v3Variant].contains(selected),
           defaults.string(forKey: "transcriptionLanguage") == "en" {
            replacement = recommendedModel().variant
        }
        defaults.set(replacement, forKey: ModelSelection.defaultsKey)
        return true
    }

    /// Downloaded model folders that no catalog model uses: removed Whisper and
    /// Parakeet variants and their tokenizers, and the speaker bundle FluidAudio 0.18 replaced.
    static func unusedModelFolders(base: URL = ModelStorage.whisperKitBase) -> [URL] {
        let files = FileManager.default
        func children(_ dir: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        let whisperModels = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml", isDirectory: true)
        let kept = Set(availableModels.map(\.variant))
        let tokenizers = base.appendingPathComponent("models/openai", isDirectory: true)
        let keptTokenizers = Set(availableModels.compactMap {
            ModelStorage.tokenizerDirectory(for: $0.variant)?.lastPathComponent
        })
        let parakeet = base.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let removedParakeet = Set([AsrModelVersion.v3, .tdtCtc110m].map {
            AsrModels.defaultCacheDirectory(for: $0).lastPathComponent
        })
        // FluidAudio 0.18 loads the speaker model from `monolithic/v2/`; the bundles beside it are the old export.
        let oldSpeakers = parakeet.appendingPathComponent("nemotron-3-diarization/monolithic", isDirectory: true)
        return children(whisperModels).filter { !kept.contains($0.lastPathComponent) }
            + children(tokenizers).filter { !keptTokenizers.contains($0.lastPathComponent) }
            + children(parakeet).filter { removedParakeet.contains($0.lastPathComponent) }
            + children(oldSpeakers).filter { $0.lastPathComponent != "v2" }
    }

    static func allocatedSize(of folders: [URL]) -> Int64 {
        var total: Int64 = 0
        for folder in folders {
            let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
            while let item = items?.nextObject() as? URL {
                total += Int64((try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
        }
        return total
    }

    /// Returns the expected minimum size for a given model variant
    static func expectedSize(for variant: String) -> Int64 {
        return availableModels.first(where: { $0.variant == variant })?.expectedSizeBytes
            ?? 50_000_000
    }

    /// Returns which backend owns a given model variant.
    /// Defaults to `.whisper` for unknown variants so existing behavior is preserved.
    static func engineKind(for variant: String) -> TranscriptionEngineKind {
        return availableModels.first(where: { $0.variant == variant })?.engine ?? .whisper
    }

    /// The English default, set by hand rather than ranked from a benchmark. On Shivam's 144 dictations
    /// (2026-12-20) Cohere Transcribe 2.0 Nano made 2.18% word errors against 3.19% for Parakeet TDT v2, and
    /// Whisper Turbo was the worst English option there and dropped text, so Turbo is never the default.
    /// Nano peaks at 0.38 GB; Parakeet TDT v2 is the fallback should it not fit. Hindi and Hinglish get
    /// their own model through the spoken-language setting.
    static let englishDefaults = [CohereCatalog.nanoVariant, ParakeetCatalog.v2Variant]

    static func recommendedModel(for capability: DeviceCapability = .current) -> AIModel {
        let defaults = englishDefaults.compactMap { variant in availableModels.first { $0.variant == variant } }
        return defaults.first { capability.ramGB >= $0.minimumRAMGB } ?? defaults.last ?? availableModels[0]
    }

    /// Returns a warning string if this model may not work well on the device, nil otherwise
    func ramWarning(deviceRAMGB: Int) -> String? {
        guard deviceRAMGB < minimumRAMGB else { return nil }
        return "Requires \(minimumRAMGB)GB+ RAM — your Mac has \(deviceRAMGB)GB"
    }
}
