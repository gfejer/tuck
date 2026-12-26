import AudioToolbox
import Foundation

/// Names for files other than documents, from what the file says about itself – no model, no guessing: the tags of a
/// song, the title page of an e-book, the content's name in a torrent. Nil: the file keeps its name.
public enum EmbeddedName {
    /// The proposed name without extension.
    public static func stem(for url: URL) -> String? {
        let current = (url.lastPathComponent as NSString).deletingPathExtension
        let proposed: String?
        switch url.pathExtension.lowercased() {
        case "epub":
            proposed = epub(url).flatMap { better(than: current, title: $0.title, creator: $0.creator, creatorFirst: false) }
        case "3mf":
            proposed = isCryptic(current) ? threeMFTitle(url) : nil
        case "torrent":
            proposed = isCryptic(current) ? torrentName(url).map(withoutKnownExtension) : nil
        case "iso":
            proposed = isCryptic(current) ? volumeLabel(url) : nil
        default:
            guard FileKind(url: url) == .audio else { return nil }
            proposed = audioTags(url).flatMap { better(than: current, title: $0.title, creator: $0.creator, creatorFirst: true) }
        }
        guard let clean = proposed.map(FileNamer.clean), !clean.isEmpty else { return nil }
        let short = clean.count > maxLength ? String(clean.prefix(maxLength)).trimmingCharacters(in: .whitespaces) + "…" : clean
        return Naming.fold(short) == Naming.fold(current) ? nil : short
    }

    static let maxLength = 120

    struct Tags: Equatable {
        var title: String?
        var creator: String?
    }

    /// "Artist - Title" for a song, "Title - Author" for a book. A name that already says both is kept, and a title
    /// alone replaces only a name that says nothing.
    static func better(than current: String, title: String?, creator: String?, creatorFirst: Bool) -> String? {
        guard let title = usable(title) else { return nil }
        guard let creator = usable(creator), Naming.fold(creator) != Naming.fold(title) else {
            return isCryptic(current) ? title : nil
        }
        let known = Set(words(current))
        if Set(words(title) + words(creator)).isSubset(of: known) { return nil }
        // the title may already name the artist ("Artist - Title" in the title tag)
        if Set(words(creator)).isSubset(of: Set(words(title))) { return title }
        return creatorFirst ? "\(creator) - \(title)" : "\(title) - \(creator)"
    }

    /// A tag that names something: not empty, not a placeholder, not the web address of the site it came from.
    static func usable(_ tag: String?) -> String? {
        guard let t = tag?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)), !t.isEmpty else { return nil }
        let f = Naming.fold(t)
        if f.contains("www.") || f.contains("http") || f.contains(/\.(com|net|org|info|ru|to|io)\b/) { return nil }
        if f.contains(/^(unknown|untitled|various artists|no title|n\/a)\b/) { return nil }
        if f.wholeMatch(of: /(track|audio|title|sav)[ _-]*\d*/) != nil { return nil }
        return t
    }

    static func words(_ s: String) -> [String] {
        Naming.fold(s).split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
    }

    /// The name says nothing about the content: a generic word ("download (3)", "track01"), only digits, a hash or a
    /// random identifier.
    public static func isCryptic(_ stem: String) -> Bool {
        let s = stem.replacing(/\s*\(\d+\)$/, with: "").trimmingCharacters(in: .whitespaces)
        let f = Naming.fold(s)
        if !f.contains(where: \.isLetter) { return true }
        let generic = /(download|file|untitled|unnamed|noname|document|model|object|part|track|audio|video|videoplayback|music|song|image|disk|disc|output|export|result|torrent|temp|new|data|index|get|attachment)[ _.-]*\d*/
        if f.wholeMatch(of: generic) != nil { return true }
        let compact = f.filter { !"-_{} ".contains($0) }
        if compact.count >= 8, compact.contains(where: \.isNumber), compact.allSatisfy(\.isHexDigit) { return true }
        // one long run that mixes letters and many digits: "aB3dE9x7Kq21LmZ8"
        let digits = s.count(where: \.isNumber)
        return s.count >= 16 && s.allSatisfy { $0.isLetter || $0.isNumber } && digits >= 3
            && s.contains(where: \.isUppercase) && s.contains(where: \.isLowercase)
    }

    static func withoutKnownExtension(_ name: String) -> String {
        FileKind(fileName: name) == nil ? name : (name as NSString).deletingPathExtension
    }

    // MARK: Readers

    /// Title and artist of any format Core Audio opens (ID3, iTunes, Vorbis comments…).
    static func audioTags(_ url: URL) -> Tags? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        var size = UInt32(MemoryLayout<CFDictionary?>.size)
        var info: Unmanaged<CFDictionary>?
        guard AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info) == noErr,
              let d = info?.takeRetainedValue() as? [String: Any] else { return nil }
        return Tags(title: d[kAFInfoDictionary_Title] as? String, creator: d[kAFInfoDictionary_Artist] as? String)
    }

    /// Title and first author from the e-book's package file.
    static func epub(_ url: URL) -> Tags? {
        guard let z = Zip(url), let container = z.read("META-INF/container.xml") else { return nil }
        var opf: String?
        let c = XMLScan()
        c.onStart = { n, a in if n.hasSuffix("rootfile"), opf == nil { opf = a["full-path"] } }
        c.run(container)
        guard let opf, let package = z.read(opf) else { return nil }
        var tags = Tags(), field: String?, text = ""
        let s = XMLScan()
        s.onStart = { n, _ in if n == "dc:title" || n == "dc:creator" { field = n; text = "" } }
        s.onText = { if field != nil { text += $0 } }
        s.onEnd = { n in
            guard n == field else { return }
            let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if n == "dc:title", tags.title == nil { tags.title = v }
            if n == "dc:creator", tags.creator == nil { tags.creator = v }
            field = nil
        }
        s.run(package)
        return tags
    }

    /// `<metadata name="Title">` at the start of a 3MF's model file.
    static func threeMFTitle(_ url: URL) -> String? {
        guard let d = Zip(url)?.read("3D/3dmodel.model", limit: 64 * 1024) else { return nil }
        let xml = String(decoding: d, as: UTF8.self)
        guard let m = xml.firstMatch(of: /<metadata\s+name="Title"[^>]*>([^<]*)</) else { return nil }
        return usable(HTMLText.unescape(String(m.1)))
    }

    /// The content's name: `info` → `name.utf-8` or `name`.
    static func torrentName(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count < 50_000_000 else { return nil }
        var p = Bencode(d)
        guard let info = p.dictionary(at: "info") else { return nil }
        return usable(info["name.utf-8"] ?? info["name"])
    }

    /// The volume name in an ISO 9660 image's primary descriptor (sector 16).
    static func volumeLabel(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: 16 * 2048)) != nil, let d = try? h.read(upToCount: 72), d.count == 72,
              d.dropFirst(1).prefix(5) == Data("CD001".utf8) else { return nil }
        return usable(String(decoding: d.dropFirst(40).prefix(32), as: UTF8.self).replacing("_", with: " "))
    }
}

/// The strings of one dictionary in a bencoded file (a .torrent); everything else is skipped.
struct Bencode {
    private let bytes: Data
    private var i: Int

    init(_ d: Data) {
        bytes = d
        i = d.startIndex
    }

    /// The string values of the dictionary under `key` of the top-level dictionary; nil if the file is malformed.
    mutating func dictionary(at key: String) -> [String: String]? {
        guard take(UInt8(ascii: "d")) else { return nil }
        while let k = string() {
            guard String(decoding: k, as: UTF8.self) == key else {
                guard skip(depth: 0) else { return nil }
                continue
            }
            guard take(UInt8(ascii: "d")) else { return nil }
            var out: [String: String] = [:]
            while let k = string() {
                if let v = string() {
                    if v.count < 4096 { out[String(decoding: k, as: UTF8.self)] = String(decoding: v, as: UTF8.self) }
                } else if !skip(depth: 0) {
                    return nil
                }
            }
            return out
        }
        return nil
    }

    private mutating func take(_ c: UInt8) -> Bool {
        guard i < bytes.endIndex, bytes[i] == c else { return false }
        i += 1
        return true
    }

    /// "4:spam"; nil (nothing consumed) if there is no string here.
    private mutating func string() -> Data? {
        var j = i, n = 0
        while j < bytes.endIndex, (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(bytes[j]), n < 1 << 32 {
            n = n * 10 + Int(bytes[j] - UInt8(ascii: "0"))
            j += 1
        }
        guard j > i, j < bytes.endIndex, bytes[j] == UInt8(ascii: ":"), n <= bytes.endIndex - (j + 1) else { return nil }
        i = j + 1 + n
        return bytes[(j + 1) ..< i]
    }

    /// Skips one value of any type.
    private mutating func skip(depth: Int) -> Bool {
        guard depth < 64, i < bytes.endIndex else { return false }
        if string() != nil { return true }
        if take(UInt8(ascii: "i")) {
            while i < bytes.endIndex, bytes[i] != UInt8(ascii: "e") { i += 1 }
            return take(UInt8(ascii: "e"))
        }
        guard take(UInt8(ascii: "l")) || take(UInt8(ascii: "d")) else { return false }
        while !take(UInt8(ascii: "e")) { guard skip(depth: depth + 1) else { return false } }
        return true
    }
}
