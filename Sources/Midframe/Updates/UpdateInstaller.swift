import AppKit
import Darwin
import Security

/// The requirements an update must satisfy, derived from the running app.
struct UpdateTrust {
    /// Our own designated requirement.
    let base: SecRequirement
    /// What a downloaded update must satisfy. Developer ID builds also require notarization.
    let update: SecRequirement
    let developerID: Bool

    init(designated: SecRequirement, developerID: Bool) throws {
        base = designated
        self.developerID = developerID
        guard developerID else { update = designated; return }
        update = try Self.notarized(designated)
    }

    static func notarized(_ designated: SecRequirement) throws -> SecRequirement {
        var text: CFString?
        var requirement: SecRequirement?
        guard SecRequirementCopyString(designated, [], &text) == errSecSuccess, let text,
              SecRequirementCreateWithString("(\(text)) and notarized" as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw UpdateError("Couldn’t build the update signing requirement.")
        }
        return requirement
    }
}

enum UpdateInstaller {
    typealias Relaunch = @MainActor () async throws -> (@MainActor () -> Bool)

    static let bundleIdentifier = "dev.midframe.Midframe"
    static let stagePrefix = ".midframe-"
    /// Cap on the declared and extracted unpacked size.
    static let unpackedLimit = 1024 * 1024 * 1024
    static let entryLimit = 20_000
    private static let eocdMinSize = 22
    private static let eocdMaxCommentSize = 0xFFFF

    static func preflight(_ app: URL) throws -> UpdateTrust {
        guard app.pathExtension == "app", !app.pathComponents.contains("AppTranslocation"),
              FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              try app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
            throw UpdateError("Move Midframe to a writable Applications folder and reopen it before updating.")
        }

        // Use our own designated requirement, never one supplied by the update.
        // Developer ID pins the team and identifier. Local signing pins the leaf.
        var running: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any],
              let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              !certificates.isEmpty,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else {
            throw UpdateError("This build has no signing identity. Install a signed release manually to enable updates.")
        }
        // A Developer ID build has a non-empty team and an Apple-issued Developer ID
        // Application leaf. Self-signed local builds keep the pinned-leaf check.
        var developerID: SecRequirement?
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        let isDeveloperID = team?.isEmpty == false
            && SecRequirementCreateWithString(Self.developerIDRequirement as CFString, [], &developerID) == errSecSuccess
            && developerID.map { SecCodeCheckValidity(running, [], $0) == errSecSuccess } == true
        return try UpdateTrust(designated: requirement, developerID: isDeveloperID)
    }

    static let developerIDRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
        + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    static func validate(_ candidate: URL, version: ReleaseVersion, requirement: SecRequirement,
                         enforceRevocation: Bool = false) throws {
        var code: SecStaticCode?
        var rawFlags = kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        if enforceRevocation { rawFlags |= SecCSFlags.enforceRevocationChecks.rawValue }
        let flags = SecCSFlags(rawValue: rawFlags)
        guard try candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              let info = NSDictionary(contentsOf: candidate.appending(path: "Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == version.string else {
            throw UpdateError("The update’s signature, notarization, app identifier or version does not match. Midframe was left unchanged.")
        }
    }

    static func exchange(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError("Couldn’t swap the apps. Check App Management permission and use a writable Applications folder.")
        }
    }

    @inline(__always)
    private static func readU16(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> Int {
        Int(buffer[offset]) | (Int(buffer[offset + 1]) << 8)
    }

    @inline(__always)
    private static func readU32(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
    }

    private struct EOCD {
        let offset: UInt64
        let count: Int
        let cdSize: UInt64
        let cdOffset: UInt64
    }

    private static func findEOCD(in buffer: UnsafeRawBufferPointer, tailStart: UInt64, limit: Int, entries maximum: Int) throws -> EOCD {
        let invalid = UpdateError("The update archive is malformed or too large.")
        guard buffer.count >= eocdMinSize else { throw invalid }
        var end = buffer.count - eocdMinSize
        let lowest = max(0, buffer.count - eocdMinSize - eocdMaxCommentSize)
        while end >= lowest, readU32(buffer, at: end) != 0x0605_4b50 { end -= 1 }
        guard end >= lowest else { throw invalid }

        let diskNumber = readU16(buffer, at: end + 4)
        let cdDisk = readU16(buffer, at: end + 6)
        let diskEntries = readU16(buffer, at: end + 8)
        let totalEntries = readU16(buffer, at: end + 10)
        let cdSize = readU32(buffer, at: end + 12)
        let cdOffset = readU32(buffer, at: end + 16)

        // Reject multi-disk archives and ZIP64 sentinel markers.
        guard diskNumber == 0, cdDisk == 0, diskEntries == totalEntries,
              diskEntries != 0xFFFF, totalEntries != 0xFFFF,
              cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF,
              totalEntries <= maximum else { throw invalid }

        let eocdOffset = tailStart + UInt64(end)
        let (cdEnd, overflow) = UInt64(cdOffset).addingReportingOverflow(UInt64(cdSize))
        guard !overflow, cdEnd <= eocdOffset else { throw invalid }
        return EOCD(offset: eocdOffset, count: totalEntries, cdSize: UInt64(cdSize), cdOffset: UInt64(cdOffset))
    }

    private static func sumCentralDirectory(in buffer: UnsafeRawBufferPointer, count: Int, limit: Int) throws -> Int {
        let invalid = UpdateError("The update archive is malformed or too large.")
        var cursor = 0
        var total = 0
        for _ in 0..<count {
            guard cursor + 46 <= buffer.count, readU32(buffer, at: cursor) == 0x0201_4b50 else { throw invalid }
            let compressed = readU32(buffer, at: cursor + 20)
            let size = readU32(buffer, at: cursor + 24)
            guard compressed != 0xFFFF_FFFF, size != 0xFFFF_FFFF else { throw invalid }
            let entrySize = Int(size)
            guard entrySize <= limit, total <= limit - entrySize else { throw invalid }
            total += entrySize
            let next = cursor + 46 + readU16(buffer, at: cursor + 28) + readU16(buffer, at: cursor + 30) + readU16(buffer, at: cursor + 32)
            guard next <= buffer.count else { throw invalid }
            cursor = next
        }
        return total
    }

    /// Sum of the uncompressed sizes in the ZIP central directory. Rejects
    /// multi-disk, ZIP64, oversized and malformed archives before tar writes anything.
    static func unpackedSize(_ archive: Data, limit: Int = unpackedLimit, entries maximum: Int = entryLimit) throws -> Int {
        let invalid = UpdateError("The update archive is malformed or too large.")
        guard archive.count >= eocdMinSize else { throw invalid }
        return try archive.withUnsafeBytes { raw in
            let eocd = try findEOCD(in: raw, tailStart: 0, limit: limit, entries: maximum)
            let start = Int(eocd.cdOffset)
            let end = start + Int(eocd.cdSize)
            guard end <= raw.count else { throw invalid }
            let cd = UnsafeRawBufferPointer(rebasing: raw[start..<end])
            return try sumCentralDirectory(in: cd, count: eocd.count, limit: limit)
        }
    }

    /// File-backed variant that reads only the EOCD tail and central directory.
    static func unpackedSize(fileAt zip: URL, limit: Int = unpackedLimit, entries maximum: Int = entryLimit) throws -> Int {
        let invalid = UpdateError("The update archive is malformed or too large.")
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= UInt64(eocdMinSize) else { throw invalid }

        let tailLength = min(fileSize, UInt64(eocdMinSize + eocdMaxCommentSize))
        let tailStart = fileSize - tailLength
        try handle.seek(toOffset: tailStart)
        guard let tailData = try handle.read(upToCount: Int(tailLength)),
              tailData.count == Int(tailLength) else { throw invalid }

        let eocd = try tailData.withUnsafeBytes { raw in
            try findEOCD(in: raw, tailStart: tailStart, limit: limit, entries: maximum)
        }
        let maxCDBytes = UInt64(64 * 1024 * 1024)
        guard eocd.cdSize <= maxCDBytes else { throw invalid }
        try handle.seek(toOffset: eocd.cdOffset)
        guard let cdData = try handle.read(upToCount: Int(eocd.cdSize)),
              cdData.count == Int(eocd.cdSize) else { throw invalid }
        return try cdData.withUnsafeBytes { raw in
            try sumCentralDirectory(in: raw, count: eocd.count, limit: limit)
        }
    }

    /// Walk the extracted directory tree and enforce cumulative regular-file
    /// byte size and total entry count caps.
    static func verifyExtractedContents(in directory: URL, limit: Int = unpackedLimit, entries maximum: Int = entryLimit) throws {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            throw UpdateError("Couldn’t inspect extracted update contents.")
        }
        var totalBytes = 0
        var entryCount = 0
        for case let item as URL in enumerator {
            entryCount += 1
            guard entryCount <= maximum else {
                throw UpdateError("The extracted update contains too many files.")
            }
            let values = try item.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true && values.isSymbolicLink != true {
                let size = values.fileSize ?? 0
                guard size >= 0, size <= limit, totalBytes <= limit - size else {
                    throw UpdateError("The extracted update exceeds the maximum allowed size.")
                }
                totalBytes += size
            }
        }
    }

    static func extract(_ zip: URL, into stage: URL, limit: Int = unpackedLimit) throws {
        let unpack = Process()
        let stderrPipe = Pipe()
        unpack.executableURL = URL(filePath: "/bin/sh")
        // macOS bsdtar reads ZIP and, by default, refuses .. and symlink traversal.
        // ulimit -f also caps each written file in case an entry lies about its size.
        unpack.arguments = ["-c", "ulimit -f \"$1\" && shift && exec /usr/bin/tar \"$@\"", "sh",
                            String(limit / 512 + 1), "-xf", zip.path, "-C", stage.path, "Midframe.app"]
        unpack.standardError = stderrPipe
        try unpack.run()
        try? stderrPipe.fileHandleForWriting.close()
        let stderrData = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
        unpack.waitUntilExit()
        guard unpack.terminationStatus == 0 else {
            let detail = String(decoding: stderrData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                throw UpdateError("Couldn’t extract Midframe.app (exit \(unpack.terminationStatus)).")
            }
            let snippet = detail.count > 400 ? String(detail.prefix(400)) + "…" : detail
            throw UpdateError("Couldn’t extract Midframe.app: \(snippet)")
        }
    }

    static func extractAsync(_ zip: URL, into stage: URL, limit: Int = unpackedLimit) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try extract(zip, into: stage, limit: limit)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Streams and verifies an update directly from a ZIP file on disk without
    /// buffering the entire archive in memory.
    static func install(archiveAt zipURL: URL, release: UpdateRelease, at app: URL, current: ReleaseVersion,
                        trust: UpdateTrust, recovery: UpdateRecovery = .shared, healthTimeout: TimeInterval = 30,
                        relaunch: Relaunch) async throws {
        try release.verify(fileAt: zipURL)
        _ = try unpackedSize(fileAt: zipURL)
        try await installValidated(zipURL: zipURL, release: release, at: app, current: current,
                                   trust: trust, recovery: recovery, healthTimeout: healthTimeout,
                                   relaunch: relaunch)
    }

    static func install(_ archive: Data, release: UpdateRelease, at app: URL, current: ReleaseVersion,
                        trust: UpdateTrust, recovery: UpdateRecovery = .shared, healthTimeout: TimeInterval = 30,
                        relaunch: Relaunch) async throws {
        try release.verify(archive)
        _ = try unpackedSize(archive)
        let tempDir = FileManager.default.temporaryDirectory
        let zip = tempDir.appending(path: "midframe-install-\(UUID().uuidString).zip")
        let fd = zip.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: zip) }
        do {
            try handle.write(contentsOf: archive)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try await installValidated(zipURL: zip, release: release, at: app, current: current,
                                   trust: trust, recovery: recovery, healthTimeout: healthTimeout,
                                   relaunch: relaunch)
    }

    private static func installValidated(zipURL: URL, release: UpdateRelease, at app: URL, current: ReleaseVersion,
                                         trust: UpdateTrust, recovery: UpdateRecovery, healthTimeout: TimeInterval,
                                         relaunch: Relaunch) async throws {
        let files = FileManager.default
        // Private sibling directory keeps the exchange on one volume. Never
        // delete the current app to make room, even on unsupported filesystems.
        let stage = app.deletingLastPathComponent().appending(path: "\(stagePrefix)\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // After the swap this folder holds the previous app, which is the
        // running process. It is handed to UpdateRecovery instead of deleted.
        var handedOff = false
        defer { if !handedOff { try? files.removeItem(at: stage) } }

        try await extractAsync(zipURL, into: stage)
        try verifyExtractedContents(in: stage)

        let candidate = stage.appending(path: "Midframe.app", directoryHint: .isDirectory)
        try validate(candidate, version: release.version, requirement: trust.update, enforceRevocation: trust.developerID)
        // Finder or another copy of Midframe may have replaced the destination
        // during the download. Only exchange the version we started with.
        try validate(app, version: current, requirement: trust.base)

        try recovery.save(UpdateMarker(app: app, backup: candidate, previous: current.string,
                                       installed: release.version.string, installer: getpid(), created: Date()))
        do { try exchange(app, candidate) } catch { recovery.remove(); throw error }

        func swapBack(_ message: String) throws -> Never {
            do { try exchange(app, candidate) } catch {
                handedOff = true
                recovery.remove()
                throw UpdateError("Couldn’t restore the previous version. It is saved at \(candidate.path).")
            }
            recovery.remove()
            throw UpdateError(message)
        }

        let exited: @MainActor () -> Bool
        do {
            exited = try await relaunch()
        } catch {
            try swapBack("Couldn’t relaunch Midframe. The previous version has been restored.")
        }
        // Stay alive until the new version confirms a healthy launch. If it
        // exits first, swap back and keep running the version we already have.
        let deadline = Date().addingTimeInterval(healthTimeout)
        while Date() < deadline {
            guard let marker = recovery.load(), !marker.confirmed else { break }
            if await exited() {
                // A clean quit confirms, so re-read after the exit.
                guard let marker = recovery.load(), !marker.confirmed else { break }
                try swapBack("Midframe \(release.version.string) quit while starting. The previous version has been restored.")
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        // Confirmed, or still starting: the next launch restores the backup if
        // this launch never confirms.
        handedOff = true
    }
}
