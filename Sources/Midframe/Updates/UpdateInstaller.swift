import AppKit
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
    /// Cap on the declared unpacked size, checked before anything is extracted.
    static let unpackedLimit = 1024 * 1024 * 1024
    static let entryLimit = 20_000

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
        // A Developer ID build has a team and an Apple-issued Developer ID
        // Application leaf. Self-signed local builds keep the pinned-leaf check.
        var developerID: SecRequirement?
        let isDeveloperID = info[kSecCodeInfoTeamIdentifier as String] is String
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

    /// Sum of the uncompressed sizes in the ZIP central directory. Rejects
    /// ZIP64, oversized and malformed archives before tar writes anything.
    static func unpackedSize(_ archive: Data, limit: Int = unpackedLimit, entries maximum: Int = entryLimit) throws -> Int {
        let bytes = [UInt8](archive)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        let invalid = UpdateError("The update archive is malformed or too large.")
        guard bytes.count >= 22 else { throw invalid }
        var end = bytes.count - 22
        let lowest = max(0, bytes.count - 22 - 0xFFFF)
        while end >= lowest, u32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= lowest else { throw invalid }
        let count = u16(end + 10), offset = u32(end + 16)
        guard count != 0xFFFF, offset != 0xFFFF_FFFF, count <= maximum else { throw invalid }
        var cursor = offset, total = 0
        for _ in 0..<count {
            guard cursor + 46 <= end, u32(cursor) == 0x0201_4b50 else { throw invalid }
            let size = u32(cursor + 24)
            guard size != 0xFFFF_FFFF else { throw invalid }
            total += size
            guard total <= limit else { throw invalid }
            cursor += 46 + u16(cursor + 28) + u16(cursor + 30) + u16(cursor + 32)
        }
        return total
    }

    static func extract(_ zip: URL, into stage: URL, limit: Int = unpackedLimit) throws {
        let unpack = Process()
        unpack.executableURL = URL(filePath: "/bin/sh")
        // macOS bsdtar reads ZIP and, by default, refuses .. and symlink traversal.
        // ulimit -f also caps each written file in case an entry lies about its size.
        unpack.arguments = ["-c", "ulimit -f \"$1\" && shift && exec /usr/bin/tar \"$@\"", "sh",
                            String(limit / 512 + 1), "-xf", zip.path, "-C", stage.path, "Midframe.app"]
        try unpack.run()
        unpack.waitUntilExit()
        guard unpack.terminationStatus == 0 else { throw UpdateError("Couldn’t extract Midframe.app.") }
    }

    static func install(_ archive: Data, release: UpdateRelease, at app: URL, current: ReleaseVersion,
                        trust: UpdateTrust, recovery: UpdateRecovery = .shared, healthTimeout: TimeInterval = 30,
                        relaunch: Relaunch) async throws {
        try release.verify(archive)
        _ = try unpackedSize(archive)
        let files = FileManager.default
        // Private sibling directory keeps the exchange on one volume. Never
        // delete the current app to make room, even on unsupported filesystems.
        let stage = app.deletingLastPathComponent().appending(path: "\(stagePrefix)\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // After the swap this folder holds the previous app, which is the
        // running process. It is handed to UpdateRecovery instead of deleted.
        var handedOff = false
        defer { if !handedOff { try? files.removeItem(at: stage) } }

        let zip = stage.appending(path: "update.zip")
        try archive.write(to: zip)
        try extract(zip, into: stage)
        try? files.removeItem(at: zip)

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
