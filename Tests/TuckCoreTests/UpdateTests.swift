import Foundation
import Testing
@testable import TuckCore

@Suite struct UpdateTests {
    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func v(_ s: String) -> VersionNumber { VersionNumber(s)! }

    func model(_ id: String, _ kind: ModelCatalog.Model.Kind = .accurate, needs app: String? = nil) -> ModelCatalog.Model {
        .init(id: id, kind: kind, peakMemoryGB: 4, msPerDocument: 800, heldOutAccepted: 58,
              minimumAppVersion: app.map(v), files: [.init(path: "model.safetensors", size: 3, sha256: "")])
    }

    /// A list with these entries under "models", as it would come from the network.
    func list(models: String, format: Int = 1) -> Data {
        Data("""
            {"format": \(format), "app": {"version": "0.3", "someday": true},
             "catalog": {"format": 1, "revision": 7, "source": "https://example.org/{id}/", "models": [\(models)]}}
            """.utf8)
    }

    func entry(id: String = "good", kind: String = "fast", path: String = "model.safetensors", size: String = "3") -> String {
        """
        {"id": "\(id)", "kind": "\(kind)", "peakMemoryGB": 1.5, "msPerDocument": 300, "heldOutAccepted": 47,
         "files": [{"path": "\(path)", "size": \(size), "sha256": "00"}]}
        """
    }

    @Test func versionNumbersCompareNumberByNumber() {
        #expect(v("0.9") < v("0.10") && v("0.2") > v("0.1") && v("1") > v("0.9.9") && v("26.0") < v("26.0.1"))
        #expect(v("1") == v("1.0.0") && v("1").hashValue == v("1.0").hashValue && v("0.10").description == "0.10")
        for bad in ["", ".", "1.", "v1", "1.0-beta", "-1", "+1", "1,2", "٣"] { #expect(VersionNumber(bad) == nil, "\(bad)") }
        #expect(VersionNumber(OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)) == v("26.1"))
    }

    /// The published file and the list in the app: readable, and the same models in both.
    @Test func theRepositorysListIsReadable() throws {
        let list = try UpdateList(data: Data(contentsOf: Self.repository.appending(path: "updates.json")))
        let bundled = try ModelCatalog.load(from: Self.repository.appending(path: "App/Tuck/ModelCatalog.json"))
        #expect(list.catalog == bundled, "run App/make-update-list.py")
        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: Self.repository.appending(path: "App/Tuck/ModelCatalog.json"))) as? [String: Any]
        #expect(bundled.models.count == (json?["models"] as? [Any])?.count)  // no entry was skipped
        #expect(Set(bundled.models.map(\.id)).count == bundled.models.count)
        #expect(bundled.choices(installed: [], selected: nil, app: v("0.2")).map(\.id) == [.accurate, .fast])
    }

    @Test func skipsModelsItCannotRead() throws {
        let data = list(models: [entry(kind: "enormous"), "{\"id\": \"half\"}", "5", entry()].joined(separator: ","))
        let read = try UpdateList(data: data)
        #expect(read.catalog.models.map(\.id) == ["good"] && read.app.version == v("0.3"))
        #expect(read.catalog.revision == 7)
    }

    /// Ids and paths become folders and files: nothing in a downloaded list may reach outside the models' folder.
    @Test func skipsModelsWithUnusualNames() throws {
        let bad = [entry(id: "../../Documents"), entry(id: "a/b"), entry(id: ".."), entry(id: ""), entry(id: ".hidden"),
                   entry(id: "x.partial"), entry(id: "a b"), entry(path: "../x"), entry(path: "a/../../x"),
                   entry(path: "/etc/x"), entry(path: "a//x"), entry(path: ""), entry(path: "a/.x"), entry(size: "-1"),
                   entry(size: "9223372036854775807")]
        for b in bad { #expect(try UpdateList(data: list(models: b)).catalog.models.isEmpty, "\(b)") }
        #expect(try UpdateList(data: list(models: entry(path: "sub/tokenizer_config.json"))).catalog.models.count == 1)
    }

    @Test func rejectsWhatIsNotAList() {
        for data in [Data(), Data("404: Not Found".utf8), Data("{}".utf8), list(models: entry(), format: 2),
                     Data(count: UpdateList.maxBytes + 1)] {
            #expect(throws: UpdateList.Failure.unreadable) { try UpdateList(data: data) }
        }
    }

    @Test func aNewerAppIsOfferedIfItRunsHere() {
        let catalog = ModelCatalog(source: nil, models: [])
        let list = UpdateList(app: .init(version: v("0.10"), minimumSystemVersion: v("27")), catalog: catalog)
        #expect(list.newerApp(than: v("0.9"), system: v("27.3")) == v("0.10"))
        #expect(list.newerApp(than: v("0.10"), system: v("27.3")) == nil)
        #expect(list.newerApp(than: v("0.11"), system: v("27.3")) == nil)
        #expect(list.newerApp(than: v("0.9"), system: v("26.5")) == nil)
    }

    @Test func offersTheFirstModelThatTheAppCanRun() {
        let c = ModelCatalog(source: nil, models: [model("v3", needs: "0.4"), model("v2", needs: "0.2"), model("v1"),
                                                   model("f1", .fast)])
        func offered(_ app: String) -> [String] {
            c.choices(installed: [], selected: nil, app: v(app)).map(\.offered.id)
        }
        #expect(offered("0.4") == ["v3", "f1"] && offered("0.3") == ["v2", "f1"] && offered("0.1") == ["v1", "f1"])
        #expect(ModelCatalog(source: nil, models: [model("f1", .fast, needs: "2")])
            .choices(installed: [], selected: nil, app: v("1")).isEmpty)
    }

    @Test func anEarlierModelIsOfferedTheNewOne() {
        let c = ModelCatalog(source: nil, models: [model("v2"), model("v1"), model("f1", .fast)])
        func accurate(_ installed: [String], selected: String? = nil, app: String = "1") -> (String?, String, Bool)? {
            let choice = c.choices(installed: installed.map { model($0) }, selected: selected, app: v(app)).first!
            return (choice.installed?.id, choice.offered.id, choice.hasUpdate)
        }
        #expect(accurate([])! == (nil, "v2", false) && accurate(["v2"])! == ("v2", "v2", false))
        #expect(accurate(["v1"])! == ("v1", "v2", true) && accurate(["v1"], selected: "f1")! == ("v1", "v2", true))
        // an update that was interrupted: it can still be finished, unless the new one is already in use
        #expect(accurate(["v2", "v1"])! == ("v1", "v2", true) && accurate(["v2", "v1"], selected: "v1")! == ("v1", "v2", true))
        #expect(accurate(["v2", "v1"], selected: "v2")! == ("v2", "v2", false))
        // from a later list than this one: never replaced by an earlier model
        #expect(accurate(["v3"], selected: "v3")! == ("v3", "v3", false))
        // nothing on offer for this version of the app, but one is here
        let needsNewer = ModelCatalog(source: nil, models: [model("v2", needs: "9"), model("v1", needs: "9")])
        #expect(needsNewer.choices(installed: [model("v1")], selected: "v1", app: v("1"))
            == [.init(offered: model("v1", needs: nil), installed: model("v1"))])
    }

    @Test func aLaterListReplacesTheOldOneButNotItsServer() {
        func c(_ revision: Int, _ source: String?, format: Int = 1) -> ModelCatalog {
            .init(format: format, revision: revision, source: source, models: [])
        }
        let old = c(2, "https://example.org/a/{id}/resolve/v1/")
        #expect(old.isReplaced(by: c(3, "https://example.org/b/{id}/")))
        #expect(!old.isReplaced(by: c(2, "https://example.org/a/{id}/")) && !old.isReplaced(by: c(1, "https://example.org/")))
        #expect(!old.isReplaced(by: c(3, "https://example.com/a/{id}/")) && !old.isReplaced(by: c(3, "http://example.org/a/{id}/")))
        #expect(!old.isReplaced(by: c(3, nil)) && !old.isReplaced(by: c(3, "https://example.org/", format: 2)))
        #expect(!c(1, nil).isReplaced(by: c(2, nil)))
    }

    @Test func modelsOnDiskAreRecognizedWithoutTheList() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ folder: String, bytes: Int) throws {
            let u = root.appending(path: folder)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            try Data(count: bytes).write(to: u.appending(path: "model.safetensors"))
        }
        let list = ModelCatalog(source: nil, models: [model("v2"), model("v1")])
        #expect(list.installed(in: root).isEmpty)  // no folder yet
        try put("v1", bytes: 3)       // from Tuck 0.1: no entry
        try put("v2", bytes: 2)       // incomplete
        try put("v2.partial", bytes: 3)
        try put("something", bytes: 3)
        #expect(list.installed(in: root).map(\.id) == ["v1"])
        // from now on also without the list
        let later = ModelCatalog(source: nil, models: [model("v9")])
        #expect(later.installed(in: root) == [model("v1")])
        // a copy under another name is not that model
        try FileManager.default.copyItem(at: root.appending(path: "v1"), to: root.appending(path: "copy"))
        #expect(later.installed(in: root).map(\.id) == ["v1"])
    }

    @Test func aDownloadedModelSaysWhatItIs() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let server = base.appending(path: "server/m1"), root = base.appending(path: "models")
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: server.appending(path: "model.safetensors"))
        var m = model("m1", .fast, needs: "0.2")
        m.files[0].sha256 = try ModelDownloader.sha256(of: server.appending(path: "model.safetensors"))
        let source = URL(fileURLWithPath: base.path + "/server/{id}/").absoluteString.removingPercentEncoding!
        _ = try await ModelDownloader().download(m, source: source, into: root) { _ in }
        #expect(ModelCatalog(source: nil, models: []).installed(in: root) == [m])
    }

    @Test func fetchesAFile() async throws {
        let u = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: u) }
        try list(models: entry()).write(to: u)
        #expect(try await UpdateList(data: UpdateList.fetch(from: u)).catalog.models.count == 1)
    }
}
