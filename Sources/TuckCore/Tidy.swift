import Foundation

/// How a file got into the folder, as far as its attributes tell.
public enum FileOrigin: String, Codable, Sendable {
    /// A browser or another app that notes the source address.
    case web
    /// Another app that marks what it saves as coming from outside (AirDrop, Mail, Messages…).
    case app
    /// A torrent client: it still needs the file where it is, to go on sharing it.
    case torrentClient
    /// No mark: made on this Mac, copied, or saved by a program that leaves none (command-line tools, some torrent
    /// clients).
    case unknown

    public init(whereFroms: [String]?, agent: String?) {
        let agent = agent?.lowercased() ?? ""
        let clients = ["torrent", "transmission", "deluge", "folx", "vuze", "biglybt", "motrix", "tixati", "aria2"]
        if clients.contains(where: agent.contains) {
            self = .torrentClient
        } else if whereFroms?.contains(where: { !$0.isEmpty }) == true {
            self = .web
        } else {
            self = agent.isEmpty ? .unknown : .app
        }
    }

    public init(_ m: FileMetadata) { self.init(whereFroms: m.whereFroms, agent: m.quarantine?.agent) }
}

/// Tidying up a folder: the files lying loose in it, with the kind of folder each belongs to.
public enum Tidy {
    public struct Item: Sendable, Equatable {
        public var file: URL
        public var kind: FileKind
        public var origin: FileOrigin

        /// Sorted unless the user unticks it. A file of unknown origin is offered, but only sorted if the user ticks
        /// it: a torrent client that leaves no mark would lose it.
        public var isPreselected: Bool { origin == .web || origin == .app }
    }

    /// The files directly in `folder` that can be sorted, by name. Left out: folders and packages (an unpacked archive,
    /// an app, a torrent's content), hidden and unfinished files, files of a torrent client and of unknown format.
    /// Blocks on macOS's access prompt for a protected folder: never call it on the main thread.
    public static func items(in folder: URL, fileManager: FileManager = .default) throws -> [Item] {
        let names = try fileManager.contentsOfDirectory(atPath: folder.path)
        let unfinished = Set(names.filter { $0.hasSuffix(".part") }.map { String($0.dropLast(5)) })  // Firefox's placeholder
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { name in
            let file = folder.appendingPathComponent(name)
            guard !DownloadReadiness.isTemporary(name), !unfinished.contains(name), FileRenamer.fileSize(file) != nil,
                  let kind = FileKind(url: file) else { return nil }
            let origin = FileOrigin(FileMetadata(url: file))
            return origin == .torrentClient ? nil : Item(file: file, kind: kind, origin: origin)
        }
    }
}
