import Foundation
import ImageIO

/// File-level signals used for naming: source URL, download date, whether it is a screenshot.
/// Read directly from xattrs – Spotlight (`MDItem`) is still empty right after a download.
public struct FileMetadata: Sendable, Codable, Equatable {
    public struct Quarantine: Sendable, Codable, Equatable {
        public var flags: String
        public var date: Date?
        /// e.g. Safari, Google Chrome, Firefox, sharingd (AirDrop), Messages
        public var agent: String
        public var uuid: String

        /// `com.apple.quarantine` – "flags;hex-unix-time;agent;UUID"
        public init?(_ s: String) {
            let p = s.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            guard p.count >= 3 else { return nil }
            flags = p[0]
            // Extracted/copied files may carry "0081;00000000;;" → 0 means no timestamp
            date = UInt64(p[1], radix: 16).flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
            agent = Self.unescape(p[2])
            uuid = p.count > 3 ? p[3] : ""
        }

        /// The agent name contains `\xHH` escapes (e.g. `Microsoft\x20Word`).
        static func unescape(_ s: String) -> String {
            guard s.contains("\\x") else { return s }
            var bytes: [UInt8] = []
            var it = Array(s.utf8)[...]
            while let c = it.popFirst() {
                if c == UInt8(ascii: "\\"), it.first == UInt8(ascii: "x"), it.count >= 3,
                   let v = UInt8(String(decoding: it.dropFirst().prefix(2), as: UTF8.self), radix: 16) {
                    bytes.append(v); it = it.dropFirst(3)
                } else { bytes.append(c) }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    public var fileName: String
    public var size: Int64?
    /// `kMDItemWhereFroms`: [download URL, referrer]. Often contains a signed token → must never be logged.
    public var whereFroms: [String]?
    public var quarantine: Quarantine?
    /// Written by Safari only.
    public var downloadedDate: Date?
    public var addedToDirectory: Date?
    public var created: Date?
    public var modified: Date?
    /// Images: `kMDItemIsScreenCapture`; video: `kMDItemIsScreenRecording`.
    public var isScreenCapture: Bool?
    public var isScreenRecording: Bool?
    /// selection / window / display
    public var screenCaptureType: String?
    /// EXIF UserComment – "Screenshot", also on iPhone screenshots (which have no xattr).
    public var exifUserComment: String?

    /// The date used in the name: the earliest of the quarantine timestamp, Safari's download date and the date added
    /// to the folder. A sandboxed app that saves the file (Preview, TextEdit) rewrites the quarantine with the save time
    /// (`0083;<now>;Preview;`), while the date added stays; a move to another folder or a
    /// migration sets a later date added, while the quarantine stays.
    public var downloadDate: Date? { [quarantine?.date, downloadedDate, addedToDirectory].compactMap(\.self).min() }
    public var isScreenshot: Bool {
        isScreenCapture == true || isScreenRecording == true || exifUserComment == "Screenshot"
    }
    /// Host of the source URL (also handles the `blob:https://…` form).
    public var sourceHost: String? {
        guard var s = whereFroms?.first else { return nil }
        if s.hasPrefix("blob:") { s.removeFirst(5) }
        return URL(string: s)?.host()
    }

    public init(url: URL) {
        let path = url.path
        fileName = url.lastPathComponent
        let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .addedToDirectoryDateKey, .creationDateKey,
                                                   .contentModificationDateKey])
        size = rv?.fileSize.map(Int64.init)
        addedToDirectory = rv?.addedToDirectoryDate
        created = rv?.creationDate
        modified = rv?.contentModificationDate
        whereFroms = Self.plist(path, "com.apple.metadata:kMDItemWhereFroms") as? [String]
        quarantine = Self.xattr(path, "com.apple.quarantine").flatMap { String(data: $0, encoding: .utf8) }.flatMap(Quarantine.init)
        downloadedDate = (Self.plist(path, "com.apple.metadata:kMDItemDownloadedDate") as? [Date])?.first
        // There is no SDK constant for kMDItemIsScreenCapture
        isScreenCapture = (Self.plist(path, "com.apple.metadata:kMDItemIsScreenCapture") as? NSNumber)?.boolValue
        isScreenRecording = (Self.plist(path, "com.apple.metadata:kMDItemIsScreenRecording") as? NSNumber)?.boolValue
        screenCaptureType = Self.plist(path, "com.apple.metadata:kMDItemScreenCaptureType") as? String
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exifUserComment = exif[kCGImagePropertyExifUserComment] as? String
        }
    }

    static func xattr(_ path: String, _ name: String) -> Data? {
        let len = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard len > 0 else { return nil }
        var buf = Data(count: len)
        let r = buf.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, len, 0, XATTR_NOFOLLOW) }
        return r == len ? buf : nil
    }

    static func plist(_ path: String, _ name: String) -> Any? {
        xattr(path, name).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) }
    }
}
