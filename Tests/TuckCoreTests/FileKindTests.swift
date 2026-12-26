import Foundation
import Testing

@testable import TuckCore

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// A zip with stored (uncompressed) entries, enough for `Zip`.
private func storedZip(_ files: [(String, String)]) -> Data {
    /// Little-endian fields: (value, bytes).
    func fields(_ list: [(Int, Int)]) -> Data {
        var d = Data()
        for (v, n) in list { for i in 0 ..< n { d.append(UInt8(truncatingIfNeeded: v >> (8 * i))) } }
        return d
    }
    var out = Data(), directory = Data()
    for (name, text) in files {
        let n = Data(name.utf8), d = Data(text.utf8)
        // version, flags, method, time and date, checksum, sizes, name and extra length
        let common = [(20, 2), (0, 2), (0, 2), (0, 4), (0, 4), (d.count, 4), (d.count, 4), (n.count, 2), (0, 2)]
        directory += fields([(0x02014B50, 4), (20, 2)] + common + [(0, 2), (0, 2), (0, 2), (0, 4), (out.count, 4)]) + n
        out += fields([(0x04034B50, 4)] + common) + n + d
    }
    let end = [(0x06054B50, 4), (0, 4), (files.count, 2), (files.count, 2), (directory.count, 4), (out.count, 4), (0, 2)]
    return out + directory + fields(end)
}

/// A silent mp3 with an ID3v2.3 title and artist.
private func taggedMP3(title: String, artist: String) -> Data {
    func frame(_ id: String, _ s: String) -> Data {
        let body = Data([1, 0xFF, 0xFE]) + s.data(using: .utf16LittleEndian)!
        return Data(id.utf8) + Data([0, 0, UInt8(body.count >> 8), UInt8(body.count & 255), 0, 0]) + body
    }
    let frames = frame("TIT2", title) + frame("TPE1", artist)
    let size = [21, 14, 7, 0].map { UInt8(frames.count >> $0 & 127) }
    let silence = Data([0xFF, 0xFB, 0x90, 0x00]) + Data(count: 413)
    return Data("ID3".utf8) + Data([3, 0, 0] + size) + frames + (0 ..< 20).reduce(Data()) { d, _ in d + silence }
}

@Suite struct FileKindTests {
    @Test(arguments: [
        ("report.PDF", FileKind.documents), ("table.csv", .documents), ("novel.epub", .documents), ("mail.eml", .documents),
        ("photo.HEIC", .images), ("raw.cr3", .images), ("song.mp3", .audio), ("film.mkv", .video), ("film.hu.srt", .video),
        ("a.zip", .archives), ("a.tar.gz", .archives), ("a.r07", .archives), ("a.7z.002", .archives),
        ("App.dmg", .installers), ("setup.exe", .installers), ("ubuntu.iso", .diskImages), ("pi.img.xz", .diskImages),
        ("x.torrent", .torrents), ("main.swift", .code), ("dump.sql.gz", .data), ("config.yaml", .data),
        ("part.stl", .models3D), ("plate.3mf", .models3D), ("drawing.dwg", .models3D), ("logo.psd", .design),
        ("Inter.ttf", .fonts), ("llama.gguf", .aiModels), ("weights.pth", .aiModels),
    ])
    func byExtension(_ name: String, _ kind: FileKind) {
        #expect(FileKind(fileName: name) == kind)
    }

    @Test(arguments: ["README", "x.unknownformat", "x.krx", "passwords.kdbx", "server.pem", "home.ovpn", "x.crdownload",
                      "photo.001", ".zip"])
    func staysInPlace(_ name: String) {
        #expect(FileKind(fileName: name) == nil)
    }

    @Test func ambiguousExtensionsAreReadFromTheContent() {
        var stream = Data(count: 400)
        stream[0] = 0x47
        stream[188] = 0x47
        #expect(FileKind(fileName: "a.ts", header: { stream }) == .video)
        #expect(FileKind(fileName: "a.ts", header: { Data("export const a = 1".utf8) }) == .code)
        #expect(FileKind(fileName: "talk.key", header: { Data("PK\u{3}\u{4}".utf8) }) == .documents)
        #expect(FileKind(fileName: "id.key", header: { Data("-----BEGIN PRIVATE KEY".utf8) }) == nil)
    }

    @Test func tableIsConsistent() {
        let all = FileKind.extensions.values.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        #expect(all.count == Set(all).count, "an extension belongs to one kind")
        #expect(FileKind.staysInPlace.isDisjoint(with: all))
        #expect(FileKind.allCases.allSatisfy { FileKind.extensions[$0] != nil })
        // one settings key space: kinds and document categories
        let keys = FileKind.allCases.map(\.rawValue) + DocCategory.allCases.map(\.rawValue)
        #expect(keys.count == Set(keys).count)
    }

    @Test func splitCategoriesInheritTheirSettings() {
        let m = DocCategory.migrated(["official": "/a", "reading": "/b", "study": "/c", "notes": "/d", "bank": "/e"])
        #expect(m == ["forms": "/a", "letters": "/a", "personal": "/a", "books": "/b", "research": "/b", "study": "/c",
                      "notes": "/d", "presentations": "/c", "bank": "/e"])
    }
}

@Suite struct EmbeddedNameTests {
    @Test(arguments: ["download (3)", "track01", "Untitled", "20261124_101500", "videoplayback",
                      "3f2504e0-4f89-11d3-9a0c-0305e82c3301", "aB3dE9x7Kq21LmZ8pQ"])
    func crypticNames(_ s: String) { #expect(EmbeddedName.isCryptic(s)) }

    @Test(arguments: ["ubuntu-26.04-desktop-amd64", "Artist - Song", "benchy", "Számla", "cable clip v2", "datasheet",
                      "InternationalizationHelper"])
    func tellingNames(_ s: String) { #expect(!EmbeddedName.isCryptic(s)) }

    @Test func tagsReplaceOnlyNamesThatSayLess() {
        func song(_ now: String, _ t: String?, _ a: String?) -> String? {
            EmbeddedName.better(than: now, title: t, creator: a, creatorFirst: true)
        }
        #expect(song("track01", "Blue Hour", "The Lamps") == "The Lamps - Blue Hour")
        #expect(song("Blue Hour", "Blue Hour", "The Lamps") == "The Lamps - Blue Hour")
        #expect(song("the lamps_blue hour_320", "Blue Hour", "The Lamps") == nil)  // already says both
        #expect(song("x", "The Lamps - Blue Hour", "The Lamps") == "The Lamps - Blue Hour")
        #expect(song("holiday mix", "Blue Hour", nil) == nil)
        #expect(song("audio (2)", "Blue Hour", "www.example.com") == "Blue Hour")
        #expect(song("holiday mix", "Track 3", "Unknown Artist") == nil)
    }

    @Test func readsTheFilesOwnNames() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, _ d: Data) throws -> URL {
            let u = dir.appendingPathComponent(name)
            try d.write(to: u)
            return u
        }
        #expect(EmbeddedName.stem(for: try file("track01.mp3", taggedMP3(title: "Kék óra", artist: "Lámpák")))
            == "Lámpák - Kék óra")

        let epub = storedZip([
            ("META-INF/container.xml", #"<container><rootfiles><rootfile full-path="o/c.opf"/></rootfiles></container>"#),
            ("o/c.opf", "<package><metadata><dc:title>Night Trains</dc:title><dc:creator>A. Writer</dc:creator></metadata></package>"),
        ])
        #expect(EmbeddedName.stem(for: try file("pg1234.epub", epub)) == "Night Trains - A. Writer")

        let model = storedZip([("3D/3dmodel.model",
                                #"<model><metadata name="Title">Cable &amp; hose clip</metadata><resources/></model>"#)])
        #expect(EmbeddedName.stem(for: try file("model (1).3mf", model)) == "Cable & hose clip")
        #expect(EmbeddedName.stem(for: try file("my clip.3mf", model)) == nil)  // a telling name is kept

        let torrent = Data("d8:announce20:http://tracker.test/4:infod6:lengthi5e4:name21:linux-dist-amd64.iso12:piece lengthi1eee".utf8)
        #expect(EmbeddedName.stem(for: try file("81723.torrent", torrent)) == nil)  // malformed: length does not fit
        let good = Data("d8:announce20:http://tracker.test/4:infod6:lengthi5e4:name20:linux-dist-amd64.iso12:piece lengthi1eee".utf8)
        #expect(EmbeddedName.stem(for: try file("81724.torrent", good)) == "linux-dist-amd64")

        var iso = Data(count: 17 * 2048)
        iso.replaceSubrange(16 * 2048 + 1 ..< 16 * 2048 + 6, with: Data("CD001".utf8))
        iso.replaceSubrange(16 * 2048 + 40 ..< 16 * 2048 + 72, with: Data("RESCUE_DISK_7".padding(toLength: 32, withPad: " ", startingAt: 0).utf8))
        #expect(EmbeddedName.stem(for: try file("download.iso", iso)) == "RESCUE DISK 7")
    }

    @Test func brokenFilesHaveNoName() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["a1.torrent", "1.3mf", "2.epub", "3.iso", "4.mp3", "5.zip"] {
            for content in [Data(), Data("d4:infod4:name9999999999999999999:x".utf8), Data("d99999999999999999999999999:".utf8),
                            Data(String(repeating: "l", count: 100_000).utf8), Data("d1:a".utf8) + Data(repeating: 0x6C, count: 9000)] {
                let u = dir.appendingPathComponent(name)
                try content.write(to: u)
                #expect(EmbeddedName.stem(for: u) == nil)
            }
        }
    }
}

@Suite struct TidyTests {
    @Test func origins() {
        #expect(FileOrigin(whereFroms: ["https://example.com/a.zip"], agent: "Safari") == .web)
        #expect(FileOrigin(whereFroms: nil, agent: "sharingd") == .app)
        #expect(FileOrigin(whereFroms: nil, agent: "qBittorrent") == .torrentClient)
        #expect(FileOrigin(whereFroms: [""], agent: nil) == .unknown)
    }

    @Test func onlyFoldersTheAppUsedCountAsSorted() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        try history.append(RenameRecord(folder: "/u/Downloads", originalName: "a.py", newName: "a.py",
                                        newFolder: "/u/Downloads/Code", size: 1))
        try history.append(RenameRecord(folder: "/u/Downloads/Video", originalName: "b", newName: "c", size: 1))
        #expect(history.hasSorted(into: URL(fileURLWithPath: "/u/Downloads/Code")))
        #expect(!history.hasSorted(into: URL(fileURLWithPath: "/u/Downloads/Video")))
    }

    @Test func aUsersFolderWithAnotherLanguagesNameIsNotTaken() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Code"), withIntermediateDirectories: false)
        #expect(Filing.categoryFolder(in: dir, names: ["Kód", "Code"], isOurs: { _ in false }).lastPathComponent == "Kód")
        #expect(Filing.categoryFolder(in: dir, names: ["Kód", "Code"], isOurs: { _ in true }).lastPathComponent == "Code")
        #expect(Filing.categoryFolder(in: dir, names: ["Code", "Kód"], isOurs: { _ in false }).lastPathComponent == "Code")
    }

    @Test func listsLooseFilesOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        for n in ["a.zip", "b.mp3", "c.pdf", ".hidden.zip", "d.zip.crdownload", "e.unknownformat", "f.iso", "f.iso.part",
                  "g.stl", "secrets.kdbx"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(n))
        }
        try fm.createDirectory(at: dir.appendingPathComponent("Unpacked.zip"), withIntermediateDirectories: false)
        try fm.createDirectory(at: dir.appendingPathComponent("Tool.app"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link.zip"), withDestinationURL: dir.appendingPathComponent("a.zip"))
        func mark(_ name: String, _ agent: String) {
            let v = Data("0081;67000000;\(agent);".utf8)
            _ = v.withUnsafeBytes { setxattr(dir.appendingPathComponent(name).path, "com.apple.quarantine", $0.baseAddress, v.count, 0, 0) }
        }
        mark("b.mp3", "Transmission")
        mark("g.stl", "sharingd")
        let items = try Tidy.items(in: dir)
        #expect(items.map(\.file.lastPathComponent) == ["a.zip", "c.pdf", "g.stl"])
        #expect(items.map(\.kind) == [.archives, .documents, .models3D])
        #expect(items.map(\.isPreselected) == [false, false, true])
    }
}
