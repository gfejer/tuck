import Compression
import Foundation

// Office Open XML (docx/pptx/xlsx) reading without external processes or dependencies:
// a minimal ZIP reader (central directory + raw deflate) + XMLParser.

extension Data {
    fileprivate func u16(_ o: Int) -> Int { Int(self[startIndex + o]) | Int(self[startIndex + o + 1]) << 8 }
    fileprivate func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
}

struct Zip {
    struct Entry { let method: Int, compSize: Int, size: Int, offset: Int }
    let data: Data
    let entries: [String: Entry]

    init?(_ url: URL) {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count >= 22 else { return nil }
        // End of Central Directory, searched from the end (up to 64 KB of comment may follow it)
        var eocd = d.count - 22
        while eocd >= max(0, d.count - 22 - 65535), d.u32(eocd) != 0x06054B50 { eocd -= 1 }
        guard eocd >= 0, d.u32(eocd) == 0x06054B50 else { return nil }
        var p = d.u32(eocd + 16)
        var es: [String: Entry] = [:]
        for _ in 0 ..< d.u16(eocd + 10) {
            guard p + 46 <= d.count, d.u32(p) == 0x02014B50 else { return nil }
            let nl = d.u16(p + 28)
            guard p + 46 + nl <= d.count else { return nil }
            let name = String(decoding: d[d.startIndex + p + 46 ..< d.startIndex + p + 46 + nl], as: UTF8.self)
            es[name] = Entry(method: d.u16(p + 10), compSize: d.u32(p + 20), size: d.u32(p + 24), offset: d.u32(p + 42))
            p += 46 + nl + d.u16(p + 30) + d.u16(p + 32)
        }
        data = d; entries = es
    }

    /// The entry's content; `limit`: only its first bytes (a 3D model's XML can be hundreds of megabytes).
    func read(_ name: String, limit: Int = .max) -> Data? {
        guard let e = entries[name], e.offset + 30 <= data.count, data.u32(e.offset) == 0x04034B50 else { return nil }
        let start = e.offset + 30 + data.u16(e.offset + 26) + data.u16(e.offset + 28)
        guard start + e.compSize <= data.count else { return nil }
        let comp = data[data.startIndex + start ..< data.startIndex + start + e.compSize]
        switch e.method {
        case 0: return Data(comp.prefix(limit))
        case 8:
            let size = min(e.size, limit)
            guard size > 0 else { return Data() }
            guard !comp.isEmpty else { return nil }
            var out = Data(count: size)
            let n = out.withUnsafeMutableBytes { dst in
                comp.withUnsafeBytes { s in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                              s.bindMemory(to: UInt8.self).baseAddress!, comp.count, nil, COMPRESSION_ZLIB)
                }
            }
            return n == size ? out : nil
        default: return nil
        }
    }
}

final class XMLScan: NSObject, XMLParserDelegate {
    var onStart: (String, [String: String]) -> Void = { _, _ in }
    var onEnd: (String) -> Void = { _ in }
    var onText: (String) -> Void = { _ in }
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) { onStart(e, attributes) }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { onEnd(e) }
    func parser(_ p: XMLParser, foundCharacters s: String) { onText(s) }
    func run(_ d: Data) { let p = XMLParser(data: d); p.delegate = self; p.parse() }
}

enum OOXML {
    /// Text from `text` elements, paragraph break at the end of each `para` (docx: w:t/w:p, pptx: a:t/a:p, xlsx: t/si).
    static func text(_ d: Data, text: String, para: String) -> String {
        var out = "", inText = false
        let s = XMLScan()
        s.onStart = { n, _ in
            if n == text { inText = true } else if n == "w:tab" || n == "a:tab" { out += " " } else if n.hasSuffix(":br") { out += "\n" }
        }
        s.onEnd = { n in if n == text { inText = false } else if n == para { out += "\n" } }
        s.onText = { if inText { out += $0 } }
        s.run(d)
        return out
    }

    static func metadata(_ z: Zip) -> [String: String] {
        var meta: [String: String] = [:]
        let wanted = ["dc:title": "title", "dc:subject": "subject", "dc:creator": "author",
                      "cp:lastModifiedBy": "lastModifiedBy", "Company": "company", "Application": "application"]
        for file in ["docProps/core.xml", "docProps/app.xml"] {
            guard let d = z.read(file) else { continue }
            var cur: String?, buf = ""
            let s = XMLScan()
            s.onStart = { n, _ in if wanted[n] != nil { cur = n; buf = "" } }
            s.onText = { if cur != nil { buf += $0 } }
            s.onEnd = { n in
                guard n == cur, let key = wanted[n] else { return }
                let v = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { meta[key] = v }
                cur = nil
            }
            s.run(d)
        }
        return meta
    }

    /// Slide order from presentation.xml sldIdLst + rels (after reordering, slideN.xml numbering is not the order!).
    static func slideOrder(_ z: Zip) -> [String] {
        let numeric = z.entries.keys.filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let rels = z.read("ppt/_rels/presentation.xml.rels"), let pres = z.read("ppt/presentation.xml") else { return numeric }
        var targets: [String: String] = [:]
        let a = XMLScan()
        a.onStart = { n, at in if n == "Relationship", let id = at["Id"], let t = at["Target"] { targets[id] = t } }
        a.run(rels)
        var ids: [String] = []
        let b = XMLScan()
        b.onStart = { n, at in if n == "p:sldId", let id = at["r:id"] { ids.append(id) } }
        b.run(pres)
        let paths = ids.compactMap { targets[$0] }.map { $0.hasPrefix("/") ? String($0.dropFirst()) : "ppt/" + $0 }
        return paths.isEmpty ? numeric : paths
    }
}
