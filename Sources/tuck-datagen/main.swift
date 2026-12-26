// Developer tool for training-data generation (not part of the app).
//   tuck-datagen render JOBS.jsonl   – one job per line, rendered in order; prints one JSON result line per job
// Job kinds:
//   {"kind": "pdf", "html": "in.html", "out": "out.pdf"}
//       HTML → paginated A4 PDF through WebKit's print path (real page breaks, selectable text layer – like
//       "Print → Save as PDF" in a browser).
//   {"kind": "screenshot", "html": "in.html" | "url": "https://…", "out": "out.png", "width": 1440, "height": 900,
//    "scale": 2, "scroll": 0.3}
//       Viewport snapshot as PNG (what a window or selection screenshot of that content would contain); scroll =
//       fraction of the scrollable height to scroll down first.
//   {"kind": "scan", "pdf": "in.pdf", "out": "out.pdf" | "out.jpg", "dpi": 150, "seed": 7, "pages": 3}
//       Simulated scan: rasterize, grayscale, small rotation, blur, noise, JPEG; .pdf → image-only PDF (no text
//       layer), .jpg → first page only (like a phone photo of a printout).
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import PDFKit
import WebKit

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

struct Job: Decodable {
    var kind: String
    var html: String?
    var url: String?
    var pdf: String?
    var out: String
    var width: Double?
    var height: Double?
    var scale: Double?
    var dpi: Double?
    var seed: UInt64?
    var pages: Int?
    var scroll: Double?
}

struct Result: Encodable {
    var out: String
    var ok: Bool
    var error: String?
    var pages: Int?
    var ms: Double
}

// MARK: - WebKit

@MainActor
final class Loader: NSObject, WKNavigationDelegate {
    private var cont: CheckedContinuation<Void, Error>?

    func load(_ web: WKWebView, html: URL?, url: URL?) async throws {
        web.navigationDelegate = self
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            cont = c
            if let html {
                web.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
            } else if let url {
                web.load(URLRequest(url: url, timeoutInterval: 30))
            }
            // Pages that never finish loading (long polling, a stuck resource): take what is rendered by then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                MainActor.assumeIsolated {
                    self?.cont?.resume()
                    self?.cont = nil
                }
            }
        }
        // web fonts and late layout
        try await Task.sleep(for: .milliseconds(url != nil ? 1500 : 150))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        cont?.resume()
        cont = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        cont?.resume(throwing: error)
        cont = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        cont?.resume(throwing: error)
        cont = nil
    }
}

@MainActor
func makeWebView(width: Double, height: Double) -> (WKWebView, NSWindow) {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = .nonPersistent()
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: cfg)
    // Printing and snapshots need the view in a window; it is never shown.
    let win = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.isReleasedWhenClosed = false  // ARC owns it; the default would over-release on close()
    win.contentView = web
    return (web, win)
}

@MainActor
func renderPDF(html: URL, out: URL) async throws -> Int {
    let (web, win) = makeWebView(width: 794, height: 1123)
    defer { win.close() }
    try await Loader().load(web, html: html, url: nil)

    let info = NSPrintInfo()
    info.paperSize = NSSize(width: 595.28, height: 841.89)  // A4 in points
    info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 36; info.rightMargin = 36
    info.horizontalPagination = .fit
    info.verticalPagination = .automatic
    info.isHorizontallyCentered = false
    info.isVerticallyCentered = false
    info.jobDisposition = .save
    info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = out
    let op = web.printOperation(with: info)
    op.showsPrintPanel = false
    op.showsProgressPanel = false
    // WKWebView's print operation lays out asynchronously; runModal drives it to completion without UI.
    op.view?.frame = web.bounds
    let done = PrintDone()
    let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        done.set(c)
        op.runModal(for: win, delegate: done, didRun: #selector(PrintDone.done(_:success:context:)), contextInfo: nil)
    }
    guard ok, let doc = PDFDocument(url: out) else { throw NSError(domain: "render", code: 1) }
    return doc.pageCount
}

/// The print operation finishes on a background thread, so the callback must not be actor-isolated.
final class PrintDone: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    func set(_ c: CheckedContinuation<Bool, Never>) { lock.withLock { cont = c } }
    @objc func done(_ op: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        let c = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { cont = nil }
            return cont
        }
        c?.resume(returning: success)
    }
}

@MainActor
func renderScreenshot(html: URL?, url: URL?, out: URL, width: Double, height: Double, scale: Double,
                      scroll: Double) async throws {
    let (web, win) = makeWebView(width: width, height: height)
    defer { win.close() }
    try await Loader().load(web, html: html, url: url)
    if scroll > 0 {
        _ = try? await web.evaluateJavaScript(
            "window.scrollTo(0, Math.max(0, document.documentElement.scrollHeight - window.innerHeight) * \(scroll)); 0")
        try await Task.sleep(for: .milliseconds(400))
    }
    let cfg = WKSnapshotConfiguration()
    cfg.rect = NSRect(x: 0, y: 0, width: width, height: height)
    // snapshotWidth is in points; the bitmap gets the window's backing scale on top of it
    cfg.snapshotWidth = NSNumber(value: width * scale / Double(win.backingScaleFactor))
    let img = try await web.takeSnapshot(configuration: cfg)
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw NSError(domain: "snapshot", code: 1) }
    let rep = NSBitmapImageRep(cgImage: cg)
    try rep.representation(using: .png, properties: [:])!.write(to: out)
}

// MARK: - Scan simulation

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

let ciContext = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceGray()])

func rasterize(_ page: CGPDFPage, dpi: Double) -> CGImage? {
    let box = page.getBoxRect(.cropBox)
    let s = dpi / 72
    let w = Int(box.width * s), h = Int(box.height * s)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: s, y: s)
    ctx.translateBy(x: -box.minX, y: -box.minY)
    ctx.drawPDFPage(page)
    return ctx.makeImage()
}

/// Scanner-like degradation: slight rotation, blur, paper tone, sensor noise, contrast.
func degrade(_ img: CGImage, rng: inout SplitMix) -> CGImage? {
    var ci = CIImage(cgImage: img)
    let ext = ci.extent
    let angle = Double.random(in: -1.2 ... 1.2, using: &rng) * .pi / 180
    ci = ci.transformed(by: CGAffineTransform(translationX: -ext.midX, y: -ext.midY)
        .concatenating(CGAffineTransform(rotationAngle: angle))
        .concatenating(CGAffineTransform(translationX: ext.midX, y: ext.midY)))
    ci = ci.composited(over: CIImage(color: CIColor(red: 0.97, green: 0.97, blue: 0.96)).cropped(to: ext)).cropped(to: ext)
    let blur = CIFilter.gaussianBlur()
    blur.inputImage = ci.clampedToExtent()
    blur.radius = Float(Double.random(in: 0.3 ... 1.1, using: &rng))
    ci = blur.outputImage!.cropped(to: ext)
    let noise = CIFilter.randomGenerator().outputImage!
        .transformed(by: CGAffineTransform(translationX: Double.random(in: 0 ... 500, using: &rng), y: 0))
        .cropped(to: ext)
    let mono = CIFilter.colorControls()
    mono.inputImage = noise
    mono.saturation = 0
    mono.brightness = -0.5
    mono.contrast = Float(Double.random(in: 0.05 ... 0.15, using: &rng))
    let add = CIFilter.additionCompositing()
    add.inputImage = mono.outputImage
    add.backgroundImage = ci
    let cc = CIFilter.colorControls()
    cc.inputImage = add.outputImage
    cc.saturation = 0
    cc.contrast = Float(Double.random(in: 1.0 ... 1.35, using: &rng))
    cc.brightness = Float(Double.random(in: -0.04 ... 0.04, using: &rng))
    return ciContext.createCGImage(cc.outputImage!.cropped(to: ext), from: ext)
}

func jpegData(_ img: CGImage, quality: Double) -> Data? {
    NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: quality])
}

func renderScan(pdf: URL, out: URL, dpi: Double, seed: UInt64, maxPages: Int) throws -> Int {
    guard let doc = CGPDFDocument(pdf as CFURL) else { throw NSError(domain: "scan", code: 1) }
    var rng = SplitMix(state: seed)
    let n = min(doc.numberOfPages, out.pathExtension.lowercased() == "pdf" ? maxPages : 1)
    var images: [Data] = []
    for i in 1 ... max(1, n) {
        guard let page = doc.page(at: i), let img = rasterize(page, dpi: dpi), let d = degrade(img, rng: &rng),
              let jpg = jpegData(d, quality: Double.random(in: 0.45 ... 0.8, using: &rng)) else { continue }
        images.append(jpg)
    }
    guard !images.isEmpty else { throw NSError(domain: "scan", code: 2) }
    if out.pathExtension.lowercased() == "pdf" {
        // Image-only PDF, page size from the scan resolution (like a scanner's output)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw NSError(domain: "scan", code: 3) }
        for jpg in images {
            guard let src = CGImageSourceCreateWithData(jpg as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
            var box = CGRect(x: 0, y: 0, width: Double(img.width) * 72 / dpi, height: Double(img.height) * 72 / dpi)
            ctx.beginPage(mediaBox: &box)
            ctx.draw(img, in: box)
            ctx.endPage()
        }
        ctx.closePDF()
        try (data as Data).write(to: out)
    } else {
        try images[0].write(to: out)
    }
    return images.count
}

// MARK: - main

@MainActor
func run() async {
    var args = Array(CommandLine.arguments.dropFirst())
    guard args.count == 2, args.removeFirst() == "render" else { fail("usage: tuck-datagen render JOBS.jsonl") }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    guard let text = try? String(contentsOfFile: args[0], encoding: .utf8) else { fail("cannot read \(args[0])") }
    let dec = JSONDecoder()
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
        let t0 = ContinuousClock.now
        var res = Result(out: "", ok: false, ms: 0)
        do {
            let job = try dec.decode(Job.self, from: Data(line.utf8))
            res.out = job.out
            let out = URL(fileURLWithPath: job.out).absoluteURL
            try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch job.kind {
            case "pdf":
                guard let h = job.html else { throw NSError(domain: "job: html missing", code: 0) }
                res.pages = try await renderPDF(html: URL(fileURLWithPath: h).absoluteURL, out: out)
            case "screenshot":
                try await renderScreenshot(html: job.html.map { URL(fileURLWithPath: $0).absoluteURL }, url: job.url.flatMap(URL.init(string:)),
                                           out: out, width: job.width ?? 1440, height: job.height ?? 900, scale: job.scale ?? 2,
                                           scroll: job.scroll ?? 0)
                res.pages = 1
            case "scan":
                guard let p = job.pdf else { throw NSError(domain: "job: pdf missing", code: 0) }
                res.pages = try renderScan(pdf: URL(fileURLWithPath: p).absoluteURL, out: out, dpi: job.dpi ?? 150,
                                           seed: job.seed ?? 1, maxPages: job.pages ?? 3)
            default:
                throw NSError(domain: "unknown kind \(job.kind)", code: 0)
            }
            res.ok = true
        } catch {
            res.error = "\(error)"
        }
        let d = ContinuousClock.now - t0
        res.ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        if let data = try? enc.encode(res) { FileHandle.standardOutput.write(data + Data("\n".utf8)) }
    }
}

await run()
