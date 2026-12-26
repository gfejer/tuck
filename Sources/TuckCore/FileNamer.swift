import Foundation

extension NamingPrediction {
    /// The model found a title or an issuer – otherwise the name would be only the type and the date.
    public var isInformative: Bool {
        [title, issuer].contains { !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    }
}

/// A part of the file name; the user chooses their order and which ones are in.
public enum NamePart: String, CaseIterable, Codable, Sendable, Identifiable {
    case type, title, issuer, date

    public var id: String { rawValue }

    /// "Invoice - Electricity - MVM - 2026-11-30": what the file is first, the download date – the least telling part
    /// – last. (Finder truncates long names in the middle: a leading date would be most of what shows on every file.)
    public static let defaultOrder: [NamePart] = [.type, .title, .issuer, .date]
}

/// Assembles the proposed file name from the model's fields – the model never writes the name itself.
/// Default: "{Type} - {Title} - {Issuer} - {date}.{ext}", e.g. "Számla - Villamos energia - MVM - 2026-11-18.pdf".
/// The date is the download date; missing parts are left out. A date that opens the name is followed by a space
/// ("2026-11-18 Számla - Villamos energia - MVM"), every other part by " - ".
public struct FileNamer: Sendable {
    /// The parts in order; a part not listed is left out.
    public var parts: [NamePart]
    /// Longest name (without extension) – Finder handles 255 bytes, but long names are unreadable in lists.
    public var maxLength = 120
    public var timeZone = TimeZone.current

    public init(parts: [NamePart] = NamePart.defaultOrder) {
        self.parts = parts
    }

    /// `typeName`: the docType's display name in the naming language (the app's localization).
    public func fileName(for prediction: NamingPrediction, typeName: String, downloadDate: Date,
                         originalName: String) -> String {
        let ext = Self.fileExtension(of: originalName)
        let stem = stem(for: prediction, typeName: typeName, downloadDate: downloadDate)
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    /// The extension the renamed file keeps (lower-cased).
    public static func fileExtension(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    /// The name without extension.
    public func stem(for prediction: NamingPrediction, typeName: String, downloadDate: Date) -> String {
        func nonEmpty(_ s: String?) -> String? { s.map(Self.clean).flatMap { $0.isEmpty ? nil : $0 } }
        let type = nonEmpty(typeName)
        let title = nonEmpty(prediction.title)
        var issuer = nonEmpty(prediction.issuer)
        if let t = title, let i = issuer, Naming.fold(t) == Naming.fold(i) { issuer = nil }
        let date = dateString(downloadDate)

        func assemble(title: String?) -> String {
            let texts: [(NamePart, String)] = parts.compactMap { part in
                let text: String? = switch part {
                case .type: type
                case .title: title
                case .issuer: issuer
                case .date: date
                }
                return text.map { (part, $0) }
            }
            var out = ""
            for (i, (_, text)) in texts.enumerated() {
                if i == 1 { out += texts[0].0 == .date ? " " : " - " } else if i > 1 { out += " - " }
                out += text
            }
            return out
        }

        var stem = assemble(title: title)
        if stem.count > maxLength, let title {
            // shorten the title, keep the rest
            let room = max(10, title.count - (stem.count - maxLength) - 1)
            stem = assemble(title: String(title.prefix(room)).trimmingCharacters(in: .whitespaces) + "…")
        }
        return stem.isEmpty ? (type ?? date) : stem
    }

    func dateString(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Characters a file name must not contain (/ and : – Finder shows ":" as "/"), control characters, runs of
    /// whitespace, and leading dots (hidden file) or trailing dots and spaces.
    public static func clean(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var lastSpace = false
        for u in s.unicodeScalars {
            let space = u.properties.isWhitespace || u.properties.generalCategory == .control
            if space {
                if !lastSpace { out.append(" ") }
                lastSpace = true
                continue
            }
            lastSpace = false
            out.append(u == "/" || u == ":" ? "-" : u)
        }
        var r = String(out).trimmingCharacters(in: .whitespaces)
        while r.hasPrefix(".") { r.removeFirst() }
        while r.hasSuffix(".") || r.hasSuffix(" ") { r.removeLast() }
        return r
    }
}
