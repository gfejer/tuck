import Foundation
import UniformTypeIdentifiers

/// A folder files are sorted into: a kind of file ("Archives") or a category of documents ("Invoices and Receipts").
/// The raw value is the key of its settings and of its name in every language; it is unique across both.
public protocol SortTarget: Sendable {
    var rawValue: String { get }
}

/// What a file is, by its format: the top level of the sorted folder. Documents are divided further by their content
/// (`DocCategory`, from the naming model); for every other kind the format says enough and no model is needed.
public enum FileKind: String, CaseIterable, Codable, Sendable, Identifiable, SortTarget {
    case documents, images, audio, video, archives, installers, diskImages, torrents, code, data, models3D, design,
         fonts, aiModels

    public var id: String { rawValue }

    /// The kind of the file at `url`; nil: unknown, or a file that must stay where it is (`staysInPlace`).
    /// Reads the first bytes only for the few extensions that mean two things (.ts, .key).
    public init?(url: URL) {
        self.init(fileName: url.lastPathComponent, header: { Self.header(of: url) })
    }

    /// `header`: the file's first bytes, asked for only if the extension is ambiguous.
    public init?(fileName: String, header: () -> Data? = { nil }) {
        let name = fileName.lowercased() as NSString
        let ext = name.pathExtension
        guard !ext.isEmpty, !Self.staysInPlace.contains(ext) else { return nil }
        switch ext {
        case "ts", "mts":  // TypeScript, or an MPEG transport stream (a sync byte every 188 bytes, or 192 in .mts)
            self = header().map(Self.isTransportStream) == true ? .video : .code
            return
        case "key":  // Keynote (a zip), or a private key, which stays
            guard header()?.starts(with: Data("PK".utf8)) == true else { return nil }
            self = .documents
            return
        case "gz", "bz2", "xz", "zst", "lz4", "lzma", "z":  // one compressed file: what is inside ("disk.img.xz")
            let inner = Self.byExtension[(name.deletingPathExtension as NSString).pathExtension]
            self = inner ?? .archives
            return
        default: break
        }
        if let kind = Self.byExtension[ext] {
            self = kind
        } else if Self.isVolume(name) {
            self = .archives
        } else if let kind = UTType(filenameExtension: ext).flatMap(Self.init(type:)) {
            self = kind
        } else {
            return nil
        }
    }

    /// Formats not in the table, by what the system (and the installed apps) say about them.
    private init?(type: UTType) {
        let families: [(UTType, FileKind)] = [
            (.pdf, .documents), (.presentation, .documents), (.spreadsheet, .documents), (.epub, .documents),
            (.sourceCode, .code), (.script, .code), (.diskImage, .diskImages), (.archive, .archives),
            (.font, .fonts), (.threeDContent, .models3D), (.audio, .audio), (.movie, .video), (.image, .images),
            (.json, .data), (.xml, .data), (.propertyList, .data), (.database, .data),
        ]
        guard let match = families.first(where: { type.conforms(to: $0.0) }) else { return nil }
        self = match.1
    }

    /// Never moved: another program finds them by their path (password databases, keys, VPN profiles), or they are
    /// still being written.
    static let staysInPlace: Set<String> = [
        "kdbx", "kdb", "1pux", "opvault", "agilekeychain", "keychain-db", "pem", "p12", "pfx", "p8", "cer", "crt", "der",
        "csr", "ppk", "gpg", "asc", "ovpn", "mobileconfig", "mobileprovision", "sparsebundle",
        "crdownload", "download", "part", "partial", "tmp", "aria2", "!ut", "!qb",
    ]

    /// Extensions per kind. Table first, system second: it gives the same answer on every Mac, whatever is installed.
    static let extensions: [FileKind: String] = [
        .documents: """
            pdf doc docx docm dot dotx rtf rtfd odt ott pages wpd wps tex ps xps oxps txt text md markdown rst html htm \
            mht mhtml webarchive ppt pptx pptm pps ppsx pot potx odp otp xls xlsx xlsm xlsb xlt xltx ods ots numbers csv \
            tsv eml emlx msg epub mobi azw azw3 kfx fb2 lit djvu djv cbz cbr cb7 cbt
            """,
        .images: """
            jpg jpeg jpe jfif png gif webp avif heic heif hif tif tiff bmp ico icns svg svgz tga pcx ppm pgm pbm pnm qoi \
            jxl jp2 j2k jpf exr hdr dng cr2 cr3 crw nef nrw arw srf sr2 orf rw2 raf pef srw x3f rwl iiq 3fr erf
            """,
        .audio: """
            mp3 m4a m4b m4p aac flac alac wav wave aif aiff aifc ogg oga opus wma ape wv mka mpc dsf dff amr ac3 eac3 dts \
            au caf ra mid midi m3u m3u8 pls cue sf2 sfz als alp adg flp cpr ptx rpp band nki kmp aax aaxc
            """,
        .video: """
            mp4 m4v mov qt mkv webm avi wmv flv f4v mpg mpeg mpe m2v m2ts vob ogv 3gp 3g2 asf rm rmvb divx mxf dv y4m srt \
            vtt ass ssa sub idx fcpxml prproj aep drp
            """,
        .archives: """
            zip zipx 7z rar tar tgz tbz tbz2 txz tzst tlz sit sitx lz lzh lha arj ace cab cpio ar xar aar arc zoo par2 \
            br war ear
            """,
        .installers: """
            dmg pkg mpkg xip exe msi msix msixbundle appx appxbundle deb rpm appimage flatpak flatpakref snap apk apks \
            xapk aab ipa jar jnlp crx xpi safariextz vsix alfredworkflow shortcut
            """,
        .diskImages: """
            iso img cdr nrg mdf mds toast sparseimage vhd vhdx vmdk vdi qcow qcow2 ova ovf wim esd swm hdd uf2
            """,
        .torrents: "torrent",
        .code: """
            py pyw pyi ipynb js mjs cjs jsx tsx cts vue svelte astro swift m mm h hh hpp hxx c cc cpp cxx ino cs fs vb \
            java kt kts groovy gradle scala clj go rs rb erb php pl pm r jl lua dart ex exs erl hs ml elm nim zig sh bash \
            zsh fish command ps1 psm1 bat cmd vbs ahk applescript scpt asm s css scss sass less wasm patch diff cmake \
            mk tf sol vhdl sv svh pde proto graphql coffee f90 f95 pas d v
            """,
        .data: """
            json jsonl ndjson json5 geojson xml xsd xsl xslt yaml yml toml ini cfg conf plist sql sqlite \
            sqlite3 db db3 mdb accdb dbf parquet feather arrow avro orc h5 hdf5 hdf nc mat npy npz pkl pickle rds rdata \
            sav dta por log pcap pcapng har gpx kml kmz tcx fit shp shx osm pbf mbtiles ics vcf bib ris
            """,
        .models3D: """
            stl 3mf obj mtl amf ply gcode bgcode gco g x3g ufp ctb cbddlp chitubox photon step stp iges igs brep x_t x_b \
            sat sldprt sldasm slddrw prt ipt iam catpart catproduct f3d f3z fcstd scad 3dm skp dwg dxf dwf dwt dgn rvt \
            rfa ifc blend blend1 fbx dae glb gltf usd usda usdc usdz 3ds max ma mb c4d lwo zpr ztl vrm vox abc \
            kicad_pcb kicad_sch kicad_pro kicad_mod brd sch gbr gbl gtl drl
            """,
        .design: """
            psd psb ai eps indd idml indt xd sketch fig afdesign afphoto afpub afbrush xcf kra ora clip procreate \
            abr atn asl acv lut cube 3dl lrtemplate lrcat xmp dcp icc icm ase aco graffle vsd vsdx drawio excalidraw
            """,
        .fonts: "ttf otf ttc otc woff woff2 eot dfont pfb pfm afm bdf pcf fnt glyphs ufo sfd",
        .aiModels: """
            safetensors gguf ggml pt pth ckpt onnx tflite mlmodel mlpackage mlmodelc keras pb caffemodel prototxt
            """,
    ]

    /// A few formats people know, for the settings.
    public var examples: [String] {
        switch self {
        case .documents: ["pdf", "docx", "xlsx", "epub"]
        case .images: ["jpg", "png", "heic", "svg"]
        case .audio: ["mp3", "flac", "wav", "m4a"]
        case .video: ["mp4", "mkv", "mov", "srt"]
        case .archives: ["zip", "rar", "7z", "tar.gz"]
        case .installers: ["dmg", "pkg", "exe", "apk"]
        case .diskImages: ["iso", "img", "vmdk"]
        case .torrents: ["torrent"]
        case .code: ["py", "js", "swift", "sh"]
        case .data: ["json", "xml", "sql", "yaml"]
        case .models3D: ["stl", "3mf", "step", "dwg"]
        case .design: ["psd", "ai", "sketch", "fig"]
        case .fonts: ["ttf", "otf", "woff"]
        case .aiModels: ["gguf", "safetensors", "pth"]
        }
    }

    static let byExtension: [String: FileKind] = {
        var out: [String: FileKind] = [:]
        for (kind, list) in extensions { for e in list.split(whereSeparator: \.isWhitespace) { out[String(e)] = kind } }
        return out
    }()

    /// A piece of a multi-volume archive: "x.r00", "x.z01", "x.7z.001".
    private static func isVolume(_ name: NSString) -> Bool {
        let ext = name.pathExtension
        if ext.wholeMatch(of: /[rz]\d\d/) != nil { return true }
        guard ext.wholeMatch(of: /\d{3}/) != nil else { return false }
        return ["7z", "zip", "rar", "tar"].contains((name.deletingPathExtension as NSString).pathExtension)
    }

    static func isTransportStream(_ d: Data) -> Bool {
        func sync(_ offset: Int, _ packet: Int) -> Bool {
            d.count > offset + packet && d[d.startIndex + offset] == 0x47 && d[d.startIndex + offset + packet] == 0x47
        }
        return sync(0, 188) || sync(4, 192)
    }

    static func header(of url: URL, count: Int = 512) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: count)
    }
}
