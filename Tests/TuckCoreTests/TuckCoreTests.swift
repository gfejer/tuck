import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import TuckCore

@Suite struct TextCleanerTests {
    @Test func latin1HungarianIsFixed() {
        let r = TextCleaner.clean("Fizetendõ összeg, határidõ: a mûszaki átadás után")
        #expect(r.latin1Fixed)
        #expect(r.text == "Fizetendő összeg, határidő: a műszaki átadás után")
    }

    @Test func realPortugueseLikeTextIsLeftAlone() {
        // õ without Hungarian ő/ű → left alone
        let r = TextCleaner.clean("informações e opções")
        #expect(!r.latin1Fixed)
        #expect(r.text == "informações e opções")
    }

    @Test func ceFontHungarianIsFixed() {
        let r = TextCleaner.clean("Kezelıi Kézikönyv. Kérdıjelek a régiók fejlıdésében, Mővészetelméleti Intézet")
        #expect(r.latin1Fixed)
        #expect(r.text == "Kezelői Kézikönyv. Kérdőjelek a régiók fejlődésében, Művészetelméleti Intézet")
    }

    @Test func turkishDotlessIIsLeftAlone() {
        let r = TextCleaner.clean("Kılıç ılık şarkı, ışık ve ağaç")
        #expect(!r.latin1Fixed)
        #expect(!TextStats.looksSplitAccents("Kılıç ılık şarkı, ışık ve ağaç"))
    }

    @Test func texSpacingAccentsAreJoined() {
        let r = TextCleaner.clean("A v´arosi k¨onyvt´ar sz´all´ıt´asi d´ıja\nA nyitvatart´asi id˝o. K¨ uldem´eny, ´uj m˝uszak")
        #expect(r.text == "A városi könyvtár szállítási díja\nA nyitvatartási idő. Küldemény, új műszak")
        #expect(TextCleaner.joinSpacingAccents("it´s, don´t") == "it´s, don´t")  // only before a vowel
    }

    @Test func splitAccentTeXLayerIsDetected() {
        #expect(TextStats.looksSplitAccents(
            "A v arosi k onyvt ar nyitvatart asi rendje. A k olcs onz esi id o h arom h et, a k esedelmi d ıj minden olvas o "
                + "sz am ara napi otven forint, a beiratkoz o a jegy et orizze meg"))
        #expect(TextStats.looksSplitAccents("2. sz am u mell eklet - Sz all ıt asi felt etelek. A csomagot h arom napon "
            + "bel ul k ezbes ıtj uk. K erj uk, ırja al a az atv eteli lapot, es ır asban jelezze, ha a doboz s er ult"))
        // normal Hungarian, and an English list with "o" bullets (no ı) → not split
        #expect(!TextStats.looksSplitAccents("A városi könyvtár nyitvatartási rendje, a késedelmi díj napi ötven forint"))
        #expect(!TextStats.looksSplitAccents("Status: o After you complete o Submit the form o Wait for the email"))
    }

    @Test func normalizesWhitespaceHyphenationAndNFD() {
        let nfd = "e\u{0301}rt" // é in NFD
        let r = TextCleaner.clean("  Szer-\n  ződés  \u{00AD}szöveg\n\n\n\n\(nfd)  ")
        #expect(r.text == "Szerződés szöveg\n\nért")
    }
}

@Suite struct HTMLTextTests {
    @Test func extractsTitleAndStripsTags() {
        let (title, text) = HTMLText.extract("""
        <html><head><title>Számla &amp; díjbekérő</title><style>p{color:red}</style></head>
        <body><script>alert(1)</script><p>Fizetendő:&nbsp;1&#160;000 Ft</p><p>&#x151;&#337;</p></body></html>
        """)
        #expect(title == "Számla & díjbekérő")
        let cleaned = TextCleaner.clean(text).text
        #expect(cleaned.contains("Fizetendő: 1 000 Ft"))
        #expect(cleaned.contains("őő"))
        #expect(!cleaned.contains("alert"))
        #expect(!cleaned.contains("color"))
    }
}

@Suite struct OOXMLTests {
    @Test func readsInlineStringsOfASheet() {
        let sheet = """
        <worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Cikksz&#225;m</t></is></c>\
        <c r="B1" t="inlineStr"><is><r><t>Term&#233;k </t></r><r><t>neve</t></r></is></c><c r="C1"><v>42</v></c></row>\
        </sheetData></worksheet>
        """
        #expect(OOXML.text(Data(sheet.utf8), text: "t", para: "is") == "Cikkszám\nTermék neve\n")
    }
}

@Suite struct FileMetadataTests {
    @Test func parsesQuarantine() throws {
        let q = try #require(FileMetadata.Quarantine("0083;6735a1c0;Google Chrome;8F1C2D3E-0000-4000-8000-000000000000"))
        #expect(q.agent == "Google Chrome")
        #expect(q.date == Date(timeIntervalSince1970: 0x6735a1c0))
        #expect(FileMetadata.Quarantine("garbage") == nil)
        #expect(FileMetadata.Quarantine("0082;6735a1c0;Microsoft\\x20Word;")?.agent == "Microsoft Word")
        let zero = try #require(FileMetadata.Quarantine("0081;00000000;;"))
        #expect(zero.date == nil)
        #expect(TextExtractor.trimMeta("Title\0\0 ") == "Title")
    }

    @Test func readsPDFInfoThroughCoreGraphics() throws {
        let data = NSMutableData()
        let info: [CFString: Any] = [kCGPDFContextTitle: "Számla 2026", kCGPDFContextAuthor: "MVM Next "]
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary))
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
        ctx.closePDF()
        let doc = try #require(PDFDocument(data: data as Data))
        let meta = TextExtractor.pdfInfo(doc)  // Quartz adds its own producer
        #expect(meta["title"] == "Számla 2026")
        #expect(meta["author"] == "MVM Next")
    }

    @Test func readsXattrsFromFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("szamla.pdf")
        try Data("x".utf8).write(to: f)
        let froms = try PropertyListSerialization.data(fromPropertyList: ["blob:https://ugyfelkapu.mvm.hu/abc", "https://mvm.hu/"],
                                                       format: .binary, options: 0)
        _ = froms.withUnsafeBytes { setxattr(f.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, froms.count, 0, 0) }
        let q = Data("0083;6735a1c0;Safari;".utf8)
        _ = q.withUnsafeBytes { setxattr(f.path, "com.apple.quarantine", $0.baseAddress, q.count, 0, 0) }

        let m = FileMetadata(url: f)
        #expect(m.sourceHost == "ugyfelkapu.mvm.hu")
        #expect(m.quarantine?.agent == "Safari")
        #expect(m.downloadDate == Date(timeIntervalSince1970: 0x6735a1c0))
        #expect(!m.isScreenshot)

        // saved by a sandboxed app (Preview, TextEdit): the quarantine gets the save time, the date added stays
        let later = String(format: "0083;%08x;Preview;", Int(Date().timeIntervalSince1970) + 86_400)
        let saved = Data(later.utf8)
        _ = saved.withUnsafeBytes { setxattr(f.path, "com.apple.quarantine", $0.baseAddress, saved.count, 0, 0) }
        let m2 = FileMetadata(url: f)
        #expect(m2.quarantine?.agent == "Preview" && m2.addedToDirectory != nil)
        #expect(m2.downloadDate == m2.addedToDirectory)
    }
}

// The full check against the Python reference is eval/tools/contract_parity.py; these pin the main behaviours.
@Suite struct NamingTests {
    @Test func contractLoads() throws {
        let c = NamingContract.shared
        #expect(c.docTypeKeys.first == "invoice")
        #expect(c.skipDocTypes == ["screenshot", "photo", "image"])
        let v3 = try #require(c.systemPrompt(version: "v3"))
        #expect(v3.hasSuffix("docType keys: \(c.docTypeKeys.joined(separator: ", ")).") && !v3.contains("${"))
        #expect(c.systemPrompt(version: "v9") == nil)
        let schema = try JSONSerialization.jsonObject(with: Data(c.jsonSchema().utf8)) as? [String: Any]
        #expect((schema?["required"] as? [String]) == ["docType", "title", "issuer"])
    }

    @Test func cleansBrowserFileNames() {
        #expect(Naming.cleanFileName("Sz%C3%A1mla%202026 (1).pdf") == "Számla 2026.pdf")
        #expect(Naming.cleanFileName("invoice+march.pdf") == "invoice march.pdf")
        #expect(Naming.cleanFileName("a+b c.pdf") == "a+b c.pdf")
        #expect(Naming.cleanFileName("report-2.pdf") == "report.pdf")
        #expect(Naming.cleanFileName("report-12.pdf") == "report-12.pdf")
        #expect(Naming.cleanFileName("100%.pdf") == "100%.pdf")
    }

    @Test func sourceKeepsHostAndPathOnly() {
        #expect(Naming.sourceForPrompt(["https://www.mvm.hu/sz%C3%A1mla/x.pdf?token=SECRET#p"]) == "www.mvm.hu/számla/x.pdf")
        #expect(Naming.sourceForPrompt(["blob:https://ugyfelkapu.gov.hu/123"]) == "ugyfelkapu.gov.hu/123")
        #expect(Naming.sourceForPrompt(["not a url"]) == nil)
        #expect(Naming.sourceForPrompt(nil) == nil)
        let long = Naming.sourceForPrompt(["https://h.hu/" + String(repeating: "a", count: 200)])
        #expect(long == "h.hu/" + String(repeating: "a", count: 119) + "…")
    }

    @Test func rendersInput() {
        let x = NamingInput(fileName: "Unconfirmed (1).pdf", whereFroms: ["https://example.edu/exam.pdf"], kind: "pdf",
                            pageCount: 2, documentMetadata: ["title": " Exam ", "author": "  "], text: "  Első  ")
        #expect(Naming.renderInput(x) == """
            File name: Unconfirmed.pdf
            Source: example.edu/exam.pdf
            File type: pdf, 2 pages
            Document metadata: title "Exam"
            Text:
            \"\"\"
            Első
            \"\"\"
            """)
        // the cut counts code points, like Python
        let nfd = NamingInput(fileName: "a.txt", kind: "txt", text: "e\u{301}e\u{301}")
        #expect(Naming.renderInput(nfd, maxChars: 3).hasSuffix("Text (truncated):\n\"\"\"\ne\u{301}e\n\"\"\""))
        #expect(Naming.renderInput(NamingInput(fileName: "x.bin")) == "File name: x.bin\nFile type: unknown\nText: (none)")
    }

    @Test func parsesModelOutput() {
        let (p, ok) = Naming.parseOutput("<think>\n\n</think>\n\n{\"docType\": \"receipt\", \"title\": \" Áram \", \"issuer\": \"null\"}")
        #expect(ok && p == NamingPrediction(docType: "invoice", title: "Áram", issuer: nil))
        #expect(Naming.parseOutput("```json\n{\"docType\": \"exam\", \"title\": \"Algebra\", \"issuer\": null}\n``` {").0.docType == "exam")
        let (bad, badOk) = Naming.parseOutput("{\"docType\": \"memo\", \"title\": \"x\"}")
        #expect(!badOk && bad.docType == "other" && bad.title == "x")
        #expect(Naming.parseOutput("no json").ok == false)
        // invalid outer object → the first flat {...}
        #expect(Naming.parseOutput("{\"a\": {\"docType\": \"exam\"} junk }").0.docType == "exam")
    }

    @Test func appliesRules() {
        let doc = NamingInput(fileName: "szamla.pdf", kind: "pdf", text: "Magyar Telekom Nyrt. számla, Szegedi Tudományegyetem")
        let r = { (p: NamingPrediction, x: NamingInput) in Naming.applyRules(p, input: x) }
        #expect(r(.init(docType: "invoice", title: "Mobil", issuer: "Telekom"), doc).issuer == "Telekom")
        #expect(r(.init(docType: "invoice", title: "Mobil", issuer: "Yettel"), doc).issuer == nil)  // not mentioned
        #expect(r(.init(docType: "exam", title: "Algebra", issuer: "SZTE"), doc).issuer == "SZTE")  // alias of the full name
        let shot = NamingInput(fileName: "Képernyőkép.png", isScreenshot: true, kind: "image")
        #expect(r(.init(docType: "invoice", title: "x", issuer: "y"), shot) == .init(docType: "screenshot"))
        let slides = NamingInput(fileName: "eloadas.PPTX", kind: "pptx")
        #expect(r(.init(docType: "lecture", title: "x"), slides).docType == "presentation")
        let long = String(repeating: "a", count: 79) + " b"
        #expect(r(.init(docType: "notes", title: long), doc).title == String(repeating: "a", count: 79))
        // cut by the length cap: back to the last word, without a dangling separator
        let cut = "Munkáltatói igazolás a folyamatos továbbképzés gyakorlati pontjainak jóváírásáho"
        #expect(r(.init(docType: "form", title: cut), doc).title
            == "Munkáltatói igazolás a folyamatos továbbképzés gyakorlati pontjainak")
        let dash = String(repeating: "x", count: 60) + " – " + String(repeating: "y", count: 17)
        #expect(r(.init(docType: "notes", title: dash), doc).title == String(repeating: "x", count: 60))
        let word = String(repeating: "a", count: 80)  // no word boundary in the second half: kept
        #expect(r(.init(docType: "notes", title: word), doc).title == word)
        #expect(r(.init(docType: "notes", title: "Short title"), doc).title == "Short title")
    }
}

@Suite struct ModelDescriptorTests {
    @Test func assemblesThePromptFromFixedParts() throws {
        let json = """
        {"format": 1, "name": "m", "promptVersion": "v3", "maxChars": 5, "maxTokens": 160, "userLanguage": "hu",
         "chat": {"beforeSystem": "<s>", "beforeUser": "</s><u>", "afterUser": "</u><a>"}, "answerPrefix": ""}
        """
        let d = try JSONDecoder().decode(ModelDescriptor.self, from: Data(json.utf8))
        let x = NamingInput(fileName: "a.txt", kind: "txt", text: "123456")
        let system = try #require(NamingContract.shared.systemPrompt(version: "v3"))
        #expect(d.prompt(for: x) == "<s>" + system + "</s><u>" + Naming.renderInput(x, maxChars: 5) + "</u><a>")
        #expect(d.prompt(for: x).contains("Text (truncated):\n\"\"\"\n12345\n\"\"\""))
    }

    @Test func extractRecordIsLenient() throws {
        let line = #"{"path": "/e/abc123/f.pdf", "metadata": {"fileName": "", "isScreenCapture": true}, "extracted": null}"#
        let r = try JSONDecoder().decode(ExtractRecord.self, from: Data(line.utf8))
        #expect(r.id == "abc123")
        #expect(r.input == NamingInput(fileName: "f.pdf", isScreenshot: true))
    }
}

@Suite struct DownloadReadinessTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    @Test func temporaryNames() {
        for p in ["/d/.com.google.Chrome.abc", "/d/Unconfirmed 123.crdownload", "/d/x.pdf.part", "/d/~$doc.docx",
                  "/d/x.pdf.download", "/d/x.pdf.download/x.pdf"] {
            #expect(DownloadReadiness.isTemporary(p), "\(p)")
        }
        #expect(!DownloadReadiness.isTemporary("/d/számla (1).pdf"))
    }

    @Test func readyOnceSizeIsStable() {
        var r = DownloadReadiness(stableFor: 1.5)
        var sizes = ["/d/a.pdf": Int64(100)]
        r.observe("/d/a.pdf", size: 100, at: at(0))
        #expect(r.tick(at: at(1), size: { sizes[$0] }, hasPartSibling: { _ in false }).isEmpty)
        sizes["/d/a.pdf"] = 200  // still growing → the clock restarts
        #expect(r.tick(at: at(1.6), size: { sizes[$0] }, hasPartSibling: { _ in false }).isEmpty)
        #expect(r.tick(at: at(3.0), size: { sizes[$0] }, hasPartSibling: { _ in false }).isEmpty)
        #expect(r.tick(at: at(3.2), size: { sizes[$0] }, hasPartSibling: { _ in false }) == [.downloaded("/d/a.pdf")])
        #expect(r.isIdle)
        // a later xattr event without a size change is not a new download
        r.observe("/d/a.pdf", size: 200, at: at(5))
        #expect(r.isIdle)
    }

    @Test func firefoxPlaceholderWaitsForPart() {
        var r = DownloadReadiness(stableFor: 1.5)
        r.observe("/d/8xg47MMB.pdf", size: 0, at: at(0))
        r.observe("/d/8xg47MMB.pdf.part", size: 5000, at: at(0))  // temporary: ignored
        #expect(r.tick(at: at(2), size: { _ in 0 }, hasPartSibling: { _ in true }).isEmpty)
        // the placeholder disappears when Firefox renames the finished file
        #expect(r.tick(at: at(4), size: { _ in nil }, hasPartSibling: { _ in false }).isEmpty)
        #expect(r.isIdle)
    }

    @Test func handledFilesAreNotReported() {
        var r = DownloadReadiness(stableFor: 1.5)
        r.markHandled("/d/2026-11-29 Számla - MVM.pdf", size: 10)
        r.observe("/d/2026-11-29 Számla - MVM.pdf", size: 10, at: at(0))
        #expect(r.isIdle)
    }

    /// A known file (there at start, reported, or the app's own) opened and saved by another app (Safari opens a PDF
    /// in Preview, the user fills in the form): modified, not a new download; once gone, the name is free again.
    @Test func knownFileSavedIsModifiedNotDownloaded() {
        var r = DownloadReadiness(stableFor: 1.5)
        var sizes = ["/d/form.pdf": Int64(100)]
        r.markHandled("/d/form.pdf", size: 100)
        r.observe("/d/form.pdf", size: 100, at: at(0))  // opened: xattrs written, same size
        #expect(r.isIdle)
        sizes["/d/form.pdf"] = 180  // saved by Preview
        r.observe("/d/form.pdf", size: 180, at: at(1))
        #expect(r.tick(at: at(2), size: { sizes[$0] }, hasPartSibling: { _ in false }).isEmpty)
        #expect(r.tick(at: at(2.6), size: { sizes[$0] }, hasPartSibling: { _ in false }) == [.modified("/d/form.pdf")])
        r.observe("/d/form.pdf", size: 180, at: at(3))
        #expect(r.isIdle)
        // moved away (renamed by the app, trashed), later downloaded again under the same name
        r.observe("/d/form.pdf", size: nil, at: at(4))
        r.observe("/d/form.pdf", size: 180, at: at(10))
        #expect(r.tick(at: at(12), size: { sizes[$0] }, hasPartSibling: { _ in false }) == [.downloaded("/d/form.pdf")])
    }
}

@Suite struct DownloadWatcherTests {
    @Test func reportsAFinishedFileOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (stream, cont) = AsyncStream.makeStream(of: URL.self)
        let watcher = DownloadWatcher(folder: dir, stableFor: 0.5) { cont.yield($0) }
        #expect(watcher.start())
        try await Task.sleep(for: .milliseconds(300))
        try Data("x".utf8).write(to: dir.appendingPathComponent("Unconfirmed 1.crdownload"))
        try Data("hello".utf8).write(to: dir.appendingPathComponent("doc.pdf"))
        Task {
            try await Task.sleep(for: .seconds(4))
            cont.finish()
        }
        var seen: [String] = []
        for await url in stream { seen.append(url.lastPathComponent) }
        watcher.stop()
        #expect(seen == ["doc.pdf"])
    }

    /// Files there before watching started are not downloads: opening one (xattrs) is not reported, saving one is
    /// reported as modified.
    @Test func filesThereAtStartAreNotDownloads() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.pdf")
        let edited = dir.appendingPathComponent("form.pdf")
        try Data("old".utf8).write(to: old)
        try Data("form".utf8).write(to: edited)
        enum Seen: Equatable { case ready(String), modified(String) }
        let (stream, cont) = AsyncStream.makeStream(of: Seen.self)
        let watcher = DownloadWatcher(folder: dir, stableFor: 0.5) { cont.yield(.ready($0.lastPathComponent)) }
            onModified: { cont.yield(.modified($0.lastPathComponent)) }
        #expect(watcher.start())
        try await Task.sleep(for: .milliseconds(300))
        let v = Data("x".utf8)
        _ = v.withUnsafeBytes { setxattr(old.path, "com.apple.lastuseddate#PS", $0.baseAddress, v.count, 0, 0) }
        try Data("form, filled in".utf8).write(to: edited, options: .atomic)  // a safe save: new inode, same path
        try Data("new".utf8).write(to: dir.appendingPathComponent("new.pdf"))
        Task {
            try await Task.sleep(for: .seconds(4))
            cont.finish()
        }
        var seen: [Seen] = []
        for await e in stream { seen.append(e) }
        watcher.stop()
        #expect(seen.contains(.ready("new.pdf")) && seen.contains(.modified("form.pdf")) && seen.count == 2)
    }
}

@Suite struct FileNamerTests {
    var namer: FileNamer {
        var n = FileNamer()
        n.timeZone = TimeZone(identifier: "Europe/Budapest")!
        return n
    }
    let date = Date(timeIntervalSince1970: 1_795_996_800)  // 2026-11-30 00:00 Budapest = 2026-11-29 23:00 UTC

    @Test func defaultTemplate() {
        let p = NamingPrediction(docType: "invoice", title: "Villamos energia", issuer: "MVM")
        #expect(namer.fileName(for: p, typeName: "Számla", downloadDate: date, originalName: "szla_123.PDF")
            == "Számla - Villamos energia - MVM - 2026-11-30.pdf")
    }

    @Test func partsInTheChosenOrder() {
        let p = NamingPrediction(docType: "invoice", title: "Villamos energia", issuer: "MVM")
        var n = namer
        n.parts = [.date, .type, .title, .issuer]  // a leading date is followed by a space, as before
        #expect(n.stem(for: p, typeName: "Számla", downloadDate: date) == "2026-11-30 Számla - Villamos energia - MVM")
        n.parts = [.title, .issuer, .date]  // type left out
        #expect(n.stem(for: p, typeName: "Számla", downloadDate: date) == "Villamos energia - MVM - 2026-11-30")
        n.parts = [.title]
        #expect(n.stem(for: .init(docType: "other"), typeName: "Egyéb", downloadDate: date) == "Egyéb")  // never empty
    }

    @Test func onlyFilesWithSomethingToGoOnAreNamed() {
        #expect(!ExtractedText(kind: "pdf", text: "  12/3  \n 4.5 ").isReadable)  // digits only
        #expect(!ExtractedText(kind: "image", text: "OK Cancel").isReadable)
        #expect(ExtractedText(kind: "pdf", text: "Számla – Villamos energia, MVM Next Energiakereskedelmi Zrt.").isReadable)
        #expect(!NamingPrediction(docType: "other").isInformative)
        #expect(!NamingPrediction(docType: "invoice", title: "  ", issuer: nil).isInformative)
        #expect(NamingPrediction(docType: "letter", issuer: "NAV").isInformative)
    }

    @Test func missingPartsAreLeftOut() {
        #expect(namer.fileName(for: .init(docType: "exam", title: "Analízis 1 ZH"), typeName: "ZH",
                               downloadDate: date, originalName: "zh") == "ZH - Analízis 1 ZH - 2026-11-30")
        #expect(namer.fileName(for: .init(docType: "letter", issuer: "NAV"), typeName: "Levél",
                               downloadDate: date, originalName: "a.pdf") == "Levél - NAV - 2026-11-30.pdf")
        #expect(namer.fileName(for: .init(docType: "contract", title: "Telekom", issuer: "Telekom"),
                               typeName: "Szerződés", downloadDate: date, originalName: "a.pdf")
            == "Szerződés - Telekom - 2026-11-30.pdf")
    }

    @Test func cleansAndShortens() {
        let p = NamingPrediction(docType: "guide", title: "Kitöltési útmutató: 2026/27 \n tanév", issuer: "OH")
        #expect(namer.fileName(for: p, typeName: "Útmutató", downloadDate: date, originalName: "u.pdf")
            == "Útmutató - Kitöltési útmutató- 2026-27 tanév - OH - 2026-11-30.pdf")
        let long = NamingPrediction(docType: "article", title: String(repeating: "word ", count: 40), issuer: "ACM")
        let name = namer.fileName(for: long, typeName: "Cikk", downloadDate: date, originalName: "a.pdf")
        #expect(name.count <= 120 + 4 && name.hasSuffix("… - ACM - 2026-11-30.pdf"))
        #expect(FileNamer.clean("..rejtett.") == "rejtett")
    }
}

@Suite struct FileRenamerTests {
    func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func renamesWithFreeNameAndUndoes() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("szla_123.pdf")
        try Data("abc".utf8).write(to: f)
        try Data("x".utf8).write(to: dir.appendingPathComponent("2026-11-30 Számla - MVM.pdf"))
        let name = try #require(try FileRenamer.plan(f, to: "2026-11-30 Számla - MVM.pdf"))
        #expect(name == "2026-11-30 Számla - MVM 2.pdf")
        #expect(try FileRenamer.plan(f, to: "szla_123.pdf") == nil)
        #expect(throws: FileRenamer.Failure.invalidName) { try FileRenamer.plan(f, to: "a/b.pdf") }
        #expect(throws: FileRenamer.Failure.fileChanged) { try FileRenamer.rename(f, to: name, expectedSize: 99) }
        let renamed = try FileRenamer.rename(f, to: name, expectedSize: 3)
        #expect(renamed.lastPathComponent == name && !FileManager.default.fileExists(atPath: f.path))

        let log = dir.appendingPathComponent("history/renames.jsonl")
        let history = RenameHistory(url: log)
        let r = RenameRecord(folder: dir.path, originalName: "szla_123.pdf", newName: name, size: 3)
        try history.append(r)
        try history.undo(r)
        #expect(FileManager.default.fileExists(atPath: f.path))
        // reloaded: one record, undone
        let again = RenameHistory(url: log)
        #expect(again.records.count == 1 && again.records[0].undone)
        let other = RenameRecord(folder: dir.path, originalName: "b.pdf", newName: "B.pdf", size: 1)
        try again.append(other)
        try again.remove(id: r.id)
        #expect(RenameHistory(url: log).records.map(\.id) == [other.id])
        try again.clear()
        #expect(again.records.isEmpty && RenameHistory(url: log).records.isEmpty)
        #expect(FileManager.default.fileExists(atPath: f.path))  // the file itself stays
    }

    @Test func movesIntoAFolderAndUndoesBack() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("szla_9.pdf")
        try Data("abcd".utf8).write(to: f)
        let target = dir.appendingPathComponent("Számlák/MVM", isDirectory: true)
        // same name, other folder: still a move
        #expect(try FileRenamer.plan(f, to: "szla_9.pdf", in: target) == "szla_9.pdf")
        // same folder in another spelling: nothing to do
        #expect(try FileRenamer.plan(f, to: "szla_9.pdf", in: URL(fileURLWithPath: dir.path + "/")) == nil)
        let name = try #require(try FileRenamer.plan(f, to: "2026-11-30 Számla - MVM.pdf", in: target))
        let moved = try FileRenamer.rename(f, to: name, in: target, expectedSize: 4)
        #expect(FileRenamer.isSameFolder(moved.deletingLastPathComponent(), target))
        #expect(!FileManager.default.fileExists(atPath: f.path))

        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        let r = RenameRecord(folder: dir.path, originalName: "szla_9.pdf", newName: name, newFolder: target.path, size: 4)
        #expect(r.moved && r.renamedURL.path == moved.path)
        try history.append(r)
        try history.undo(r)
        #expect(FileManager.default.fileExists(atPath: f.path) && !FileManager.default.fileExists(atPath: moved.path))
        #expect(RenameHistory(url: history.url).records.first?.newFolder == target.path)
    }

    /// A category folder renamed for the language: the records follow it, so undo still finds the files.
    @Test func historyFollowsARenamedFolder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        let prediction = NamingPrediction(docType: "exam", title: "Algebra", issuer: "SZTE")
        let moved = RenameRecord(folder: "/u/Downloads", originalName: "x.pdf", newName: "Exam - Algebra.pdf",
                                 newFolder: "/u/Downloads/Study/SZTE", size: 3,
                                 proposal: .init(name: "Exam - Algebra.pdf", folder: "/u/Downloads/Study/SZTE",
                                                 prediction: prediction, model: "m"))
        let resorted = RenameRecord(folder: "/u/Downloads/Study", originalName: "a.pdf", newName: "b.pdf", size: 1)
        let elsewhere = RenameRecord(folder: "/u/Downloads", originalName: "c.pdf", newName: "d.pdf",
                                     newFolder: "/u/Downloads/Studying", size: 1)
        for r in [moved, resorted, elsewhere] { try history.append(r) }
        let old = URL(fileURLWithPath: "/u/Downloads/Study"), new = URL(fileURLWithPath: "/u/Downloads/Tanulás")
        try history.relocate(from: old, to: new)
        let again = RenameHistory(url: history.url).records
        #expect(again.map(\.newFolder) == ["/u/Downloads/Tanulás/SZTE", nil, "/u/Downloads/Studying"])
        #expect(again[0].proposal?.folder == "/u/Downloads/Tanulás/SZTE" && again[0].folder == "/u/Downloads")
        #expect(again[1].folder == "/u/Downloads/Tanulás")
        #expect(again[2].folder == elsewhere.folder)  // "Studying" only starts like "Study": untouched (map above)
    }

    @Test func readsRecordsWrittenBeforeSorting() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("old.jsonl")
        let line = #"{"date":"2026-11-30T10:00:00Z","folder":"/x","id":"0E5B6A3C-6C58-4E4B-9F0E-0D3C9C1B2A11","#
            + #""newName":"B.pdf","originalName":"a.pdf","size":3,"undone":false}"# + "\n"
        try Data(line.utf8).write(to: log)
        let r = try #require(RenameHistory(url: log).records.first)
        #expect(r.newFolder == nil && !r.moved && r.renamedURL.path == "/x/B.pdf")
        #expect(r.proposal == nil)
    }

    /// The proposal is kept with the rename (and survives an undo): what the user changed is the model's correction.
    @Test func keepsTheProposal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("abc".utf8).write(to: dir.appendingPathComponent("Számla - Gáz - MVM.pdf"))
        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        let proposal = RenameRecord.Proposal(
            name: "Számla - Villamos energia - MVM.pdf", folder: dir.path + "/Számlák/MVM",
            prediction: NamingPrediction(docType: "invoice", title: "Villamos energia", issuer: "MVM"),
            model: "tuck-qwen3-4b-v6-q6g32")
        let r = RenameRecord(folder: dir.path, originalName: "szla.pdf", newName: "Számla - Gáz - MVM.pdf", size: 3,
                             proposal: proposal)
        try history.append(r)
        try history.undo(r)
        let again = try #require(RenameHistory(url: history.url).records.first)
        #expect(again.proposal == proposal && again.undone && again.newFolder == nil)
    }

    /// Saved by the app that had it open since the rename (Safari opened it in Preview): undo still works.
    @Test func undoAfterTheFileWasSaved() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("abc, filled in".utf8).write(to: dir.appendingPathComponent("new.pdf"))
        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        let r = RenameRecord(folder: dir.path, originalName: "old.pdf", newName: "new.pdf", size: 3)
        try history.append(r)
        try history.undo(r)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("old.pdf").path))
        let gone = RenameRecord(folder: dir.path, originalName: "a.pdf", newName: "missing.pdf", size: 3)
        #expect(throws: FileRenamer.Failure.fileChanged) { try history.undo(gone) }
    }

    @Test func undoRefusesATakenName() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("abc".utf8).write(to: dir.appendingPathComponent("new.pdf"))
        try Data("other".utf8).write(to: dir.appendingPathComponent("old.pdf"))
        let history = RenameHistory(url: dir.appendingPathComponent("h.jsonl"))
        let r = RenameRecord(folder: dir.path, originalName: "old.pdf", newName: "new.pdf", size: 3)
        #expect(throws: FileRenamer.Failure.nameTaken("old.pdf")) { try history.undo(r) }
    }
}

@Suite struct FilingTests {
    func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func everyDocumentTypeHasOneCategory() throws {
        let c = NamingContract.shared
        for t in c.docTypes.map(\.key) {
            let cats = DocCategory.allCases.filter { $0.docTypes.contains(t) }
            if c.skipDocTypes.contains(t) {
                #expect(cats.isEmpty, "\(t) is not a document")
            } else {
                #expect(cats.count == 1, "\(t) needs exactly one category")
            }
        }
        // no category names an unknown docType
        for cat in DocCategory.allCases { #expect(cat.docTypes.allSatisfy(c.isDocType)) }
        #expect(DocCategory(docType: "invoice") == .invoices && DocCategory(docType: "ticket") == .travel)
        #expect(DocCategory(docType: "photo") == nil && DocCategory(docType: "other") == .other)
        #expect(DocCategory(fileName: "x.EPUB") == .books && DocCategory(fileName: "x.pdf") == nil)
    }

    @Test func localBaseIsTheFilesFolderOutsideCategoryFolders() {
        let names = ["Invoices", "Számlák", "Rechnungen", "Travel", "Utazás"]
        let f = { (p: String) in URL(fileURLWithPath: p) }
        // a file anywhere: its own folder
        #expect(Filing.localBase(for: f("/Users/a/Documents/Scans/x.pdf"), categoryNames: names).path
            == "/Users/a/Documents/Scans")
        // already in a category folder, or in its issuer/year subfolder: the folder holding the category folder
        #expect(Filing.localBase(for: f("/Users/a/Documents/Scans/Számlák/x.pdf"), categoryNames: names).path
            == "/Users/a/Documents/Scans")
        #expect(Filing.localBase(for: f("/Users/a/Documents/Scans/invoices/MVM/x.pdf"), categoryNames: names).path
            == "/Users/a/Documents/Scans")
        // a category name deeper up does not count
        #expect(Filing.localBase(for: f("/Users/a/Travel/2025/Rome/x.pdf"), categoryNames: names).path
            == "/Users/a/Travel/2025/Rome")
    }

    @Test func categoryFoldersFollowTheLanguage() throws {
        let base = try tempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        for n in ["Study", "Útmutatók", "Számlák", "Invoices"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(n), withIntermediateDirectories: true)
        }
        let names = [  // Hungarian chosen: its name first
            ["Tanulás", "Study", "Lernen"],   // English folder → renamed
            ["Útmutatók", "Guides"],          // already right
            ["Számlák", "Invoices"],          // both exist → left alone, nothing merged
            ["Utazás", "Travel"],             // no folder yet
        ]
        let moves = Filing.languageRenames(in: base, names: names)
        #expect(moves.map { "\($0.from.lastPathComponent) → \($0.to.lastPathComponent)" } == ["Study → Tanulás"])
        #expect(moves.first?.to.deletingLastPathComponent().path == base.path)
    }

    @Test func pathsFollowARenamedFolder() {
        let old = URL(fileURLWithPath: "/u/Downloads/Study"), new = URL(fileURLWithPath: "/u/Downloads/Tanulás")
        #expect(Filing.relocated("/u/Downloads/Study", from: old, to: new) == "/u/Downloads/Tanulás")
        #expect(Filing.relocated("/u/Downloads/Study/SZTE/x.pdf", from: old, to: new) == "/u/Downloads/Tanulás/SZTE/x.pdf")
        #expect(Filing.relocated("/u/Downloads/Studying/x.pdf", from: old, to: new) == nil)
        #expect(Filing.relocated("/u/Downloads/x.pdf", from: old, to: new) == nil)
    }

    @Test func folderInsideBase() {
        let f = { (p: String) in URL(fileURLWithPath: p) }
        #expect(Filing.isInside(f("/Users/a/Downloads"), f("/Users/a/Downloads")))
        #expect(Filing.isInside(f("/Users/a/Downloads/Invoices/MVM"), f("/Users/a/Downloads/")))
        #expect(!Filing.isInside(f("/Users/a/Downloads2"), f("/Users/a/Downloads")))
        #expect(Filing.isInside(f("/tmp/x"), f("/private/tmp")))
    }

    @Test func matchesNamesOfOneOrganization() {
        #expect(Filing.sameOrganization("MVM Next", "MVM"))
        #expect(Filing.sameOrganization("Magyar Telekom Nyrt.", "Telekom"))
        #expect(Filing.sameOrganization("OTP Bank", "otp"))
        #expect(Filing.sameOrganization("SZTE", "Szegedi Tudományegyetem"))
        #expect(Filing.sameOrganization("Eötvös Loránd Tudományegyetem", "ELTE"))
        #expect(Filing.sameOrganization("AWS Inc", "Amazon Web Services"))  // initials, legal form ignored
        #expect(Filing.sameOrganization("NAV", "Nemzeti Adó- és Vámhivatal"))  // connective skipped
        #expect(Filing.sameOrganization("K&H Bank", "Kereskedelmi és Hitelbank"))
        #expect(!Filing.sameOrganization("AG", "Alpha Beta"))
        #expect(!Filing.sameOrganization("OTP Bank", "K&H Bank"))
        #expect(!Filing.sameOrganization("Bank", "OTP Bank"))  // a generic word alone matches only itself
        #expect(!Filing.sameOrganization("Lufthansa", "Wizz Air"))
    }

    @Test func issuerSubfolderReusesAnExistingOne() {
        #expect(Filing.issuerFolderName("MVM", existing: ["E.ON", "MVM Next"]) == "MVM Next")
        #expect(Filing.issuerFolderName("Wizz Air", existing: ["Lufthansa"]) == "Wizz Air")
        #expect(Filing.issuerFolderName("A/B: C.", existing: []) == "A-B- C")
        #expect(Filing.issuerFolderName("   ", existing: []) == nil)
        let long = String(repeating: "x", count: 90)
        #expect(Filing.issuerFolderName(long, existing: [])?.count == Filing.maxSubfolderLength)
    }

    @Test func destinationInsideTheCategoryFolder() throws {
        let base = try tempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        // the folder is found under another language's name
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Invoices/MVM Next"),
                                                withIntermediateDirectories: true)
        let cat = Filing.categoryFolder(in: base, names: ["Számlák", "Invoices"])
        #expect(cat.lastPathComponent == "Invoices")
        #expect(Filing.categoryFolder(in: base, names: ["Utazás", "Travel"]).lastPathComponent == "Utazás")

        let date = ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z")!
        let utc = TimeZone(identifier: "UTC")!
        let p = NamingPrediction(docType: "invoice", title: "Villamos energia", issuer: "MVM")
        #expect(Filing.folder(for: p, in: cat, scheme: .issuer, downloadDate: date, timeZone: utc).lastPathComponent
                == "MVM Next")
        #expect(Filing.folder(for: p, in: cat, scheme: .year, downloadDate: date, timeZone: utc).lastPathComponent
                == "2026")
        #expect(Filing.folder(for: p, in: cat, scheme: .none, downloadDate: date) == cat)
        let noIssuer = NamingPrediction(docType: "invoice", title: "Áram")
        #expect(Filing.folder(for: noIssuer, in: cat, scheme: .issuer, downloadDate: date) == cat)
        // a missing category folder is fine: a new issuer folder is planned inside it
        let travel = base.appendingPathComponent("Utazás")
        let t = NamingPrediction(docType: "ticket", issuer: "Wizz Air")
        #expect(Filing.folder(for: t, in: travel, scheme: .issuer, downloadDate: date).path
                == travel.appendingPathComponent("Wizz Air").path)
    }
}

@Suite struct OwnRenameTests {
    /// The app's rename (and undo) in the watched folder must not come back as a new download.
    @Test func ownRenameIsNotANewDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (stream, cont) = AsyncStream.makeStream(of: URL.self)
        let watcher = DownloadWatcher(folder: dir, stableFor: 0.5) { cont.yield($0) }
        #expect(watcher.start())
        try await Task.sleep(for: .milliseconds(300))
        try Data("hello".utf8).write(to: dir.appendingPathComponent("szla_1.pdf"))
        var it = stream.makeAsyncIterator()
        let first = try #require(await it.next())
        #expect(first.lastPathComponent == "szla_1.pdf")

        let name = try #require(try FileRenamer.plan(first, to: "2026-11-30 Számla - MVM.pdf"))
        watcher.markHandled(name: name, size: 5)
        let renamed = try FileRenamer.rename(first, to: name, expectedSize: 5)
        let history = RenameHistory(url: dir.appendingPathComponent(".history.jsonl"))
        let r = RenameRecord(folder: dir.path, originalName: "szla_1.pdf", newName: renamed.lastPathComponent, size: 5)
        try history.append(r)
        watcher.markHandled(name: "szla_1.pdf", size: 5)
        try history.undo(r)
        Task {
            try await Task.sleep(for: .seconds(3))
            cont.finish()
        }
        var later: [String] = []
        while let u = await it.next() { later.append(u.lastPathComponent) }
        watcher.stop()
        #expect(later.isEmpty)
    }
}


@Suite struct ModelDownloadTests {
    func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A "published" model under `server/<id>/` and its catalog entry.
    func publish(_ files: [String: Data], id: String, in server: URL) throws -> ModelCatalog.Model {
        var entries: [ModelCatalog.File] = []
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            let u = server.appendingPathComponent(id).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: u)
            entries.append(.init(path: path, size: Int64(data.count), sha256: try ModelDownloader.sha256(of: u)))
        }
        return .init(id: id, kind: .fast, peakMemoryGB: 1, msPerDocument: 1, heldOutAccepted: 1, files: entries)
    }

    @Test func urlsFromTheSourceTemplate() {
        let m = ModelCatalog.Model(id: "m-1", kind: .accurate, peakMemoryGB: 4, msPerDocument: 800,
                                   heldOutAccepted: 58, files: [])
        let f = ModelCatalog.File(path: "sub dir/model.safetensors", size: 1, sha256: "")
        #expect(ModelCatalog.url(of: f, in: m, source: "https://example.org/owner/{id}/resolve/main/")?.absoluteString
                == "https://example.org/owner/m-1/resolve/main/sub%20dir/model.safetensors")
        #expect(ModelCatalog.url(of: f, in: m, source: "file:///models/{id}")?.absoluteString
                == "file:///models/m-1/sub%20dir/model.safetensors")
    }

    @Test func downloadsAndChecksAModel() async throws {
        let server = try tempDir(), root = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: server)
            try? FileManager.default.removeItem(at: root)
        }
        let big = Data((0 ..< 3_000_000).map { UInt8($0 % 251) })
        let model = try publish(["config.json": Data("{}".utf8), "model.safetensors": big, "tok/t.json": Data("t".utf8)],
                                id: "tiny", in: server)
        let source = server.standardizedFileURL.path + "/{id}/"
        let fileSource = URL(fileURLWithPath: source).absoluteString.removingPercentEncoding!
        let seen = Seen()
        let folder = try await ModelDownloader().download(model, source: fileSource, into: root) { seen.add($0) }
        #expect(folder.lastPathComponent == "tiny")
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == big)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tiny.partial").path))
        #expect(ModelDownloader.isComplete(model, at: folder))
        #expect(seen.last?.phase == .verifying && seen.last?.fraction == 1)
        // already there: nothing to download
        let again = try await ModelDownloader().download(model, source: "file:///nowhere/{id}/", into: root) { _ in }
        #expect(again == folder)
    }

    @Test func aWrongChecksumIsRejected() async throws {
        let server = try tempDir(), root = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: server)
            try? FileManager.default.removeItem(at: root)
        }
        var model = try publish(["config.json": Data("{}".utf8)], id: "bad", in: server)
        model.files[0].sha256 = String(repeating: "0", count: 64)
        await #expect(throws: ModelDownloader.Failure.checksumMismatch(file: "config.json")) {
            let source = URL(fileURLWithPath: server.path + "/{id}/").absoluteString.removingPercentEncoding!
            _ = try await ModelDownloader().download(model, source: source, into: root) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("bad").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("bad.partial/config.json").path))
    }
}

/// Progress reports collected from the downloader's queue.
final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ModelDownloader.Progress] = []
    func add(_ p: ModelDownloader.Progress) { lock.withLock { items.append(p) } }
    var last: ModelDownloader.Progress? { lock.withLock { items.last } }
}
