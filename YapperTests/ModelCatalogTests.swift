import FluidAudio
import XCTest
@testable import Yapper

final class ModelCatalogTests: XCTestCase {
    func testRemovedSelectionsMoveToClosestKeptModel() throws {
        let suite = "Yapper-Catalog-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let expected = [
            "openai_whisper-large-v3_turbo": "openai_whisper-large-v3-v20240930_turbo",
            "openai_whisper-tiny": "openai_whisper-large-v3-v20240930_turbo",
            "openai_whisper-large-v3": "openai_whisper-large-v3-v20240930_turbo",
            "parakeet-tdt-0.6b-v3": ParakeetCatalog.ultraVariant,
            "parakeet-tdt-0.6b-v2": ParakeetCatalog.v2Variant,
            "parakeet-tdt-ctc-110m": ParakeetCatalog.v2Variant,
            "openai_whisper-large-v3-v20240930_turbo": "openai_whisper-large-v3-v20240930_turbo",
        ]
        for (old, new) in expected {
            defaults.set(old, forKey: ModelSelection.defaultsKey)
            XCTAssertEqual(AIModel.migrateRemovedSelection(defaults), old != new)
            XCTAssertEqual(defaults.string(forKey: ModelSelection.defaultsKey), new)
        }
        // English speakers on the full Large v3 or Parakeet v3 move to the English default instead.
        defaults.set("en", forKey: "transcriptionLanguage")
        for old in ["openai_whisper-large-v3", ParakeetCatalog.v3Variant] {
            defaults.set(old, forKey: ModelSelection.defaultsKey)
            AIModel.migrateRemovedSelection(defaults)
            XCTAssertEqual(defaults.string(forKey: ModelSelection.defaultsKey), CohereCatalog.nanoVariant)
        }
        XCTAssertTrue(AIModel.removedVariantReplacements.values.allSatisfy { variant in
            AIModel.availableModels.contains { $0.variant == variant }
        })
    }

    func testUnusedFoldersSkipCatalogAndSpeakerModels() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = [
            "models/argmaxinc/whisperkit-coreml/openai_whisper-large-v3",
            "models/argmaxinc/whisperkit-coreml/openai_whisper-large-v3_turbo",
            "models/openai/whisper-large-v3",
            "models/openai/whisper-tiny",
            "FluidAudio/Models/nemotron-3-diarization/monolithic/Nemotron3Diarizer_fast128.mlmodelc",
            "FluidAudio/Models/nemotron-3-diarization/monolithic/v2/Nemotron3Diarizer_fast128.mlmodelc",
            "FluidAudio/Models/" + AsrModels.defaultCacheDirectory(for: .ultra).lastPathComponent,
            "FluidAudio/Models/" + AsrModels.defaultCacheDirectory(for: .v3).lastPathComponent,
            "FluidAudio/Models/" + AsrModels.defaultCacheDirectory(for: .v2).lastPathComponent,
            "FluidAudio/Models/" + CohereCatalog.model(for: CohereCatalog.variant).repo.folderName,
            "FluidAudio/Models/" + CohereCatalog.model(for: CohereCatalog.nanoVariant).repo.folderName,
            "FluidAudio/Models/" + CtcModelVariant.ctc110m.repo.folderName,
        ]
        for path in paths {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let unused = Set(AIModel.unusedModelFolders(base: base).map { $0.lastPathComponent })
        XCTAssertEqual(unused, ["openai_whisper-large-v3", "openai_whisper-large-v3_turbo", "whisper-tiny",
            AsrModels.defaultCacheDirectory(for: .v3).lastPathComponent, "Nemotron3Diarizer_fast128.mlmodelc"])
    }

    @MainActor
    func testCohereFoldersFromEarlierVersionsStayReady() throws {
        let earlier = ["cohere_encoder_v3.mlmodelc", "cohere_decoder_cache_external_v4.mlmodelc",
                       "cohere_alignment_head.mlmodelc", "vocab.json", "alignment_tokenizer.json"]
        for variant in [CohereCatalog.nanoVariant, CohereCatalog.variant] {
            let current = try XCTUnwrap(CohereCatalog.requiredFileSets(for: variant).first)
            for files in [earlier, Array(current)] {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: folder) }
                for file in files {
                    try FileManager.default.createDirectory(at: folder.appendingPathComponent(file), withIntermediateDirectories: true)
                }
                XCTAssertTrue(ModelStorage.cohereModelReady(variant, at: folder), "\(variant) \(files)")
                for file in files {
                    try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
                    XCTAssertFalse(ModelStorage.cohereModelReady(variant, at: folder), "\(variant) without \(file)")
                    try FileManager.default.createDirectory(at: folder.appendingPathComponent(file), withIntermediateDirectories: true)
                }
            }
        }
        // Nano downloads its own INT8 decoder, so the two current sets differ.
        XCTAssertNotEqual(CohereCatalog.requiredFileSets(for: CohereCatalog.nanoVariant)[0],
                          CohereCatalog.requiredFileSets(for: CohereCatalog.variant)[0])
    }

    @MainActor
    func testNamesNeverReplaceOrdinaryWordsExceptTheirOwnParts() throws {
        let transcript = "Give me the code, it's the same row as Sammy’s. Codx xqzt."
        let ordinary = Set(ParakeetEngine.ordinaryWords(in: transcript))
        XCTAssertTrue(ordinary.isSuperset(of: ["give", "code", "it's", "same", "row"]), "\(ordinary)")
        XCTAssertTrue(ordinary.isDisjoint(with: ["codx", "xqzt", ""]), "\(ordinary)")
        let terms = ParakeetEngine.vocabularyTerms(["Codex", "Santana Row"], transcript: transcript)
        XCTAssertEqual(terms.map(\.text), ["Codex", "Santana Row"])
        XCTAssertTrue(try XCTUnwrap(terms[0].neverReplace).contains("row"))
        let own = try XCTUnwrap(terms[1].neverReplace)
        XCTAssertFalse(own.contains("row"))
        XCTAssertTrue(own.contains("code"))
    }

    func testLanguageNamesAreSharedAcrossScreens() {
        XCTAssertEqual(ModelSelection.languageName(for: "auto"), "Detect automatically")
        XCTAssertEqual(ModelSelection.languageName(for: "hinglish"), "Hinglish (Latin script)")
        XCTAssertEqual(ModelSelection.languageName(for: "gu"), "Gujarati")
        XCTAssertEqual(ModelSelection.languageName(for: "xx"), "xx")
    }
}
