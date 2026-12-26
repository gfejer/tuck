import Foundation

/// Renames a file, in its own folder or moved into another one (sorting into folders).
public enum FileRenamer {
    public enum Failure: Error, Equatable {
        /// The file is gone or its size changed since the suggestion was made (still being written?).
        case fileChanged
        /// The undo target name is taken by another file.
        case nameTaken(String)
        case invalidName
    }

    /// `name` if free in `folder`, otherwise "stem 2.ext", "stem 3.ext"… (as Finder does).
    public static func availableName(_ name: String, in folder: URL, fileManager: FileManager = .default) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? name : ns.deletingPathExtension
        var candidate = name
        var n = 2
        while fileManager.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            n += 1
        }
        return candidate
    }

    public static func fileSize(_ url: URL) -> Int64? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              a[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (a[.size] as? NSNumber)?.int64Value
    }

    /// The name the file will get in `folder` (nil: its own folder): `newName` itself, or a free variant of it.
    /// Nil if nothing would change.
    public static func plan(_ file: URL, to newName: String, in folder: URL? = nil) throws -> String? {
        guard !newName.isEmpty, !newName.contains("/"), !newName.hasPrefix(".") else { throw Failure.invalidName }
        let own = file.deletingLastPathComponent()
        let target = folder ?? own
        let sameFolder = isSameFolder(target, own)
        if sameFolder, newName == file.lastPathComponent { return nil }
        return availableName(newName, in: target)
    }

    /// Renames `file` to `name` (from `plan`) in `folder` (nil: its own folder, otherwise created if needed) if it
    /// still has `expectedSize` (nil: any size, it only has to be there).
    @discardableResult
    public static func rename(_ file: URL, to name: String, in folder: URL? = nil, expectedSize: Int64?) throws -> URL {
        guard let size = fileSize(file), expectedSize == nil || size == expectedSize else { throw Failure.fileChanged }
        let dir = folder ?? file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(name)
        try FileManager.default.moveItem(at: file, to: target)
        return target
    }

    /// Same folder, also across spellings of one path (/private/tmp vs. /tmp, trailing slash).
    public static func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// One rename the app did, for undo. Stored locally only (file names are personal data).
public struct RenameRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var date: Date
    /// The folder the file was in.
    public var folder: String
    public var originalName: String
    public var newName: String
    /// The folder the file was moved to; nil: it stayed in `folder` (also every record written before sorting).
    public var newFolder: String?
    public var size: Int64
    public var undone: Bool
    /// What the app proposed; nil in records written before proposals were kept. Compared with `newName` and
    /// `newFolder`, it shows where the user corrected the model (M4: learning from corrections).
    public var proposal: Proposal?

    public struct Proposal: Codable, Sendable, Equatable {
        /// The proposed file name, extension included (before a " 2" for a taken name).
        public var name: String
        /// The proposed folder; nil: it stays in its folder.
        public var folder: String?
        /// What the model read from the document.
        public var prediction: NamingPrediction
        /// The model that made it (the name in its `tuck-model.json`).
        public var model: String?

        public init(name: String, folder: String?, prediction: NamingPrediction, model: String?) {
            self.name = name
            self.folder = folder
            self.prediction = prediction
            self.model = model
        }
    }

    public init(id: UUID = UUID(), date: Date = Date(), folder: String, originalName: String, newName: String,
                newFolder: String? = nil, size: Int64, undone: Bool = false, proposal: Proposal? = nil) {
        self.id = id
        self.date = date
        self.folder = folder
        self.originalName = originalName
        self.newName = newName
        self.newFolder = newFolder
        self.size = size
        self.undone = undone
        self.proposal = proposal
    }

    public var renamedURL: URL { URL(fileURLWithPath: newFolder ?? folder).appendingPathComponent(newName) }
    public var originalURL: URL { URL(fileURLWithPath: folder).appendingPathComponent(originalName) }
    /// Where the file is now (as far as this record knows).
    public var currentURL: URL { undone ? originalURL : renamedURL }
    public var moved: Bool { newFolder != nil }

    /// The record after a folder it mentions was renamed from `old` to `new` (its file moved along); nil if it mentions
    /// none. The proposed folder follows too, so the move does not look like the user's correction.
    public func relocated(from old: URL, to new: URL) -> RenameRecord? {
        var r = self
        if let f = Filing.relocated(folder, from: old, to: new) { r.folder = f }
        if let nf = newFolder, let f = Filing.relocated(nf, from: old, to: new) { r.newFolder = f }
        if let pf = proposal?.folder, let f = Filing.relocated(pf, from: old, to: new) { r.proposal?.folder = f }
        return r == self ? nil : r
    }
}

/// Append-only JSONL log of renames; an undo appends the record again with `undone` set (the last line per id wins).
public final class RenameHistory {
    public let url: URL
    public private(set) var records: [RenameRecord] = []  // oldest first

    public init(url: URL) {
        self.url = url
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var byID: [UUID: Int] = [:]
        for line in (try? Data(contentsOf: url))?.split(separator: UInt8(ascii: "\n")) ?? [] {
            guard let r = try? decoder.decode(RenameRecord.self, from: Data(line)) else { continue }
            if let i = byID[r.id] {
                records[i] = r
            } else {
                byID[r.id] = records.count
                records.append(r)
            }
        }
    }

    public func append(_ r: RenameRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: encoder.encode(r) + Data("\n".utf8))
        if let i = records.firstIndex(where: { $0.id == r.id }) {
            records[i] = r
        } else {
            records.append(r)
        }
    }

    /// Forgets one record: the file is rewritten without it (atomically).
    public func remove(id: UUID) throws {
        guard records.contains(where: { $0.id == id }) else { return }
        try rewrite(records.filter { $0.id != id })
    }

    /// A folder was renamed from `old` to `new`: the records follow it, so their files can still be renamed back.
    public func relocate(from old: URL, to new: URL) throws {
        let moved = records.map { $0.relocated(from: old, to: new) ?? $0 }
        guard moved != records else { return }
        try rewrite(moved)
    }

    /// The app has moved a file into `folder` or a subfolder of it: the folder is one of the sorted ones, not just a
    /// folder of the user's that has the same name.
    public func hasSorted(into folder: URL) -> Bool {
        records.contains { r in r.newFolder.map { Filing.isInside(URL(fileURLWithPath: $0), folder) } ?? false }
    }

    /// Replaces the file with these records, one line each (atomically).
    private func rewrite(_ rs: [RenameRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for r in rs { data += try encoder.encode(r) + Data("\n".utf8) }
        try data.write(to: url, options: .atomic)
        records = rs
    }

    /// Forgets every record (the files stay as they are; they can no longer be renamed back from here).
    public func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        records.removeAll()
    }

    /// Renames the file back (into its original folder if it was moved). Fails if it is gone or if the original name
    /// is taken meanwhile. Its size may have changed: the app that had it open may have saved it since (a form filled
    /// in Preview). The folder it was moved to stays, even if now empty.
    @discardableResult
    public func undo(_ r: RenameRecord) throws -> URL {
        guard !r.undone else { return r.originalURL }
        guard FileManager.default.fileExists(atPath: r.renamedURL.path) else { throw FileRenamer.Failure.fileChanged }
        guard !FileManager.default.fileExists(atPath: r.originalURL.path) else {
            throw FileRenamer.Failure.nameTaken(r.originalName)
        }
        let back = try FileRenamer.rename(r.renamedURL, to: r.originalName, in: URL(fileURLWithPath: r.folder),
                                          expectedSize: nil)
        var done = r
        done.undone = true
        try append(done)
        return back
    }
}
