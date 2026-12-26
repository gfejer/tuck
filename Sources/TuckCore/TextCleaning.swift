import Foundation

/// Text quality counters for an extracted text.
public struct TextStats: Sendable, Equatable {
    public var chars = 0          // non-whitespace characters
    public var letters = 0
    public var junk = 0           // U+FFFD, private use area, control chars – sign of a broken font encoding
    public var combining = 0      // NFD combining marks (before normalization)
    public var latin1Hu = 0       // õ/û/Õ/Û – suspected ő/ű "encoded" with a Latin-1 font
    public var huLong = 0         // ő/ű/Ő/Ű
    public var dotlessI = 0       // ı – Turkish, or ő in an old CE font, or í in an old TeX font
    public var turkish = 0        // ş/ğ/Ş/Ğ
    public var huAccents = 0      // á/é/í/ó/ö/ú/ü (either case)

    public var letterRatio: Double { chars > 0 ? Double(letters) / Double(chars) : 0 }
    /// Unusable text layer: (nearly) empty or garbage.
    public var looksBad: Bool { chars < 30 || letterRatio < 0.5 || junk * 20 > chars }

    public init(_ s: String) {
        for u in s.unicodeScalars where !u.properties.isWhitespace {
            chars += 1
            if u.properties.isAlphabetic { letters += 1 }
            switch u.value {
            case 0xFFFD, 0xE000 ... 0xF8FF, 0x00 ... 0x1F: junk += 1
            case 0x0300 ... 0x036F: combining += 1
            case 0xF5, 0xFB, 0xD5, 0xDB: latin1Hu += 1
            case 0x150, 0x151, 0x170, 0x171: huLong += 1
            case 0x131: dotlessI += 1
            case 0x15E, 0x15F, 0x11E, 0x11F: turkish += 1
            case 0xE1, 0xE9, 0xED, 0xF3, 0xF6, 0xFA, 0xFC, 0xC1, 0xC9, 0xCD, 0xD3, 0xD6, 0xDA, 0xDC: huAccents += 1
            default: break
            }
        }
    }

    /// Old TeX (OT1 Computer Modern) text layer: the accent is a separate glyph, so the text reads "k onyvt ar",
    /// "sz all ıt as" (í → dotless ı, other accented vowels → space + bare vowel, no accented letters at
    /// all). Unreadable for the model, but OCR of the rendered page reads it right.
    public static func looksSplitAccents(_ s: String) -> Bool {
        let st = TextStats(s)
        guard st.dotlessI > 0, st.turkish == 0 else { return false }
        let words = s.split(whereSeparator: \.isWhitespace)
        let signal = st.dotlessI + words.count { $0 == "o" || $0 == "u" }
        return signal >= 3 && signal * 100 >= words.count && st.huAccents * 4 <= signal
    }
}

public enum TextCleaner {
    /// NFKC (NFD→NFC, ligatures), drop soft hyphens, join line-end hyphenation, collapse whitespace,
    /// and if the text looks Hungarian: õ/û → ő/ű (PDFs with Latin-1 fonts, Latin-2 txt decoded wrongly,
    /// sometimes Vision OCR too), or ı → ő, ő → ű, İ → Ő (old PDFs with a CE font). `latin1Fixed`: either fix ran.
    public static func clean(_ raw: String) -> (text: String, latin1Fixed: Bool) {
        var t = joinSpacingAccents(raw).precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\u{00AD}", with: "")
        t = t.replacing(/(\p{Ll})-\n\s*(\p{Ll})/) { "\($0.output.1)\($0.output.2)" }
        var lines: [String] = []
        for line in t.split(separator: /\R/, omittingEmptySubsequences: false) {
            let l = line.replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
            if l.isEmpty, lines.last?.isEmpty ?? true { continue }
            lines.append(l)
        }
        t = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let st = TextStats(t)
        let fix = st.latin1Hu > 0 && st.huLong == 0
            && t.rangeOfCharacter(from: CharacterSet(charactersIn: "áéíóöúüÁÉÍÓÖÚÜ")) != nil
        if fix {
            for (a, b) in [("õ", "ő"), ("Õ", "Ő"), ("û", "ű"), ("Û", "Ű")] { t = t.replacingOccurrences(of: a, with: b) }
        }
        // CE font: every ő is a ı and every ű an ő ("Kezelıi kézikönyv", "Mővészet"). Accented letters are intact
        // (unlike the split-accent TeX layer), and real ő is then rarer than ı.
        let ce = !fix && st.dotlessI >= 3 && st.turkish == 0 && st.huAccents >= st.dotlessI
            && t.count(where: { $0 == "ő" }) <= st.dotlessI
        if ce {
            for (a, b) in [("ő", "ű"), ("ı", "ő"), ("İ", "Ő")] { t = t.replacingOccurrences(of: a, with: b) }
        }
        return (t, fix || ce)
    }

    /// Old TeX (OT1) text layers give an accent as a separate spacing character before its vowel, sometimes with a
    /// space between: "sz´all´ıt´as", "id˝o", "k¨ uld˝o". Joined back into precomposed letters – exact,
    /// ő/ű included (OCR would mangle those). Must run before NFKC, which turns the spacing accents into spaces.
    public static func joinSpacingAccents(_ s: String) -> String {
        let marks: [UInt32: Unicode.Scalar] = [0xB4: "\u{0301}", 0x2DD: "\u{030B}", 0xA8: "\u{0308}"]
        let scalars = Array(s.unicodeScalars)
        guard scalars.contains(where: { marks[$0.value] != nil }) else { return s }
        let vowels = Set("aeiouyAEIOUYı".unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            if let mark = marks[scalars[i].value] {
                var j = i + 1
                if j < scalars.count, scalars[j] == " " { j += 1 }
                if j < scalars.count, vowels.contains(scalars[j]) {
                    out.append(scalars[j] == "ı" ? "i" : scalars[j])
                    out.append(mark)
                    i = j + 1
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out).precomposedStringWithCanonicalMapping
    }
}
