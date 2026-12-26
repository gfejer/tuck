import Foundation
import MLX
import MLXGuidedGeneration
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
import TuckCore

/// The naming model on MLX-Swift: a fused, quantized model directory with `tuck-model.json`.
/// Greedy decoding; by default constrained to the contract's JSON schema (xgrammar), which guarantees a parseable
/// answer at no measurable cost (docs/architecture.md). Calls are serialized by the `ModelContainer`.
public final class MLXNamingModel: NamingModel {
    public let descriptor: ModelDescriptor
    public let directory: URL
    /// Seconds spent loading weights and tokenizer (plus compiling the grammar).
    public let loadSeconds: Double
    private let container: ModelContainer
    private let grammar: GrammarConstraint?
    private let grammarVocabSize: Int
    private let stopTokenIDs: Set<Int>
    /// Tokens per prefill forward (nil: the model's default, 512). Smaller steps lower the peak memory.
    private let prefillStepSize: Int?

    public var isConstrained: Bool { grammar != nil }

    public static func load(from directory: URL, constrained: Bool = true,
                            prefillStepSize: Int? = nil) async throws -> MLXNamingModel {
        let t0 = Date()
        let descriptor = try ModelDescriptor.load(modelDirectory: directory)
        let container = try await LLMModelFactory.shared.loadContainer(
            from: directory, using: #huggingFaceTokenizerLoader())
        let schema = NamingContract.shared.jsonSchema()
        let (grammar, vocabSize, stops) = try await container.perform { context in
            var stops = Set(context.configuration.eosTokenIds)
            if let e = context.tokenizer.eosTokenId { stops.insert(e) }
            for t in context.configuration.extraEOSTokens {
                if let id = context.tokenizer.convertTokenToId(t) { stops.insert(id) }
            }
            guard constrained else { return (GrammarConstraint?.none, 0, stops) }
            let gv = TokenizerVocabExtractor.extractForGrammar(from: context.tokenizer)
            let gt = try GrammarTokenizer(
                vocab: gv.vocab, vocabType: gv.vocabType, eosTokenId: Int32(context.tokenizer.eosTokenId ?? 0))
            let g = try GrammarConstraint(
                tokenizer: gt, jsonSchema: schema, fastForward: true, hostTokenizer: context.tokenizer)
            return (g, gt.vocabSize, stops)
        }
        return MLXNamingModel(
            descriptor: descriptor, directory: directory, loadSeconds: Date().timeIntervalSince(t0),
            container: container, grammar: grammar, grammarVocabSize: vocabSize, stopTokenIDs: stops,
            prefillStepSize: prefillStepSize)
    }

    private init(descriptor: ModelDescriptor, directory: URL, loadSeconds: Double, container: ModelContainer,
                 grammar: GrammarConstraint?, grammarVocabSize: Int, stopTokenIDs: Set<Int>, prefillStepSize: Int?) {
        self.descriptor = descriptor
        self.directory = directory
        self.loadSeconds = loadSeconds
        self.container = container
        self.grammar = grammar
        self.grammarVocabSize = grammarVocabSize
        self.stopTokenIDs = stopTokenIDs
        self.prefillStepSize = prefillStepSize
    }

    /// The first call compiles Metal kernels (up to seconds on some models) – do it right after loading.
    public func warmUp() async throws {
        _ = try await name(NamingInput(fileName: "warmup.txt", kind: "txt", text: "Warm-up."))
    }

    /// Token ids of a prompt, as the model sees them (for the tokenizer parity check).
    public func promptTokens(for input: NamingInput) async -> [Int] {
        let prompt = descriptor.prompt(for: input)
        return await container.perform { context in
            context.tokenizer.encode(text: prompt, addSpecialTokens: false)
        }
    }

    public func name(_ input: NamingInput) async throws -> NamingResult {
        let prompt = descriptor.prompt(for: input)
        let maxTokens = descriptor.maxTokens
        let grammar = grammar
        let vocabSize = grammarVocabSize
        let stops = stopTokenIDs
        let prefill = PrefillParameters(stepSize: prefillStepSize ?? PrefillParameters.defaultStepSize)
        let t0 = Date()
        let out = try await container.perform { context -> Generation in
            defer { Memory.clearCache() }
            let ids = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
            let lmInput = LMInput(tokens: MLXArray(ids))
            if let grammar {
                return try Self.constrained(lmInput, ids.count, context, grammar.freshMatcher(), maxTokens, vocabSize,
                                            prefill)
            }
            return try Self.greedy(lmInput, ids.count, context, maxTokens, stops, prefill)
        }
        return NamingResult(
            raw: out.text, input: input, maxChars: descriptor.maxChars, complete: out.complete,
            promptTokens: out.promptTokens, generatedTokens: out.generatedTokens,
            milliseconds: Date().timeIntervalSince(t0) * 1000)
    }

    struct Generation: Sendable {
        var text: String
        var complete: Bool
        var promptTokens: Int
        var generatedTokens: Int
    }

    private static func constrained(
        _ input: LMInput, _ promptTokens: Int, _ context: ModelContext, _ constraint: GrammarConstraint,
        _ maxTokens: Int, _ vocabSize: Int, _ prefill: PrefillParameters
    ) throws -> Generation {
        var text = ""
        var n = 0
        var complete = true
        do {
            n = try GuidedGenerationLoop.run(
                input: input, context: context, constraint: constraint, maxTokens: maxTokens, vocabSize: vocabSize,
                prefill: prefill
            ) { delta in
                text += delta
                return true
            }
        } catch GuidedGenerationError.incompleteOutput, GuidedGenerationError.prematureEOS {
            complete = false
        }
        return Generation(text: text, complete: complete, promptTokens: promptTokens, generatedTokens: n)
    }

    /// Unconstrained greedy decoding up to the first complete JSON object – what eval/tools/run_model.py does.
    private static func greedy(
        _ input: LMInput, _ promptTokens: Int, _ context: ModelContext, _ maxTokens: Int, _ stops: Set<Int>,
        _ prefill: PrefillParameters
    ) throws -> Generation {
        var it = try TokenIterator(
            input: input, model: context.model,
            parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0, prefill: prefill))
        var tokens: [Int] = []
        var text = ""
        var n = 0
        while let t = it.next() {
            n += 1
            if stops.contains(t) { break }
            tokens.append(t)
            text = context.tokenizer.decode(tokenIds: tokens, skipSpecialTokens: true)
            var end = JSONEnd()
            end.feed(text.utf8)
            if end.done {
                return Generation(text: text, complete: true, promptTokens: promptTokens, generatedTokens: n)
            }
        }
        return Generation(text: text, complete: false, promptTokens: promptTokens, generatedTokens: n)
    }
}

/// Detects the end of the first JSON object in a byte stream (braces outside strings).
struct JSONEnd {
    private var depth = 0, started = false, inString = false, escaped = false
    private(set) var done = false

    mutating func feed<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for b in bytes where !done {
            if inString {
                if escaped {
                    escaped = false
                } else if b == UInt8(ascii: "\\") {
                    escaped = true
                } else if b == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch b {
            case UInt8(ascii: "\""): if started { inString = true }
            case UInt8(ascii: "{"): depth += 1; started = true
            case UInt8(ascii: "}"): if started { depth -= 1; if depth == 0 { done = true } }
            default: break
            }
        }
    }
}
