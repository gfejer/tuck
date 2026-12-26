import Foundation

/// A version number such as "0.2" or "26.1.3", compared number by number: 0.10 is newer than 0.9, and 1 is 1.0.
public struct VersionNumber: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    /// As written.
    public let description: String
    /// Without the zeros at the end.
    private let numbers: [Int]

    /// nil for anything but numbers and dots.
    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        var numbers: [Int] = []
        for p in parts {
            guard p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else { return nil }
            numbers.append(n)
        }
        while numbers.last == 0 { numbers.removeLast() }
        description = string
        self.numbers = numbers
    }

    public init(_ v: OperatingSystemVersion) {
        self.init("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")!
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let s = try c.decode(String.self)
        guard let v = Self(s) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a version number: \(s)")
        }
        self = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }

    public static func == (a: Self, b: Self) -> Bool { a.numbers == b.numbers }
    public static func < (a: Self, b: Self) -> Bool { a.numbers.lexicographicallyPrecedes(b.numbers) }
    public func hash(into hasher: inout Hasher) { hasher.combine(numbers) }
}

/// What is new: `updates.json` in the public repository, the one small file the app reads when it looks for updates
/// (written by App/make-update-list.py). Every released version keeps reading it: fields may be added, but never get
/// another meaning, and a model this version cannot read or run is skipped.
public struct UpdateList: Sendable, Codable, Equatable {
    public struct App: Sendable, Codable, Equatable {
        /// The newest release.
        public var version: VersionNumber
        /// The oldest macOS it runs on.
        public var minimumSystemVersion: VersionNumber?

        public init(version: VersionNumber, minimumSystemVersion: VersionNumber? = nil) {
            self.version = version
            self.minimumSystemVersion = minimumSystemVersion
        }
    }

    public enum Failure: Error, Equatable {
        case server(Int)
        case unreadable
    }

    public static let supportedFormat = 1
    /// A few kilobytes in reality.
    static let maxBytes = 1_000_000

    public var format: Int
    public var app: App
    public var catalog: ModelCatalog

    public init(format: Int = supportedFormat, app: App, catalog: ModelCatalog) {
        self.format = format
        self.app = app
        self.catalog = catalog
    }

    public init(data: Data) throws {
        guard data.count <= Self.maxBytes, let list = try? JSONDecoder().decode(Self.self, from: data),
              list.format == Self.supportedFormat else { throw Failure.unreadable }
        self = list
    }

    /// The newest version of the app, if it is newer than `current` and runs on this macOS.
    public func newerApp(than current: VersionNumber, system: VersionNumber) -> VersionNumber? {
        guard app.version > current, app.minimumSystemVersion.map({ $0 <= system }) ?? true else { return nil }
        return app.version
    }

    /// Reads the file. The request says nothing about the user: no cookies, no language, and of the app only its name.
    public static func fetch(from url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = ["User-Agent": "Tuck", "Accept-Language": "en"]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw Failure.server(http.statusCode) }
        return data
    }
}
