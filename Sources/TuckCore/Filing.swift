import Foundation

/// The folders documents are sorted into, inside the Documents folder (`FileKind.documents`). Related document types
/// share a category; the app names each category's folder in the user's language (the folder is found again under its
/// other languages' names, so switching the language does not start a second folder).
public enum DocCategory: String, CaseIterable, Codable, Sendable, Identifiable, SortTarget {
    case invoices, bank, contracts, forms, letters, personal, travel, study, presentations, books, research, guides,
         notes, spreadsheets, other

    public var id: String { rawValue }

    /// The category of a docType; nil for the types that are not documents (screenshot, photo, image).
    public init?(docType: String) {
        guard let c = Self.allCases.first(where: { $0.docTypes.contains(docType) }) else { return nil }
        self = c
    }

    /// The category of a document whose format already tells it (an e-book); nil: its content decides.
    public init?(fileName: String) {
        guard Self.bookExtensions.contains((fileName as NSString).pathExtension.lowercased()) else { return nil }
        self = .books
    }

    static let bookExtensions: Set<String> = ["epub", "mobi", "azw", "azw3", "kfx", "fb2", "lit", "djvu", "djv", "cbz",
                                              "cbr", "cb7", "cbt"]

    public var docTypes: [String] {
        switch self {
        case .invoices: ["invoice"]
        case .bank: ["statement"]
        case .contracts: ["contract"]
        case .forms: ["form"]
        case .letters: ["letter"]
        case .personal: ["certificate"]
        case .travel: ["ticket", "booking"]
        case .study: ["lecture", "exercise", "exam", "homework", "essay", "spec"]
        case .presentations: ["presentation"]
        case .books: ["book"]
        case .research: ["article", "whitepaper"]
        case .guides: ["guide", "manual", "datasheet"]
        case .notes: ["notes"]
        case .spreadsheets: ["spreadsheet"]
        case .other: ["other"]
        }
    }

    /// Settings saved for the first set of categories (`official`, `reading`, a wider `study`), carried over: what was
    /// set for a category applies to each category it was split into. Keys that are still in use stay as they are.
    public static func migrated<Value>(_ settings: [String: Value]) -> [String: Value] {
        let split: [String: [DocCategory]] = ["official": [.forms, .letters, .personal], "reading": [.books, .research],
                                              "study": [.study, .notes, .presentations]]
        var out = settings
        for (old, categories) in split {
            guard let value = settings[old] else { continue }
            if DocCategory(rawValue: old) == nil { out[old] = nil }
            for c in categories where out[c.rawValue] == nil { out[c.rawValue] = value }
        }
        return out
    }
}

/// How a document category's folder is divided further.
public enum SubfolderScheme: String, CaseIterable, Codable, Sendable, Identifiable {
    /// One subfolder per issuer ("Invoices/MVM"); a file without an issuer stays in the category folder. Experimental:
    /// the model's issuer is right less often than its document type (4B: 85% of the eval files get the right category,
    /// 74% also the right issuer), and a wrong one hides the file in a folder of its own.
    case issuer
    /// One subfolder per year of the download date ("Invoices/2026").
    case year
    case none

    public var id: String { rawValue }
}

public enum Filing {
    /// Longest subfolder name made from an issuer.
    public static let maxSubfolderLength = 60

    /// The category's folder in `base`: the first of `names` (the current language first) that already exists as a
    /// folder there, otherwise the first name. `isOurs`: asked about a folder found under another language's name –
    /// a "Code" folder the user made is not the Hungarian app's "Kód".
    public static func categoryFolder(in base: URL, names: [String], fileManager: FileManager = .default,
                                      isOurs: (URL) -> Bool = { _ in true }) -> URL {
        let clean = names.map(FileNamer.clean).filter { !$0.isEmpty }
        for (i, name) in clean.enumerated() {
            let u = base.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue,
               i == 0 || isOurs(u) { return u }
        }
        return base.appendingPathComponent(clean.first ?? "Documents", isDirectory: true)
    }

    /// Where the category folders go for a file sorted where it is (not in the watched folder): the folder that holds
    /// the category folder it already sits in – directly or in an issuer/year subfolder –, so sorting it again does not
    /// nest "Invoices/MVM/Invoices/MVM"; otherwise the file's own folder. `categoryNames`: the category folder names in
    /// every language.
    public static func localBase(for file: URL, categoryNames: some Collection<String>) -> URL {
        let names = Set(categoryNames.map { FileNamer.clean($0).lowercased() })
        let folder = file.deletingLastPathComponent()
        for candidate in [folder, folder.deletingLastPathComponent()]
        where candidate.pathComponents.count > 1 && names.contains(candidate.lastPathComponent.lowercased()) {
            return candidate.deletingLastPathComponent()
        }
        return folder
    }

    /// Category folders to rename after a language change: in `base`, the folder a category is found under another
    /// language's name (the one `categoryFolder` picks) gets the current language's name, if that name is free – so
    /// the names do not mix (`Study` among `Számlák`) and no second folder starts. `names`: per category, the current
    /// language's name first, then the others. Nothing is merged: if both names exist, the category is left alone.
    public static func languageRenames(in base: URL, names: [[String]],
                                       fileManager: FileManager = .default) -> [(from: URL, to: URL)] {
        names.compactMap { list in
            guard let target = list.map(FileNamer.clean).first(where: { !$0.isEmpty }) else { return nil }
            let found = categoryFolder(in: base, names: list, fileManager: fileManager)
            guard found.lastPathComponent != target else { return nil }  // already right, or no folder yet
            return (found, base.appendingPathComponent(target, isDirectory: true))
        }
    }

    /// The path once a folder on it was renamed from `old` to `new`; nil if it is neither `old` nor inside it.
    public static func relocated(_ path: String, from old: URL, to new: URL) -> String? {
        let p = URL(fileURLWithPath: path).standardizedFileURL.path
        let o = old.standardizedFileURL.path
        guard p == o || p.hasPrefix(o + "/") else { return nil }
        return new.standardizedFileURL.path + p.dropFirst(o.count)
    }

    public static func relocated(_ url: URL, from old: URL, to new: URL) -> URL? {
        relocated(url.path, from: old, to: new).map { URL(fileURLWithPath: $0, isDirectory: url.hasDirectoryPath) }
    }

    /// `folder` is `base` or somewhere inside it (also across spellings of one path: /private/tmp vs. /tmp).
    public static func isInside(_ folder: URL, _ base: URL) -> Bool {
        let f = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let b = base.standardizedFileURL.resolvingSymlinksInPath().path
        return f == b || f.hasPrefix(b.hasSuffix("/") ? b : b + "/")
    }

    /// Where a document goes inside its category folder.
    public static func folder(for prediction: NamingPrediction, in categoryFolder: URL, scheme: SubfolderScheme,
                              downloadDate: Date, timeZone: TimeZone = .current,
                              fileManager: FileManager = .default) -> URL {
        switch scheme {
        case .none:
            return categoryFolder
        case .year:
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            let year = cal.component(.year, from: downloadDate)
            return categoryFolder.appendingPathComponent(String(format: "%04d", year), isDirectory: true)
        case .issuer:
            guard let issuer = prediction.issuer,
                  let name = issuerFolderName(issuer, existing: subfolders(of: categoryFolder, fileManager: fileManager))
            else { return categoryFolder }
            return categoryFolder.appendingPathComponent(name, isDirectory: true)
        }
    }

    /// The subfolder for an issuer: an existing one that names the same organization ("MVM Next" for "MVM"), so the
    /// model's varying forms of a name do not scatter the files; otherwise the issuer itself, made safe for a folder
    /// name. Nil if nothing usable is left.
    public static func issuerFolderName(_ issuer: String, existing: [String]) -> String? {
        if let match = existing.first(where: { sameOrganization($0, issuer) }) { return match }
        var name = FileNamer.clean(issuer)
        if name.count > maxSubfolderLength {
            name = String(name.prefix(maxSubfolderLength)).trimmingCharacters(in: .whitespaces)
        }
        return name.isEmpty ? nil : name
    }

    /// Two names of one organization: equal word sets after dropping generic words (Ltd, Bank, University…), or one
    /// set inside the other ("MVM" ~ "MVM Next"), or an acronym and its full name: the initials ("AWS" ~ "Amazon Web
    /// Services") or a known alias ("ELTE" ~ "Eötvös Loránd…").
    public static func sameOrganization(_ a: String, _ b: String) -> Bool {
        let fa = Naming.fold(a), fb = Naming.fold(b)
        if fa == fb { return true }
        let ta = significantWords(fa), tb = significantWords(fb)
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        if ta.isSubset(of: tb) || tb.isSubset(of: ta) { return true }
        let aliases = NamingContract.shared.issuerAliases
        func acronym(_ short: String, of full: String) -> Bool {
            // "aws" from "AWS Inc"; "kh" from "K&H Bank" (single letters joined)
            let w = words(short).filter { !NamingContract.shared.issuerGenericWords.contains($0) }
            let key = w.count == 1 ? w[0] : w.allSatisfy { $0.count == 1 } ? w.joined() : ""
            guard key.count >= 2 else { return false }
            if let names = aliases[key], names.contains(where: { full.contains($0) }) { return true }
            let significant = significantWords(full)
            let readings = [words(full).filter { !connectives.contains($0) }, words(full).filter(significant.contains)]
            return readings.contains { $0.count >= 2 && String($0.compactMap(\.first)) == key }
        }
        return acronym(fa, of: fb) || acronym(fb, of: fa)
    }

    /// Words skipped when reading an acronym off a name ("Nemzeti Adó- és Vámhivatal" → NAV).
    static let connectives: Set<String> = ["a", "az", "es", "and", "of", "the", "for", "de", "der", "die", "und",
                                           "la", "le", "et", "du", "des"]

    /// ASCII words of a folded name, in order.
    static func words(_ folded: String) -> [String] {
        folded.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }).map(String.init)
    }

    /// Visible subfolders of `folder`, sorted (empty if it does not exist yet).
    public static func subfolders(of folder: URL, fileManager: FileManager = .default) -> [String] {
        let items = (try? fileManager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles])) ?? []
        return items.filter {
            let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return v?.isDirectory == true && v?.isPackage != true
        }
        .map(\.lastPathComponent)
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// ASCII words of a folded name without the generic words of organization names.
    static func significantWords(_ folded: String) -> Set<String> {
        let generic = NamingContract.shared.issuerGenericWords
        return Set(words(folded).filter { !generic.contains($0) })
    }
}
