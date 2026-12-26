// Developer CLI for TuckCore.
//   tuck extract [--pages N] [--max-chars N] <file|dir>...     – JSONL to stdout, one line per file
//   tuck meta <file>...                                        – file metadata (xattr) as JSON
//   tuck naming [--chars N] <extracted.jsonl> [run.jsonl]      – naming contract (model input; parsed answers and
//                                                                rules of a run), checked by eval/tools/contract_parity.py
//   tuck naming --contract                                     – system prompts and JSON schema
//   tuck tidy [--names] <dir>                                  – what tidying the folder up would do; moves nothing
// JSONL line: {"path", "metadata": FileMetadata, "extracted": ExtractedText|null}
// Warning: the output contains source URLs (signed tokens) and document text → write it to eval/private/ only!
import Foundation
import TuckCore

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ f: String, _ def: Int) -> Int {
    guard let i = args.firstIndex(of: f) else { return def }
    guard i + 1 < args.count, let v = Int(args[i + 1]) else { fail("\(f): expects a number") }
    args.removeSubrange(i ... i + 1)
    return v
}

/// Files from the given paths; directories are walked recursively (skipping hidden files and packages).
func collect(_ paths: [String]) -> [URL] {
    var files: [URL] = []
    for a in paths {
        let u = URL(fileURLWithPath: (a as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { fail("no such file: \(a)") }
        guard isDir.boolValue else { files.append(u); continue }
        let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let f = e?.nextObject() as? URL {
            if (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(f) }
        }
    }
    return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
}

struct Line: Encodable {
    var path: String
    var metadata: FileMetadata
    var extracted: ExtractedText?
}

let encoder = JSONEncoder()
encoder.dateEncodingStrategy = .iso8601
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

@MainActor func emit(_ v: some Encodable) {
    guard let d = try? encoder.encode(v) else { return }
    FileHandle.standardOutput.write(d + Data("\n".utf8))
}

struct RunRow: Decodable {
    var id: String
    var raw: String?
}

struct RenderedInput: Encodable {
    var id: String
    var input: String
}

struct CheckedAnswer: Encodable {
    var id: String
    var modelPred: NamingPrediction
    var parseOk: Bool
    var pred: NamingPrediction
}

func readLines<T: Decodable>(_ path: String, as: T.Type) -> [T] {
    do {
        return try jsonLines(URL(fileURLWithPath: path), as: T.self)
    } catch {
        fail("\(path): \(error)")
    }
}

guard let cmd = args.first else {
    fail("usage: tuck extract [--pages N] [--max-chars N] <file|dir>... | tuck meta <file>... | "
        + "tuck tidy [--names] <dir> | "
        + "tuck naming [--chars N] <extracted.jsonl> [run.jsonl]")
}
args.removeFirst()

switch cmd {
case "extract":
    let extractor = TextExtractor(maxPages: option("--pages", 3), maxChars: option("--max-chars", 20_000))
    let files = collect(args)
    var unsupported = 0
    for (i, f) in files.enumerated() {
        FileHandle.standardError.write(Data("[\(i + 1)/\(files.count)] \(f.lastPathComponent)\n".utf8))
        let x = await extractor.extract(f)
        if x == nil { unsupported += 1 }
        emit(Line(path: f.path, metadata: FileMetadata(url: f), extracted: x))
    }
    FileHandle.standardError.write(Data("done: \(files.count) files, unsupported: \(unsupported)\n".utf8))
case "meta":
    encoder.outputFormatting.insert(.prettyPrinted)
    for f in collect(args) { emit(FileMetadata(url: f)) }
case "tidy":
    printTidyPlan(args)
case "naming":
    let contract = NamingContract.shared
    if args == ["--contract"] {
        var prompts: [String: String] = [:]
        for v in contract.prompts.keys {
            for l in ["hu", "en", "de", "fr"] { prompts["\(v)/\(l)"] = contract.systemPrompt(version: v, userLanguage: l) }
        }
        emit(["prompts": prompts, "schema": ["json": contract.jsonSchema()]])
        break
    }
    let chars = option("--chars", Naming.defaultMaxChars)
    guard (1 ... 2).contains(args.count) else { fail("usage: tuck naming [--chars N] <extracted.jsonl> [run.jsonl]") }
    let records = readLines(args[0], as: ExtractRecord.self)
    if args.count == 1 {
        for r in records { emit(RenderedInput(id: r.id, input: Naming.renderInput(r.input, maxChars: chars))) }
        break
    }
    let inputs = Dictionary(records.map { ($0.id, $0.input) }, uniquingKeysWith: { _, last in last })
    for row in readLines(args[1], as: RunRow.self) {
        guard let input = inputs[row.id], let raw = row.raw else { continue }
        let (parsed, ok) = Naming.parseOutput(raw)
        emit(CheckedAnswer(id: row.id, modelPred: parsed, parseOk: ok,
                           pred: Naming.applyRules(parsed, input: input, maxChars: chars)))
    }
default:
    fail("unknown command: \(cmd)")
}
