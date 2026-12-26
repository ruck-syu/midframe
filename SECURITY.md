# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in Midframe, please report it privately rather than opening a public issue:

- Use GitHub Security Advisories (**Security → Report a vulnerability**) on the repository.
- Include reproduction steps, the affected Midframe version (from **About Midframe**), and macOS version.

We will acknowledge reports and coordinate a fix before public disclosure.

## Security Model

### Local Processing & Privacy
- Screen capture via ScreenCaptureKit, motion estimation, neural inference, and overlay rendering all execute strictly locally on your Mac. No captured frames or telemetry leave your device.
- No API keys or GitHub tokens are embedded in the application bundle.

### Auto-Updater Security
Versioned GUI builds built with a configured `MidframeReleaseRepository` verify every update before replacing the installed app:

- **Transport:** All manifest and archive requests and redirects are strictly limited to HTTPS.
- **Asset URL derivation:** Download URLs are derived from the embedded repository identifier and a validated `MAJOR.MINOR.PATCH` version; URLs embedded in manifests are ignored.
- **Streaming & size limits:** Archives are streamed to a private temporary file with strict byte limits (2 MB for manifests, 256 MB for archives) and verified incrementally via SHA-256 before extraction.
- **Archive hardening:** Before extraction, the ZIP central directory is parsed without buffering the whole archive to reject multi-disk archives, ZIP64 markers, malformed headers, oversized entries, and excessive file counts (max 20,000 entries / 1 GiB unpacked). After extraction into a private `0o700` staging directory, actual cumulative regular-file bytes and entry count are re-verified.
- **Code signing & notarization:** Extracted apps must satisfy the running app's macOS designated requirement (team + bundle identifier for Developer ID builds, with `and notarized` and revocation checks enforced; pinned leaf certificate for local development builds) as well as matching `CFBundleIdentifier` and version.
- **Atomic swap & rollback:** Updates are exchanged atomically using `renamex_np(..., RENAME_SWAP)` on a writable volume. A recovery marker tracks launch health; if the new version crashes or fails to confirm within the healthy-launch window, the previous signed bundle is restored automatically.
