//
//  ModelStorage.swift
//  Yapper
//
//  All model downloads and tokenizer caches belong to this app's isolated store.
//

import Foundation
import FluidAudio
import WhisperKit

enum ModelStorage {
    static let hinglishRepository = "shrimalmadhur/whisperkit-hinglish"
    static let hinglishRevision = "918fdea849d10e21ad2eff86d255e337afe2b1dc"
    static let hinglishFolder = "Oriserve_Whisper-Hindi2Hinglish-Apex"
    /// Trelis Tara converted to Core ML for WhisperKit (Apache-2.0), files at the repository root.
    static let taraRepository = "jatsharma/whisper-hinglish-tara-coreml"
    static let taraRevision = "a06cad171a0d761b4519d5b5f895a5fac3ca6291"

    static func whisperVariant(for variant: String) -> ModelVariant? {
        if variant == AIModel.hinglishVariant || variant == AIModel.taraVariant || variant.contains("large-v3-v20240930") {
            return .largev3
        }
        let name = variant.replacingOccurrences(of: "openai_whisper-", with: "")
            .replacingOccurrences(of: "_turbo", with: "")
        return ModelVariant.allCases.first { $0.description == name }
    }

    static func tokenizerDirectory(for variant: String) -> URL? {
        // Tara's own tokenizer adds `<|mixedcode|>`, which the stock Large v3 tokenizer lacks.
        if variant == AIModel.taraVariant { return transcriptionModelDirectory(for: variant) }
        guard let model = whisperVariant(for: variant) else { return nil }
        return whisperKitBase.appendingPathComponent("models/openai/whisper-\(model.description)")
    }

    static func transcriptionModelReady(_ variant: String) -> Bool {
        guard let model = AIModel.availableModels.first(where: { $0.variant == variant }) else { return false }
        if model.engine == .parakeet {
            let version = ParakeetCatalog.version(for: variant)
            return AsrModels.modelsExist(at: parakeetCacheDirectory(for: version), version: version) && keywordModelsReady
        }
        if model.engine == .cohere { return cohereModelReady(variant, at: cohereDirectory(for: variant)) }
        guard let tokenizer = tokenizerDirectory(for: variant) else { return false }
        let root = transcriptionModelDirectory(for: variant)
        return ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc", "config.json"].allSatisfy {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        } && ["tokenizer.json", "tokenizer_config.json"].allSatisfy {
            FileManager.default.fileExists(atPath: tokenizer.appendingPathComponent($0).path)
        }
    }

    static func transcriptionModelDirectory(for variant: String) -> URL {
        if let model = AIModel.availableModels.first(where: { $0.variant == variant }),
           let repository = model.downloadRepository {
            let repo = HubApiWrapper(downloadBase: whisperKitBase).localRepoLocation(.init(id: repository))
            return model.downloadFolder.map { repo.appendingPathComponent($0, isDirectory: true) } ?? repo
        }
        return whisperKitModelsDir.appendingPathComponent(variant, isDirectory: true)
    }

    /// WhisperKit models and tokenizer configs both live below this base.
    static var whisperKitBase: URL { AppEnvironment.applicationSupportDirectory }

    /// FluidAudio resolves sibling repositories relative to this directory.
    static func parakeetCacheDirectory(for version: AsrModelVersion) -> URL {
        whisperKitBase
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(
                AsrModels.defaultCacheDirectory(for: version).lastPathComponent, isDirectory: true)
    }

    static var whisperKitModelsDir: URL {
        whisperKitBase.appendingPathComponent(
            "models/argmaxinc/whisperkit-coreml", isDirectory: true)
    }

    static var fluidAudioModelsDir: URL {
        whisperKitBase.appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// FluidAudio's English CTC model, which checks preferred words against the audio for Parakeet.
    static var keywordModelDirectory: URL {
        fluidAudioModelsDir.appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true)
    }

    static var keywordModelsReady: Bool { CtcModels.modelsExist(at: keywordModelDirectory) }

    /// `ModelHub.download` places the repo's `f16/` or `q8/` folder here.
    static func cohereDirectory(for variant: String) -> URL {
        fluidAudioModelsDir.appendingPathComponent(CohereCatalog.model(for: variant).repo.folderName, isDirectory: true)
    }

    /// One complete file set is present and no interrupted download left `.partial` weights behind.
    static func cohereModelReady(_ variant: String, at directory: URL) -> Bool {
        let files = FileManager.default
        guard CohereCatalog.requiredFileSets(for: variant).contains(where: { set in
            set.allSatisfy { files.fileExists(atPath: directory.appendingPathComponent($0).path) }
        }) else { return false }
        let items = files.enumerator(at: directory, includingPropertiesForKeys: nil)
        while let item = items?.nextObject() as? URL {
            if item.pathExtension == "partial" { return false }
        }
        return true
    }

    static var nemotronSpeakerDirectory: URL {
        fluidAudioModelsDir.appendingPathComponent("nemotron-3-diarization", isDirectory: true)
    }

    // The older engine call site uses this as its tokenizer base. It must never
    // fall back to Documents: the explicit import copies those tokenizers here.
    static var legacyBase: URL? { whisperKitBase }

    // Existing discovery/deletion call sites may not claim ownership of old data.
    static var legacyModelsDir: URL? { nil }

    @discardableResult
    static func ensureWhisperKitModelsDir() -> URL {
        let dir = whisperKitModelsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Kept for the existing downloader initializer; never move or copy user data
    /// during service construction. Import is a separate confirmed first-run action.
    static func migrateLegacyModelsIfNeeded() {}
}
