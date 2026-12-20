import CoreML
import Foundation
import WhisperKit

/// Wraps WhisperKit's decoder for Trelis Tara, whose mixed-code mode writes Hindi in Devanagari and
/// English in Latin. Every call goes to the stock decoder; only the prefill changes: a non-English
/// language token becomes `<|hi|>` followed by `<|mixedcode|>`, as the Tara card prescribes. A subclass
/// cannot do this, because `prefillDecoderInputs` is a protocol extension method on `TextDecoding`.
final class MixedCodeDecoder: TextDecoding {
    private var inner: any TextDecoding

    init(inner: any TextDecoding) { self.inner = inner }

    var tokenizer: WhisperTokenizer? {
        get { inner.tokenizer }
        set { inner.tokenizer = newValue }
    }
    var isModelMultilingual: Bool {
        get { inner.isModelMultilingual }
        set { inner.isModelMultilingual = newValue }
    }
    var supportsWordTimestamps: Bool { inner.supportsWordTimestamps }
    var logitsSize: Int? { inner.logitsSize }
    var logitsFilters: [any LogitsFiltering]? {
        get { inner.logitsFilters }
        set { inner.logitsFilters = newValue }
    }
    var kvCacheEmbedDim: Int? { inner.kvCacheEmbedDim }
    var kvCacheMaxSequenceLength: Int? { inner.kvCacheMaxSequenceLength }
    var windowSize: Int? { inner.windowSize }
    var embedSize: Int? { inner.embedSize }

    func predictLogits(_ inputs: any TextDecoderInputType) async throws -> TextDecoderOutputType? {
        try await inner.predictLogits(inputs)
    }

    func prepareDecoderInputs(withPrompt initialPrompt: [Int]) throws -> any DecodingInputsType {
        try inner.prepareDecoderInputs(withPrompt: initialPrompt)
    }

    func prefillDecoderInputs(_ decoderInputs: any DecodingInputsType, withOptions options: DecodingOptions?) async throws -> any DecodingInputsType {
        let prefilled = try await inner.prefillDecoderInputs(decoderInputs, withOptions: options)
        guard let tokenizer, let inputs = prefilled as? DecodingInputs else { return prefilled }
        inputs.initialPrompt = Self.mixedCodePrompt(inputs.initialPrompt,
            startOfTranscript: tokenizer.specialTokens.startOfTranscriptToken,
            english: tokenizer.specialTokens.englishToken,
            hindi: tokenizer.convertTokenToId("<|hi|>"),
            mixedCode: tokenizer.convertTokenToId("<|mixedcode|>"))
        return inputs
    }

    /// `[…, <|startoftranscript|>, <|xx|>, task, …]` becomes `[…, <|startoftranscript|>, <|hi|>, <|mixedcode|>, task, …]`
    /// for any language but English. Without both special tokens the prompt is left alone.
    static func mixedCodePrompt(_ prompt: [Int], startOfTranscript: Int, english: Int, hindi: Int?, mixedCode: Int?) -> [Int] {
        guard let hindi, let mixedCode, !prompt.contains(mixedCode),
              let start = prompt.lastIndex(of: startOfTranscript), start + 1 < prompt.count,
              prompt[start + 1] != english else { return prompt }
        var output = prompt
        output[start + 1] = hindi
        output.insert(mixedCode, at: start + 2)
        return output
    }

    func decodeText(from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType,
                    sampler tokenSampler: TokenSampling, options decoderOptions: DecodingOptions,
                    callback: TranscriptionCallback?) async throws -> DecodingResult {
        try await inner.decodeText(from: encoderOutput, using: decoderInputs, sampler: tokenSampler,
            options: decoderOptions, callback: callback)
    }

    func detectLanguage(from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType,
                        sampler tokenSampler: TokenSampling, options: DecodingOptions,
                        temperature: FloatType) async throws -> DecodingResult {
        try await inner.detectLanguage(from: encoderOutput, using: decoderInputs, sampler: tokenSampler,
            options: options, temperature: temperature)
    }

    static func updateKVCache(keyTensor: MLMultiArray, keySlice: MLMultiArray, valueTensor: MLMultiArray,
                              valueSlice: MLMultiArray, insertAtIndex index: Int) {
        TextDecoder.updateKVCache(keyTensor: keyTensor, keySlice: keySlice, valueTensor: valueTensor,
            valueSlice: valueSlice, insertAtIndex: index)
    }
}
