import Foundation

// Swift port of eval/tools/naming.py: what the naming model sees (`renderInput`), how its answer is read
// (`parseOutput`) and the deterministic rules applied on top (`applyRules`). The model was trained and measured on the
// Python version, so this must produce byte-identical results – eval/tools/contract_parity.py checks it on every
// eval and training record. Python semantics are kept on purpose: lengths and cuts count Unicode scalars (code
// points), whitespace is Python's `str.isspace`, URL handling follows `urllib.parse`.

/// The naming-model contract shared with the Python tools (naming-contract.json): docType vocabulary, prompts,
/// output limits and the data of the deterministic rules. The keys and prompts are trained into the model weights.
public struct NamingContract: Sendable, Decodable {
    public struct DocType: Sendable, Decodable {
        public var key: String
        public var description: String
    }

    public var defaultPromptVersion: String
    public var docTypes: [DocType]
    public var docTypeAliases: [String: String]
    public var skipDocTypes: Set<String>
    public var languageNames: [String: String]
    public var prompts: [String: String]
    public var maxTitle: Int
    public var maxIssuer: Int
    public var slideExtensions: Set<String>
    public var issuerGenericWords: Set<String>
    /// acronym (folded) → folded fragments of its full name
    public var issuerAliases: [String: [String]]

    public static let shared: NamingContract = {
        guard let url = Bundle.module.url(forResource: "naming-contract", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            fatalError("naming-contract.json is missing from the TuckCore bundle")
        }
        do {
            return try JSONDecoder().decode(NamingContract.self, from: data)
        } catch {
            fatalError("naming-contract.json: \(error)")
        }
    }()

    public var docTypeKeys: [String] { docTypes.map(\.key) }

    public func isDocType(_ key: String) -> Bool { docTypes.contains { $0.key == key } }

    /// The system prompt of a prompt version (nil if unknown). `userLanguage` only matters for v1/v2.
    public func systemPrompt(version: String? = nil, userLanguage: String = "hu") -> String? {
        guard let template = prompts[version ?? defaultPromptVersion] else { return nil }
        return template
            .replacingOccurrences(of: "${types}", with: docTypes.map { "- \($0.key): \($0.description)" }
                .joined(separator: "\n"))
            .replacingOccurrences(of: "${keys}", with: docTypeKeys.joined(separator: ", "))
            .replacingOccurrences(of: "${ulang}", with: languageNames[userLanguage] ?? userLanguage)
    }

    /// Output schema for constrained decoding; property order = generation order. Same text as Python's
    /// `json.dumps(naming.json_schema())`.
    public func jsonSchema() -> String {
        let types = docTypeKeys.map { "\"\($0)\"" }.joined(separator: ", ")
        func nullableString(_ max: Int) -> String {
            "{\"anyOf\": [{\"type\": \"string\", \"maxLength\": \(max)}, {\"type\": \"null\"}]}"
        }
        return "{\"type\": \"object\", \"properties\": {\"docType\": {\"enum\": [\(types)]}, "
            + "\"title\": \(nullableString(maxTitle)), \"issuer\": \(nullableString(maxIssuer))}, "
            + "\"required\": [\"docType\", \"title\", \"issuer\"], \"additionalProperties\": false}"
    }
}

/// What the naming model sees of a file.
public struct NamingInput: Sendable, Equatable {
    public var fileName: String
    /// `kMDItemWhereFroms` – only host + path reach the prompt (queries often carry signed tokens).
    public var whereFroms: [String]?
    public var isScreenshot: Bool
    /// `ExtractedText.kind` (pdf, docx, image…); nil when the file type is not supported.
    public var kind: String?
    public var pageCount: Int?
    /// Document metadata (title, subject, author, company).
    public var documentMetadata: [String: String]
    public var text: String

    public init(fileName: String, whereFroms: [String]? = nil, isScreenshot: Bool = false, kind: String? = nil,
                pageCount: Int? = nil, documentMetadata: [String: String] = [:], text: String = "") {
        self.fileName = fileName
        self.whereFroms = whereFroms
        self.isScreenshot = isScreenshot
        self.kind = kind
        self.pageCount = pageCount
        self.documentMetadata = documentMetadata
        self.text = text
    }

    public init(metadata: FileMetadata, extracted: ExtractedText?) {
        self.init(fileName: metadata.fileName, whereFroms: metadata.whereFroms, isScreenshot: metadata.isScreenshot,
                  kind: extracted?.kind, pageCount: extracted?.pageCount,
                  documentMetadata: extracted?.metadata ?? [:], text: extracted?.text ?? "")
    }
}

/// The model's structured answer. The file name is assembled from it by a template, not by the model.
public struct NamingPrediction: Sendable, Equatable, Codable {
    public var docType: String
    public var title: String?
    public var issuer: String?

    public init(docType: String, title: String? = nil, issuer: String? = nil) {
        self.docType = docType
        self.title = title
        self.issuer = issuer
    }

    public static let unreadable = NamingPrediction(docType: "other")

    /// Explicit nulls (the Python tools write them too).
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(docType, forKey: .docType)
        try c.encode(title, forKey: .title)
        try c.encode(issuer, forKey: .issuer)
    }
}

public enum Naming {
    /// Characters of extracted text in the prompt – the shipped models were trained and measured with 2000.
    public static let defaultMaxChars = 2000

    // MARK: - Input

    /// One file → the model's user message.
    public static func renderInput(_ x: NamingInput, maxChars: Int = defaultMaxChars) -> String {
        var lines = ["File name: \(cleanFileName(x.fileName))"]
        if let src = sourceForPrompt(x.whereFroms) {
            lines.append("Source: \(src)")
        }
        var kind = x.kind.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        if let n = x.pageCount, n != 0 {
            kind += ", \(n) pages"
        }
        lines.append("File type: \(kind)")
        let meta = ["title", "subject", "author", "company"].compactMap { k -> String? in
            guard let v = x.documentMetadata[k].map(Py.strip), !v.isEmpty else { return nil }
            return "\(k) \"\(v)\""
        }
        if !meta.isEmpty {
            lines.append("Document metadata: " + meta.joined(separator: "; "))
        }
        if x.isScreenshot {
            lines.append("Screenshot: yes")
        }
        let text = Py.strip(x.text)
        if text.isEmpty {
            lines.append("Text: (none)")
        } else {
            let long = text.unicodeScalars.count > maxChars
            let cut = long ? Py.prefix(text, maxChars) : text
            lines.append("Text\(long ? " (truncated)" : ""):\n\"\"\"\n\(cut)\n\"\"\"")
        }
        return lines.joined(separator: "\n")
    }

    // Browser duplicate suffixes: Chrome " (1)", Firefox "-1", right before the extension.
    private static let dupSuffix = try! NSRegularExpression(
        pattern: #"(?: \(\d+\)|-\d)(?=\.[A-Za-z0-9]{1,5}$)"#)

    /// Browser artefacts out: URL encoding, " (1)" / "-1" duplicate suffixes.
    public static func cleanFileName(_ name: String) -> String {
        var name = name
        if name.contains("%") || (name.contains("+") && !name.contains(" ")) {
            name = Py.unquote(name.replacingOccurrences(of: "+", with: " "))
        }
        let ns = name as NSString
        return dupSuffix.stringByReplacingMatches(in: name, range: NSRange(location: 0, length: ns.length),
                                                  withTemplate: "")
    }

    /// Host + path of the source URL; query and fragment dropped (they often carry signed tokens).
    public static func sourceForPrompt(_ whereFroms: [String]?) -> String? {
        guard var u = whereFroms?.first else { return nil }
        if u.hasPrefix("blob:") {
            u = String(u.unicodeScalars.dropFirst(5))
        }
        guard let (netloc, rawPath) = Py.urlsplit(u), !netloc.isEmpty else { return nil }
        var path = Py.unquote(rawPath)
        if path.unicodeScalars.count > 120 {
            path = Py.prefix(path, 120) + "…"
        }
        return netloc + path
    }

    // MARK: - Output

    /// Model text → (prediction, ok). Tolerates <think> blocks, code fences, trailing text.
    public static func parseOutput(_ raw: String) -> (NamingPrediction, ok: Bool) {
        let c = NamingContract.shared
        let s = Py.removeThinkBlocks(raw)
        var obj: [String: Any]?
        if let body = Py.outermostBraces(s) {
            obj = Py.jsonObject(body)
            if obj == nil, let flat = Py.firstFlatBraces(s) {
                obj = Py.jsonObject(flat)
            }
        }
        guard let obj else { return (.unreadable, false) }
        var dt = Py.strip(Py.truthyString(obj["docType"]) ?? "")
        dt = c.docTypeAliases[dt] ?? dt
        let ok = c.isDocType(dt)
        return (NamingPrediction(docType: ok ? dt : "other", title: nullable(obj["title"]),
                                 issuer: nullable(obj["issuer"])), ok)
    }

    static func nullable(_ v: Any?) -> String? {
        guard let s = Py.str(v).map(Py.strip) else { return nil }
        return s.isEmpty || ["null", "none", "n/a"].contains(s.lowercased()) ? nil : s
    }

    // MARK: - Rules

    /// Deterministic overrides applied regardless of the model. `maxChars` must match the input the model saw: the
    /// issuer must be grounded in that.
    public static func applyRules(_ pred: NamingPrediction, input x: NamingInput,
                                  maxChars: Int = defaultMaxChars) -> NamingPrediction {
        let c = NamingContract.shared
        var out = pred
        out.docType = c.docTypeAliases[out.docType] ?? out.docType
        if x.isScreenshot {
            out.docType = "screenshot"
            out.issuer = nil
        }
        if c.slideExtensions.contains(Py.suffix(x.fileName).lowercased()) {
            out.docType = "presentation"
        }
        if c.skipDocTypes.contains(out.docType) {
            out.title = nil
            out.issuer = nil
            return out
        }
        if let issuer = out.issuer, !issuer.isEmpty, !issuerGrounded(issuer, in: renderInput(x, maxChars: maxChars)) {
            out.issuer = nil
        }
        if let t = out.title {
            out.title = capTitle(t, maxTitle: c.maxTitle)
        }
        return out
    }

    /// A title that reaches the length cap was cut there (constrained decoding closes the string at maxLength): back
    /// to the last word boundary, so the name does not end mid-word. Mirrors naming.py `cap_title`.
    static func capTitle(_ t: String, maxTitle: Int) -> String {
        let u = Array(t.unicodeScalars)
        guard u.count >= maxTitle else { return t }
        var head = Array(u[..<maxTitle])
        if !(u.count > maxTitle && Py.isSpace(u[maxTitle])), let i = head.lastIndex(where: Py.isSpace),
           i >= maxTitle / 2 {
            head = Array(head[..<i])
        }
        let s = String(String.UnicodeScalarView(head))
        return Py.rstrip(Py.rstrip(Py.rstrip(s), chars: ",;:–—-/("))
    }

    /// Lower case without accents (ő → o), for lenient matching.
    public static func fold(_ s: String) -> String {
        let d = s.lowercased().decomposedStringWithCompatibilityMapping
        var out = String.UnicodeScalarView()
        out.append(contentsOf: d.unicodeScalars.filter { $0.properties.canonicalCombiningClass == .notReordered })
        return String(out)
    }

    /// A small model readily "recognises" an issuer that the file never mentions, so an issuer is kept only if the
    /// model's input mentions it. Generic words of an organization's name need not appear; well-known acronyms count
    /// as mentioned when their full name is.
    public static func issuerGrounded(_ issuer: String, in haystack: String) -> Bool {
        let c = NamingContract.shared
        let hay = Array(fold(haystack).utf8)
        let words = Set(asciiWords(hay))
        let squashed = hay.filter(isASCIIAlnum)

        func seen(_ t: [UInt8]) -> Bool {
            if words.contains(t) { return true }
            if t.count >= 4, contains(squashed, t) || words.contains(where: { $0.starts(with: t) }) {
                return true  // inflected: "Telekomtól"; hosts and file names: "mvm.hu"
            }
            let key = String(decoding: t, as: UTF8.self)
            return (c.issuerAliases[key] ?? []).contains { contains(hay, Array($0.utf8)) }
        }

        return asciiWords(Array(fold(issuer).utf8))
            .filter { !c.issuerGenericWords.contains(String(decoding: $0, as: UTF8.self)) }
            .allSatisfy(seen)
    }

    // Folded text is matched on its UTF-8 bytes: the patterns are ASCII, and ASCII bytes never occur inside a
    // multi-byte sequence, so byte matching equals Python's code-point matching (no grapheme or canonical-equivalence
    // surprises of Swift's String comparison).
    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }

    /// `re.findall(r"[a-z0-9]+", s)`
    private static func asciiWords(_ s: [UInt8]) -> [[UInt8]] {
        s.split(whereSeparator: { !isASCIIAlnum($0) }).map(Array.init)
    }

    private static func contains(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard needle.count <= hay.count else { return false }
        for i in 0 ... hay.count - needle.count where hay[i] == needle[0] {
            if hay[i ..< i + needle.count].elementsEqual(needle) { return true }
        }
        return false
    }
}

/// Python semantics the contract depends on.
enum Py {
    /// `str.isspace`
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09 ... 0x0D, 0x1C ... 0x20, 0x85, 0xA0, 0x1680, 0x2000 ... 0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
             0x3000:
            return true
        default:
            return false
        }
    }

    static func strip(_ s: String) -> String {
        let u = s.unicodeScalars
        guard let a = u.firstIndex(where: { !isSpace($0) }), let b = u.lastIndex(where: { !isSpace($0) }) else {
            return ""
        }
        return String(u[a ... b])
    }

    static func rstrip(_ s: String) -> String {
        let u = s.unicodeScalars
        guard let b = u.lastIndex(where: { !isSpace($0) }) else { return "" }
        return String(u[...b])
    }

    /// `s.rstrip(chars)`
    static func rstrip(_ s: String, chars: String) -> String {
        let set = Set(chars.unicodeScalars)
        let u = s.unicodeScalars
        guard let b = u.lastIndex(where: { !set.contains($0) }) else { return "" }
        return String(u[...b])
    }

    /// `s[:n]` – the first n code points.
    static func prefix(_ s: String, _ n: Int) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.prefix(n)))
    }

    /// `PurePath(name).suffix`
    static func suffix(_ name: String) -> String {
        let u = Array(name.unicodeScalars)
        guard let i = u.lastIndex(of: "."), i > 0, i < u.count - 1 else { return "" }
        var v = String.UnicodeScalarView()
        v.append(contentsOf: u[i...])
        return String(v)
    }

    /// `urllib.parse.unquote`: ASCII runs are percent-decoded to bytes and read as UTF-8 (invalid → U+FFFD);
    /// non-ASCII characters are kept as they are.
    static func unquote(_ s: String) -> String {
        guard s.contains("%") else { return s }
        var out = String.UnicodeScalarView()
        var run: [UInt8] = []
        func flush() {
            guard !run.isEmpty else { return }
            var bytes: [UInt8] = []
            var i = 0
            while i < run.count {
                if run[i] == UInt8(ascii: "%"), let h = hex(run, i + 1) {
                    bytes.append(h)
                    i += 3
                } else {
                    bytes.append(run[i])
                    i += 1
                }
            }
            out.append(contentsOf: String(decoding: bytes, as: UTF8.self).unicodeScalars)
            run.removeAll()
        }
        for u in s.unicodeScalars {
            if u.isASCII {
                run.append(UInt8(u.value))
            } else {
                flush()
                out.append(u)
            }
        }
        flush()
        return String(out)
    }

    /// Two hex digits at `i` → byte.
    private static func hex(_ b: [UInt8], _ i: Int) -> UInt8? {
        guard i + 1 < b.count, let hi = hexDigit(b[i]), let lo = hexDigit(b[i + 1]) else { return nil }
        return hi << 4 | lo
    }

    private static func hexDigit(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30 ... 0x39: c - 0x30
        case 0x41 ... 0x46: c - 0x41 + 10
        case 0x61 ... 0x66: c - 0x61 + 10
        default: nil
        }
    }

    /// `urllib.parse.urlsplit` → (netloc, path); nil where Python raises ValueError.
    static func urlsplit(_ url: String) -> (netloc: String, path: String)? {
        var u = Array(url.unicodeScalars.drop(while: { $0.value <= 0x20 }))
        u.removeAll { $0 == "\t" || $0 == "\r" || $0 == "\n" }
        if let i = u.firstIndex(of: ":"), i > 0, u[0].isASCII, u[0].properties.isAlphabetic,
           u[..<i].allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0" ... "9").contains($0)
                   || $0 == "+" || $0 == "-" || $0 == ".") }) {
            u = Array(u[(i + 1)...])
        }
        var netloc: [Unicode.Scalar] = []
        if u.count >= 2, u[0] == "/", u[1] == "/" {
            let end = u[2...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? u.count
            netloc = Array(u[2 ..< end])
            u = Array(u[end...])
            if netloc.contains("[") != netloc.contains("]") { return nil }  // "Invalid IPv6 URL"
        }
        if let i = u.firstIndex(of: "#") { u = Array(u[..<i]) }
        if let i = u.firstIndex(of: "?") { u = Array(u[..<i]) }
        func str(_ a: [Unicode.Scalar]) -> String {
            var v = String.UnicodeScalarView()
            v.append(contentsOf: a)
            return String(v)
        }
        return (str(netloc), str(u))
    }

    /// `re.sub(r"<think>.*?</think>", "", s, flags=re.S)`
    static func removeThinkBlocks(_ s: String) -> String {
        var out = ""
        var rest = Substring(s)
        while let open = rest.range(of: "<think>", options: .literal),
              let close = rest[open.upperBound...].range(of: "</think>", options: .literal) {
            out += rest[..<open.lowerBound]
            rest = rest[close.upperBound...]
        }
        return out + rest
    }

    /// `re.search(r"\{.*\}", s, re.S)` – first "{" to the last "}" after it.
    static func outermostBraces(_ s: String) -> String? {
        let u = s.unicodeScalars
        guard let a = u.firstIndex(of: "{"), let b = u.lastIndex(of: "}"), a < b else { return nil }
        return String(u[a ... b])
    }

    /// `re.search(r"\{[^{}]*\}", s, re.S)`
    static func firstFlatBraces(_ s: String) -> String? {
        let u = s.unicodeScalars
        var i = u.startIndex
        while let a = u[i...].firstIndex(of: "{") {
            let after = u.index(after: a)
            guard let b = u[after...].firstIndex(where: { $0 == "{" || $0 == "}" }) else { return nil }
            if u[b] == "}" { return String(u[a ... b]) }
            i = b
        }
        return nil
    }

    static func jsonObject(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }

    /// `str(v)` for JSON values; nil for null/missing.
    static func str(_ v: Any?) -> String? {
        switch v {
        case nil, is NSNull:
            return nil
        case let s as String:
            return s
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "True" : "False" }
            return n.stringValue
        default:
            return String(describing: v!)
        }
    }

    /// `str(v or "")`
    static func truthyString(_ v: Any?) -> String? {
        switch v {
        case let s as String: return s
        case let n as NSNumber: return n.doubleValue == 0 ? nil : str(n)
        default: return str(v)
        }
    }
}
