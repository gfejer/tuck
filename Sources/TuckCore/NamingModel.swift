import Foundation

/// A naming model: one file's `NamingInput` → proposed fields. Implementations: `MLXNamingModel` (TuckInference);
/// tests and UI previews can use a fake.
public protocol NamingModel: Sendable {
    func name(_ input: NamingInput) async throws -> NamingResult
}

public struct NamingResult: Sendable, Equatable {
    /// After `Naming.applyRules` – what the app proposes.
    public var prediction: NamingPrediction
    /// As the model answered (parsed).
    public var modelPrediction: NamingPrediction
    public var parseOk: Bool
    public var raw: String
    /// False when the token limit ran out before the answer was complete.
    public var complete: Bool
    public var promptTokens: Int
    public var generatedTokens: Int
    public var milliseconds: Double

    public init(prediction: NamingPrediction, modelPrediction: NamingPrediction, parseOk: Bool, raw: String,
                complete: Bool, promptTokens: Int, generatedTokens: Int, milliseconds: Double) {
        self.prediction = prediction
        self.modelPrediction = modelPrediction
        self.parseOk = parseOk
        self.raw = raw
        self.complete = complete
        self.promptTokens = promptTokens
        self.generatedTokens = generatedTokens
        self.milliseconds = milliseconds
    }

    /// Parse a raw answer and apply the rules.
    public init(raw: String, input: NamingInput, maxChars: Int, complete: Bool, promptTokens: Int,
                generatedTokens: Int, milliseconds: Double) {
        let (parsed, ok) = Naming.parseOutput(raw)
        self.init(prediction: Naming.applyRules(parsed, input: input, maxChars: maxChars), modelPrediction: parsed,
                  parseOk: ok, raw: raw, complete: complete, promptTokens: promptTokens,
                  generatedTokens: generatedTokens, milliseconds: milliseconds)
    }
}

/// `tuck-model.json` next to the weights (eval/tools/model_descriptor.py): how the model was prompted in training
/// and eval. The chat template is pre-rendered into fixed parts, so the app needs no Jinja.
public struct ModelDescriptor: Sendable, Codable, Equatable {
    public struct Chat: Sendable, Codable, Equatable {
        public var beforeSystem: String
        public var beforeUser: String
        /// Includes the answer prefix.
        public var afterUser: String
    }

    public static let fileName = "tuck-model.json"
    public static let supportedFormat = 1

    public var format: Int
    public var name: String
    public var promptVersion: String
    public var maxChars: Int
    public var maxTokens: Int
    public var userLanguage: String
    public var chat: Chat
    public var answerPrefix: String

    public enum LoadError: Error, CustomStringConvertible {
        case unsupportedFormat(Int)
        case unknownPromptVersion(String)

        public var description: String {
            switch self {
            case .unsupportedFormat(let f): "tuck-model.json format \(f) is not supported"
            case .unknownPromptVersion(let v): "prompt version \(v) is not in the naming contract"
            }
        }
    }

    public static func load(modelDirectory: URL) throws -> ModelDescriptor {
        let d = try JSONDecoder().decode(
            ModelDescriptor.self, from: Data(contentsOf: modelDirectory.appendingPathComponent(fileName)))
        guard d.format == supportedFormat else { throw LoadError.unsupportedFormat(d.format) }
        guard NamingContract.shared.prompts[d.promptVersion] != nil else {
            throw LoadError.unknownPromptVersion(d.promptVersion)
        }
        return d
    }

    /// The full prompt text, ready to tokenize.
    public func prompt(for input: NamingInput, contract: NamingContract = .shared) -> String {
        let system = contract.systemPrompt(version: promptVersion, userLanguage: userLanguage) ?? ""
        return chat.beforeSystem + system + chat.beforeUser + Naming.renderInput(input, maxChars: maxChars)
            + chat.afterUser
    }
}

/// A `tuck extract` JSONL line, decoded leniently (older records lack newer fields).
public struct ExtractRecord: Decodable, Sendable {
    public struct Meta: Decodable, Sendable {
        public var fileName: String?
        public var whereFroms: [String]?
        public var isScreenCapture: Bool?
        public var isScreenRecording: Bool?
        public var exifUserComment: String?
    }

    public struct Extracted: Decodable, Sendable {
        public var kind: String?
        public var pageCount: Int?
        public var metadata: [String: String]?
        public var text: String?
    }

    public var path: String
    public var metadata: Meta?
    public var extracted: Extracted?

    /// The eval sets keep each file in its own directory, named by the file's id.
    public var id: String { URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent }

    public var input: NamingInput {
        let md = metadata
        let name = md?.fileName.flatMap { $0.isEmpty ? nil : $0 } ?? URL(fileURLWithPath: path).lastPathComponent
        return NamingInput(
            fileName: name, whereFroms: md?.whereFroms,
            isScreenshot: md?.isScreenCapture == true || md?.isScreenRecording == true
                || md?.exifUserComment == "Screenshot",
            kind: extracted?.kind, pageCount: extracted?.pageCount, documentMetadata: extracted?.metadata ?? [:],
            text: extracted?.text ?? "")
    }

    /// All lines of a JSONL file.
    public static func load(_ url: URL) throws -> [ExtractRecord] {
        try jsonLines(url, as: ExtractRecord.self)
    }
}

/// Decode every non-empty line of a JSONL file.
public func jsonLines<T: Decodable>(_ url: URL, as: T.Type) throws -> [T] {
    let decoder = JSONDecoder()
    return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map { try decoder.decode(T.self, from: Data($0)) }
}
