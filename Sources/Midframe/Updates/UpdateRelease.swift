import CryptoKit
import Foundation

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Only stable major.minor.patch releases are published to the update channel.
struct ReleaseVersion: Comparable {
    let string: String
    private let components: [Int]

    init?(_ string: String) {
        let numbers = string.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == string else { return nil }
        self.string = string
        components = numbers
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

struct ReleaseRepository {
    let name: String

    init?(_ name: String) {
        guard name.wholeMatch(of: #/[a-zA-Z0-9-]+\/[a-zA-Z0-9_-][a-zA-Z0-9._-]*/#) != nil else { return nil }
        self.name = name
    }

    var latest: URL { releases.appending(path: "latest/download/latest.json") }
    var releases: URL { URL(string: "https://github.com/\(name)/releases")! }
}

/// Derive download URLs from the configured repository and validated version.
struct UpdateRelease {
    static let maxNotesLength = 8_192
    let version: ReleaseVersion
    let notes: String
    let url: URL
    let size: Int
    let digest: String

    private struct Manifest: Decodable {
        let version: String
        let notes: String
        let size: Int
        let sha256: String
    }

    static func parse(_ data: Data, repository: ReleaseRepository, current: ReleaseVersion) throws -> Self? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let version = ReleaseVersion(manifest.version),
              (1...256 * 1024 * 1024).contains(manifest.size),
              manifest.sha256.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else {
            throw UpdateError("The release manifest has an invalid version, size, checksum or release notes.")
        }
        guard version > current else { return nil }
        let url = repository.releases.appending(path: "download/v\(version.string)/Midframe-\(version.string).zip")
        let trimmed = manifest.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedNotes = trimmed.count > maxNotesLength
            ? String(trimmed.prefix(maxNotesLength - 1)) + "…"
            : trimmed
        return Self(version: version, notes: boundedNotes,
                    url: url, size: manifest.size, digest: manifest.sha256)
    }

    func verify(_ archive: Data) throws {
        guard archive.count == size,
              SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw UpdateError("The download failed its SHA-256 check. Try downloading again.")
        }
    }

    func verify(fileAt url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize == size else {
            throw UpdateError("The download failed its SHA-256 check. Try downloading again.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let computed = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard computed == digest else {
            throw UpdateError("The download failed its SHA-256 check. Try downloading again.")
        }
    }
}

struct UpdateSchedule {
    static let interval: TimeInterval = 24 * 60 * 60
    /// A failed check (offline, GitHub outage) is retried sooner than the daily cadence.
    static let retry: TimeInterval = 60 * 60
    static let key = "lastUpdateCheck"
    static let automaticKey = "automaticallyCheckForUpdates"

    /// `lastCheck` is the last *successful* check. `lastFailure` is only kept in
    /// memory; every launch checks again anyway.
    static func delay(lastCheck: Date?, lastFailure: Date? = nil, now: Date, launch: Bool = false) -> TimeInterval {
        if launch { return 0 }
        if let lastFailure, lastFailure <= now, lastCheck.map({ lastFailure > $0 }) ?? true {
            return max(0, retry - now.timeIntervalSince(lastFailure))
        }
        guard let lastCheck, lastCheck <= now else { return 0 }
        return max(0, interval - now.timeIntervalSince(lastCheck))
    }
}
