// Runs the app's naming model (MLXNamingModel) – from the repository root:
//   tuck-name --model DIR [--set all|private|public|holdout] [--name NAME] [--greedy] [--limit N]
//       → eval/<set>/runs/<NAME>.jsonl + .meta.json, the format of eval/tools/run_model.py (score.py reads it)
//   tuck-name --model DIR --check-tokens FILE     – prompt token ids vs eval/tools/model_descriptor.py --tokens
//   tuck-name --model DIR --files <file>...       – extract and name real files, one JSON line each
//   tuck-name --model DIR --memory-test FILE      – memory (phys_footprint) through load → name → unload → reload
// --prefill-step N: tokens per prefill forward (default 512; smaller lowers the peak memory).
// --greedy: unconstrained decoding up to the first JSON object, as run_model.py; default: JSON-schema constrained.
// Everything is local; runs on the private set stay in eval/private/ (gitignored).
import Foundation
import MLX
import TuckCore
import TuckInference

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

func log(_ msg: String, terminator: String = "\n") {
    FileHandle.standardError.write(Data((msg + terminator).utf8))
}

struct Options {
    var model = ""
    var set = "all"
    var name: String?
    var greedy = false
    var limit: Int?
    var checkTokens: String?
    var files: [String] = []
    var memoryTest: String?
    var prefillStep: Int?

    static func parse() -> Options {
        var o = Options()
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--model": o.model = it.next() ?? ""
            case "--set": o.set = it.next() ?? ""
            case "--name": o.name = it.next()
            case "--greedy": o.greedy = true
            case "--limit": o.limit = it.next().flatMap { Int($0) }
            case "--check-tokens": o.checkTokens = it.next()
            case "--memory-test": o.memoryTest = it.next()
            case "--prefill-step": o.prefillStep = it.next().flatMap { Int($0) }
            case "--files": o.files = Array(it.map { $0 })
            default: fail("unknown argument: \(a)")
            }
        }
        guard !o.model.isEmpty, ["all", "private", "public", "holdout"].contains(o.set) else {
            fail("usage: tuck-name --model DIR [--set all|private|public|holdout] [--name NAME] [--greedy] [--limit N]"
                + " | --check-tokens FILE | --files <file>...")
        }
        return o
    }
}

struct RunRow: Encodable {
    var id: String
    var pred: NamingPrediction
    var modelPred: NamingPrediction
    var parseOk: Bool
    var raw: String
    var ms: Double
    var promptTokens: Int
    var genTokens: Int
    var complete: Bool
}

struct RunMeta: Encodable {
    var model: String
    var adapter: String?
    var name: String
    var promptVersion: String
    var chars: Int
    var lang: String
    var maxTokens: Int
    var think = false
    var answerPrefix: String
    var set: String
    var n: Int
    var date: String
    var machine = "arm64"
    var runtime = "mlx-swift-lm 3.33.0"
    var constrained: Bool
    var loadSec: Double
    var peakMemGB: Double
    var msP50: Double?
    var msP95: Double?
    var totalSec: Double
    var incomplete: Int
}

struct TokenLine: Decodable {
    var set: String
    var id: String
    var tokens: [Int]
}

struct FileResult: Encodable {
    var path: String
    var prediction: NamingPrediction
    var modelPrediction: NamingPrediction
    var downloadDate: Date?
    var extractMs: Double
    var nameMs: Double
    var complete: Bool
}

let o = Options.parse()
let eval = URL(fileURLWithPath: "eval")
let sets = o.set == "all" ? ["private", "public", "holdout"] : [o.set]
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
encoder.dateEncodingStrategy = .iso8601

func records(_ s: String) -> [ExtractRecord] {
    let url = eval.appendingPathComponent(s).appendingPathComponent("extracted.jsonl")
    do {
        return try ExtractRecord.load(url)
    } catch {
        fail("\(url.path): \(error)")
    }
}

func gb(_ bytes: UInt64) -> String { String(format: "%.2f GB", Double(bytes) / 1e9) }

if let path = o.memoryTest {
    let url = URL(fileURLWithPath: path)
    let input = NamingInput(metadata: FileMetadata(url: url), extracted: await TextExtractor().extract(url))
    print("start: footprint \(gb(ProcessMemory.footprintBytes))")
    let managed = try ManagedNamingModel(directory: URL(fileURLWithPath: o.model), idleTimeout: .seconds(2),
                                         prefillStepSize: o.prefillStep)
    for round in 1 ... 2 {
        let t0 = Date()
        let r = try await managed.name(input)
        print("round \(round): \(Int(Date().timeIntervalSince(t0) * 1000)) ms incl. load (naming \(Int(r.milliseconds)) ms),"
            + " footprint \(gb(ProcessMemory.footprintBytes)), MLX active \(gb(UInt64(Memory.activeMemory))),"
            + " peak \(gb(UInt64(Memory.peakMemory)))")
        let t1 = Date()
        _ = try await managed.name(input)
        print("  warm call: \(Int(Date().timeIntervalSince(t1) * 1000)) ms")
        try await Task.sleep(for: .seconds(4))
        print("  after idle: loaded \(await managed.isLoaded), footprint \(gb(ProcessMemory.footprintBytes)),"
            + " MLX active \(gb(UInt64(Memory.activeMemory))), cache \(gb(UInt64(Memory.cacheMemory)))")
    }
    print("loads: \(await managed.loadCount)")
    exit(0)
}

let model: MLXNamingModel
do {
    model = try await MLXNamingModel.load(from: URL(fileURLWithPath: o.model), constrained: !o.greedy,
                                          prefillStepSize: o.prefillStep)
} catch {
    fail("cannot load \(o.model): \(error)")
}
log("loaded \(model.descriptor.name) in \(String(format: "%.2f", model.loadSeconds)) s, "
    + (model.isConstrained ? "constrained" : "greedy"))

if let path = o.checkTokens {
    let want = (try? jsonLines(URL(fileURLWithPath: path), as: TokenLine.self)) ?? []
    guard !want.isEmpty else { fail("cannot read \(path)") }
    var inputs: [String: NamingInput] = [:]
    for s in Set(want.map(\.set)) {
        for r in records(s) { inputs["\(s)/\(r.id)"] = r.input }
    }
    var bad: [String] = []
    for w in want {
        guard let input = inputs["\(w.set)/\(w.id)"] else { fail("no record for \(w.set)/\(w.id)") }
        if await model.promptTokens(for: input) != w.tokens { bad.append("\(w.set)/\(w.id)") }
    }
    print("prompt tokens: \(want.count) checked, " + (bad.isEmpty ? "all identical" : "\(bad.count) differ: \(bad.prefix(10))"))
    exit(bad.isEmpty ? 0 : 1)
}

do {
    try await model.warmUp()
} catch {
    fail("warm-up failed: \(error)")
}

if !o.files.isEmpty {
    let extractor = TextExtractor()
    for f in o.files {
        let url = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
        let t0 = Date()
        let metadata = FileMetadata(url: url)
        let extracted = await extractor.extract(url)
        let extractMs = Date().timeIntervalSince(t0) * 1000
        do {
            let r = try await model.name(NamingInput(metadata: metadata, extracted: extracted))
            let line = FileResult(path: url.path, prediction: r.prediction, modelPrediction: r.modelPrediction,
                                  downloadDate: metadata.downloadDate, extractMs: extractMs.rounded(),
                                  nameMs: r.milliseconds.rounded(), complete: r.complete)
            print(String(decoding: try encoder.encode(line), as: UTF8.self))
        } catch {
            log("\(url.lastPathComponent): \(error)")
        }
    }
    exit(0)
}

let name = o.name ?? model.descriptor.name + (o.greedy ? "-swift-greedy" : "-swift")
    + (o.prefillStep.map { "-prefill\($0)" } ?? "")
for s in sets {
    var recs = records(s)
    if let n = o.limit { recs = Array(recs.prefix(n)) }
    let runs = eval.appendingPathComponent(s).appendingPathComponent("runs")
    try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
    let out = runs.appendingPathComponent("\(name).jsonl")
    FileManager.default.createFile(atPath: out.path, contents: nil)
    guard let handle = FileHandle(forWritingAtPath: out.path) else { fail("cannot write \(out.path)") }
    Memory.peakMemory = 0  // resets the peak
    let tSet = Date()
    var ms: [Double] = []
    var incomplete = 0
    for (i, r) in recs.enumerated() {
        let input = r.input
        let res: NamingResult
        do {
            res = try await model.name(input)
        } catch {
            fail("\(s)/\(r.id): \(error)")
        }
        ms.append(res.milliseconds)
        if !res.complete { incomplete += 1 }
        let row = RunRow(id: r.id, pred: res.prediction, modelPred: res.modelPrediction, parseOk: res.parseOk,
                         raw: res.raw, ms: (res.milliseconds * 10).rounded() / 10, promptTokens: res.promptTokens,
                         genTokens: res.generatedTokens, complete: res.complete)
        handle.write(try encoder.encode(row) + Data("\n".utf8))
        log("\r\(s) \(i + 1)/\(recs.count)  \(String(format: "%6.0f", res.milliseconds)) ms", terminator: "")
    }
    try handle.close()
    log("")
    ms.sort()
    let d = model.descriptor
    let meta = RunMeta(
        model: o.model, name: name, promptVersion: d.promptVersion, chars: d.maxChars, lang: d.userLanguage,
        maxTokens: d.maxTokens, answerPrefix: d.answerPrefix, set: s, n: recs.count,
        date: ISO8601DateFormatter().string(from: Date()), constrained: model.isConstrained,
        loadSec: (model.loadSeconds * 100).rounded() / 100,
        peakMemGB: Double(Memory.peakMemory) / 1e9, msP50: ms.isEmpty ? nil : ms[ms.count / 2],
        msP95: ms.isEmpty ? nil : ms[max(0, Int(Double(ms.count) * 0.95) - 1)],
        totalSec: (Date().timeIntervalSince(tSet) * 10).rounded() / 10, incomplete: incomplete)
    let metaEncoder = JSONEncoder()
    metaEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try (metaEncoder.encode(meta) + Data("\n".utf8)).write(to: runs.appendingPathComponent("\(name).meta.json"))
    log("\(s): \(out.path)  p50 \(meta.msP50.map { String(format: "%.0f", $0) } ?? "-") ms, "
        + "peak \(String(format: "%.2f", meta.peakMemGB)) GB, incomplete \(incomplete)")
}
