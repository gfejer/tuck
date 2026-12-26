import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Cleaned text extracted from a file, used for naming.
public struct ExtractedText: Sendable, Codable, Equatable {
    /// One extraction step (page, slide batch, docx part, embedded image…).
    public struct Part: Sendable, Codable, Equatable {
        public enum Method: String, Sendable, Codable { case text, ocr }
        public var label: String
        public var method: Method
        public var chars: Int
        public var ms: Double
    }

    /// pdf, image, docx, pptx, xlsx, doc, rtf, odt, html, txt
    public var kind: String
    /// Cleaned text (see `TextCleaner`), truncated to `maxChars`.
    public var text: String
    public var parts: [Part] = []
    /// Document metadata (PDF Info / docProps): title, author, subject, creator, producer, company…
    public var metadata: [String: String] = [:]
    /// PDF: total page count; pptx: number of slides.
    public var pageCount: Int?
    public var latin1Fixed = false
    public var truncated = false
    public var ms: Double = 0
    public var error: String?

    public var usedOCR: Bool { parts.contains { $0.method == .ocr } }

    /// Enough text to tell what the file is. Below this the model has little more than the file name to go on, and
    /// the name it gives says nothing ("Document - 2026-11-30"): such files are left as they are.
    public var isReadable: Bool { TextStats(text).letters >= Self.minimumLetters }

    public static let minimumLetters = 20
}

public struct TextExtractor: Sendable {
    /// Number of PDF pages / embedded images to process – the first 3 are enough for naming.
    public var maxPages = 3
    /// Upper limit of the output text (characters).
    public var maxChars = 20_000

    public init(maxPages: Int = 3, maxChars: Int = 20_000) {
        self.maxPages = maxPages
        self.maxChars = maxChars
    }

    /// The extracted text for supported file types, otherwise `nil`.
    public func extract(_ url: URL) async -> ExtractedText? {
        let t0 = ContinuousClock.now
        guard var r = await extractRaw(url) else { return nil }
        let cleaned = TextCleaner.clean(r.raw.joined(separator: "\n\n"))
        var out = r.result
        out.latin1Fixed = cleaned.latin1Fixed
        out.text = cleaned.text
        if out.text.count > maxChars {
            out.text = String(out.text.prefix(maxChars))
            out.truncated = true
        }
        out.ms = ms(since: t0)
        r.result = out
        return out
    }

    // MARK: - Internals

    private struct Raw {
        var result: ExtractedText
        var raw: [String] = []

        init(kind: String) { result = ExtractedText(kind: kind, text: "") }

        mutating func add(_ label: String, _ method: ExtractedText.Part.Method, _ text: String, ms: Double) {
            raw.append(text)
            result.parts.append(.init(label: label, method: method, chars: TextStats(text).chars, ms: ms))
        }
    }

    private func extractRaw(_ url: URL) async -> Raw? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "docx", "docm", "dotx": return await extractOOXML(url, kind: "docx")
        case "pptx", "ppsx", "potx": return await extractOOXML(url, kind: "pptx")
        case "xlsx", "xlsm": return await extractOOXML(url, kind: "xlsx")
        case "doc": return extractAttributed(url, type: .docFormat, kind: "doc")
        case "rtf": return extractAttributed(url, type: .rtf, kind: "rtf")
        case "odt": return extractAttributed(url, type: .openDocument, kind: "odt")
        // NSAttributedString(.html) spins up WebKit (~2 s) → simple custom extraction
        case "html", "htm": return extractHTML(url)
        default: break
        }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .pdf) { return await extractPDF(url) }
        if type.conforms(to: .image), !type.conforms(to: .svg) { return await extractImage(url) }
        if type.conforms(to: .plainText) { return extractPlain(url) }
        return nil
    }

    // MARK: PDF – per-page choice between text layer and OCR

    /// Title, author, subject, creator and producer from the PDF Info dictionary, read through CoreGraphics:
    /// `PDFDocument.documentAttributes` raises an Objective-C exception (which Swift cannot catch, so the process
    /// dies) when the dictionary has a malformed entry – seen on real web PDFs.
    static func pdfInfo(_ doc: PDFDocument) -> [String: String] {
        guard let info = doc.documentRef?.info else { return [:] }
        var out: [String: String] = [:]
        for (key, label) in [("Title", "title"), ("Author", "author"), ("Subject", "subject"), ("Creator", "creator"),
                             ("Producer", "producer")] {
            var s: CGPDFStringRef?
            guard CGPDFDictionaryGetString(info, key, &s), let s, let text = CGPDFStringCopyTextString(s) else { continue }
            let v = trimMeta(text as String)
            if !v.isEmpty { out[label] = v }
        }
        return out
    }

    private func extractPDF(_ url: URL) async -> Raw {
        var r = Raw(kind: "pdf")
        guard let doc = PDFDocument(url: url) else { r.result.error = "cannot open"; return r }
        if doc.isLocked { r.result.error = "password protected"; return r }
        for (k, v) in Self.pdfInfo(doc) { r.result.metadata[k] = v }
        r.result.pageCount = doc.pageCount
        var pages: [(PDFPage, String, Double)] = []
        for i in 0 ..< min(doc.pageCount, maxPages) {
            guard let page = doc.page(at: i) else { continue }
            let tp = ContinuousClock.now
            let text = page.string ?? ""
            pages.append((page, text, ms(since: tp)))
        }
        // Old TeX text layer with split accents that `TextCleaner` cannot join back (the accent glyphs are missing):
        // decided for the whole document (a short page alone is not enough evidence), then every page is OCRed –
        // the text is vector glyphs, so the page has no image.
        let joined = TextCleaner.joinSpacingAccents(pages.map(\.1).joined(separator: "\n"))
        let splitAccents = TextStats.looksSplitAccents(joined)
        for (i, (page, text, textMs)) in pages.enumerated() {
            // Bad text layer (empty, garbage, scanner stamp) + the page has an image → OCR.
            // An empty page without images is not OCRed (it really is empty).
            let bad = TextStats(text).looksBad && page.pageRef.map { Self.pageImageCount($0) > 0 } == true
            if bad || splitAccents, let cg = page.pageRef, let img = Self.render(cg) {
                let to = ContinuousClock.now
                let o = (try? await OCR.recognize(img)) ?? ""
                r.add("p\(i + 1)", .ocr, o, ms: ms(since: to))
            } else {
                r.add("p\(i + 1)", .text, text, ms: textMs)
            }
        }
        return r
    }

    /// Number of image XObjects on the page (also looks inside Form XObjects).
    static func pageImageCount(_ page: CGPDFPage) -> Int {
        var res: CGPDFDictionaryRef?
        guard let d = page.dictionary, CGPDFDictionaryGetDictionary(d, "Resources", &res), let res else { return 0 }
        return imageCount(res)
    }

    private static func imageCount(_ res: CGPDFDictionaryRef, depth: Int = 0) -> Int {
        var xo: CGPDFDictionaryRef?
        guard depth < 3, CGPDFDictionaryGetDictionary(res, "XObject", &xo), let xo else { return 0 }
        var n = 0
        CGPDFDictionaryApplyBlock(xo, { _, obj, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(obj, .stream, &stream), let stream, let sd = CGPDFStreamGetDictionary(stream) else { return true }
            var sub: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(sd, "Subtype", &sub), let sub else { return true }
            switch String(cString: sub) {
            case "Image": n += 1
            case "Form":
                var r: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(sd, "Resources", &r), let r { n += imageCount(r, depth: depth + 1) }
            default: break
            }
            return true
        }, nil)
        return n
    }

    /// Rasterizes a page for OCR (~200 dpi, longer side max. 4000 px), honoring /Rotate.
    static func render(_ page: CGPDFPage, dpi: CGFloat = 200) -> CGImage? {
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let (wPt, hPt) = rotated ? (box.height, box.width) : (box.width, box.height)
        let s = min(dpi / 72, 4000 / max(wPt, hPt))
        let (w, h) = (Int(wPt * s), Int(hPt * s))
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: s, y: s)
        ctx.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: wPt, height: hPt),
                                                 rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }

    // MARK: Image

    private func extractImage(_ url: URL) async -> Raw {
        var r = Raw(kind: "image")
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { r.result.error = "unreadable"; return r }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init) ?? .up
        r.result.metadata["pixelSize"] = "\(img.width)x\(img.height)"
        let t = ContinuousClock.now
        do {
            r.add("ocr", .ocr, try await OCR.recognize(img, orientation: orientation), ms: ms(since: t))
        } catch { r.result.error = "OCR: \(error)" }
        return r
    }

    // MARK: Office Open XML

    private func extractOOXML(_ url: URL, kind: String) async -> Raw {
        var r = Raw(kind: kind)
        guard let z = Zip(url) else { r.result.error = "not a ZIP / corrupt"; return r }
        r.result.metadata = OOXML.metadata(z)
        let t = ContinuousClock.now
        switch kind {
        case "docx":
            // headers/footers often hold the company/institution name
            let hf = z.entries.keys.filter { $0.hasPrefix("word/header") || $0.hasPrefix("word/footer") }.sorted()
            for f in hf + ["word/document.xml"] {
                guard let d = z.read(f) else { continue }
                r.add(f, .text, OOXML.text(d, text: "w:t", para: "w:p"), ms: ms(since: t))
            }
        case "pptx":
            let order = OOXML.slideOrder(z)
            r.result.pageCount = order.count
            var all = ""
            for (i, p) in order.enumerated() {
                guard let d = z.read(p) else { continue }
                all += "[Slide \(i + 1)]\n" + OOXML.text(d, text: "a:t", para: "a:p") + "\n"
            }
            r.add("slides", .text, all, ms: ms(since: t))
        case "xlsx":
            // headers and labels are enough; numbers/formulas are not needed
            if let d = z.read("xl/sharedStrings.xml") {
                r.add("sharedStrings", .text, OOXML.text(d, text: "t", para: "si"), ms: ms(since: t))
            }
            // Files written by scripts and some exporters (e.g. openpyxl) keep strings inline in the sheets
            // (<c t="inlineStr"><is><t>…</t></is></c>) and have no shared strings.
            if TextStats(r.raw.joined()).chars < 30 {
                let sheets = z.entries.keys.filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
                    .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
                for s in sheets.prefix(maxPages) {
                    guard let d = z.read(s) else { continue }
                    r.add(s, .text, OOXML.text(d, text: "t", para: "is"), ms: ms(since: t))
                }
            }
        default: break
        }
        // docx/pptx without text: often pasted scanned pages → OCR the embedded images.
        if kind != "xlsx", TextStats(r.raw.joined()).chars < 30 {
            let prefix = kind == "docx" ? "word/media/" : "ppt/media/"
            let media = z.entries.keys
                .filter { $0.hasPrefix(prefix) && UTType(filenameExtension: ($0 as NSString).pathExtension)?.conforms(to: .image) == true }
                .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
            for m in media.prefix(maxPages) {
                let to = ContinuousClock.now
                guard let d = z.read(m), let src = CGImageSourceCreateWithData(d as CFData, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
                r.add(m, .ocr, (try? await OCR.recognize(img)) ?? "", ms: ms(since: to))
            }
        }
        return r
    }

    // MARK: Other formats

    private func extractAttributed(_ url: URL, type: NSAttributedString.DocumentType, kind: String) -> Raw {
        var r = Raw(kind: kind)
        let t = ContinuousClock.now
        var attrs: NSDictionary?
        do {
            let a = try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: &attrs)
            r.add("attributedString", .text, a.string, ms: ms(since: t))
            for (k, label) in [(NSAttributedString.DocumentAttributeKey.title, "title"), (.author, "author"), (.company, "company")] {
                // old .doc: fields are NUL-padded ("Title\0")
                if let v = (attrs?[k] as? String).map(Self.trimMeta), !v.isEmpty { r.result.metadata[label] = v }
            }
        } catch { r.result.error = error.localizedDescription }
        return r
    }

    private func extractPlain(_ url: URL) -> Raw {
        var r = Raw(kind: "txt")
        let t = ContinuousClock.now
        guard let d = try? Data(contentsOf: url) else { r.result.error = "unreadable"; return r }
        // UTF-8, otherwise the system's guess (it reads Latin-2 as Latin-1 → the õ/û fix rescues it)
        r.add("plain", .text, Self.decode(d, url: url), ms: ms(since: t))
        return r
    }

    private func extractHTML(_ url: URL) -> Raw {
        var r = Raw(kind: "html")
        let t = ContinuousClock.now
        guard let d = try? Data(contentsOf: url) else { r.result.error = "unreadable"; return r }
        let (title, body) = HTMLText.extract(Self.decode(d, url: url))
        if let title { r.result.metadata["title"] = title }
        r.add("html", .text, body, ms: ms(since: t))
        return r
    }

    static func trimMeta(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }

    private static func decode(_ d: Data, url: URL) -> String {
        if let s = String(data: d, encoding: .utf8) { return s }
        var enc = String.Encoding.isoLatin1
        return (try? String(contentsOf: url, usedEncoding: &enc)) ?? String(data: d, encoding: .isoLatin1) ?? ""
    }
}

/// Simple HTML → text: `<title>`, strips script/style and tags, decodes common entities.
enum HTMLText {
    static func extract(_ html: String) -> (title: String?, text: String) {
        let title = html.firstMatch(of: /(?is)<title[^>]*>(.*?)<\/title>/).map { unescape(String($0.output.1)) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        var s = html.replacing(/(?is)<(script|style|noscript|head)\b.*?<\/\1>/, with: "")
        s = s.replacing(/(?is)<!--.*?-->/, with: "")
        s = s.replacing(/(?i)<(br|\/p|\/div|\/li|\/h[1-6]|\/tr|\/title)\b[^>]*>/, with: "\n")
        s = s.replacing(/<[^>]*>/, with: " ")
        return (title, unescape(s))
    }

    static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—"]
        return s.replacing(/&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);/) { m in
            let e = String(m.output.1)
            if e.hasPrefix("#") {
                let hex = e.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
                let num = hex ? UInt32(e.dropFirst(2), radix: 16) : UInt32(e.dropFirst())
                return num.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(m.output.0)
            }
            return named[e] ?? String(m.output.0)
        }
    }
}

func ms(since t: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - t
    return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}
