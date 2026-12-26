import AppKit

enum TargetSpec {
    case list
    case window(CGWindowID)
    case app(String)
    case display(Int)
    case displayID(CGDirectDisplayID)
    case selftest
}

/// What is being watched/played; tunes how frames are generated.
enum ContentType: String, CaseIterable {
    /// Interpolates camera motion (pans) only; hand-drawn frames are never morphed. Steady pacing.
    case anime
    /// Full per-pixel motion interpolation, strict matching, lowest-latency pacing.
    case games
    /// Full per-pixel motion interpolation, tolerant of film grain/compression. Steady pacing.
    case video

    var label: String {
        switch self {
        case .anime: return "Anime"
        case .games: return "Games"
        case .video: return "Movies & Shows"
        }
    }

    /// Video content plays against audio, so a steady delay (a fixed A/V offset) matters more
    /// than shaving latency.
    var steadyPacing: Bool { self != .games }

    /// Scales the colour-match thresholds: grain and compression noise make exact matches rare.
    var matchTolerance: Float {
        switch self {
        case .games: return 1.0
        case .anime: return 1.5
        case .video: return 2.5
        }
    }
}

/// How motion is estimated.
enum Engine: String, CaseIterable {
    /// MidNet on the Neural Engine (see ml/); falls back to classic per frame when unavailable.
    case neural
    /// GPU block matching + phase correlation.
    case classic

    var label: String { self == .neural ? "Neural" : "Classic" }
}

struct Options {
    var target: TargetSpec = .list
    /// Output frames per source frame. 1 = passthrough, 2/3 = interpolate, 0 = auto (fill refresh rate).
    var multiplier = 0
    var content: ContentType = .games
    var engine: Engine = .neural
    var hdrMode: HDRMode = .auto
    var forceBGRA = false
    var dumpDir: URL? = nil
    var debugView: DebugView = .off
    var keepANEWarm = false
    var debugFlow: Bool {
        get { debugView != .off }
        set { debugView = newValue ? .flow : .off }
    }
    /// 1 = native resolution, 0.5 = half (¼ of the pixels; much less GPU, softer image).
    var renderScale = 1.0
    var modeName: String { multiplier == 0 ? "auto" : "\(multiplier)x" }
    var showHUD = true
    var hudStyle: HUDStyle = .compact
    var hudCorner: HUDCorner = .topLeft
    var logStats = false
    var showHelp = false
}

let usage = """
midframe — screen-capture frame generation for macOS

USAGE:
  midframe                          (no arguments) menu bar app with a settings window
  midframe list                     List capturable displays and windows
  midframe window <window-id>       Overlay a single window (id from `list`)
  midframe app <name>               Overlay the largest window of an app (name substring or bundle id)
  midframe display [index]          Overlay a whole display (default 0)
  midframe selftest                 Offscreen accuracy + timing test of the interpolator
  midframe eval <triplet-dir>       Score both engines on real footage (see ml/scripts/compare_clip.sh)
  midframe replay <dir>             Replay a dumped frame pair
  midframe record <target>          Record native PNGs, training JPEGs, and triplet manifests
                                    <target> is an app name, window <id>, or display [index]
                                    [--seconds N] --out <dir>

OPTIONS:
  --content <anime|games|video>     anime: smooth camera pans, never morph drawings
                                    games: full motion interpolation, lowest latency (default)
                                    video: movies/shows; tolerant of grain, steady A/V delay
  --mode <1|2|3|auto>               1 = passthrough, 2/3 = frame multiplier,
                                    auto = generate a frame for every display refresh (default)
  --engine <neural|classic>         neural: learned motion model on the Neural Engine (default)
                                    classic: GPU block matching
  --hdr <auto|on|off>               HDR capture and overlay (default: auto)
  --bgra                            Use BGRA for SDR capture
  --dump <dir>                      Save an interpolated frame pair for replay
  --debug-view <off|flow|branch|kind>
                                    Pick a diagnostic view (default: off)
  --show-flow                       Tint generated frames by motion direction/magnitude
  --keep-warm                       Keep the Neural Engine warm during Games capture when power allows
  --scale <0.5..1.0>                 Capture and render at a fraction of native resolution (default: 1.0)
  --half-res                        Process at half resolution (~4x less GPU, softer image;
                                    not available for games)
  --hud-style <compact|detailed>    Stats overlay style (default: compact)
  --hud-corner <tl|tr|bl|br>        Stats overlay corner (default: tl)
  --no-hud                          Hide the stats overlay
  --log                             Print stats to stdout every 0.5 s
  -h, --help                        Show this help

Quit with Ctrl-C or the Midframe menu bar icon.
"""

func parseArgs(_ args: [String]) throws -> Options {
    var opts = Options()
    var args = args[...]
    var positional: [String] = []
    var usesHalfRes = false
    while !args.isEmpty {
        let a = args.removeFirst()
        switch a {
        case "-h", "--help":
            opts.showHelp = true
            return opts
        case "--no-hud":
            opts.showHUD = false
        case "--hud-style":
            guard let a = args.first, let style = HUDStyle(rawValue: a) else {
                throw FGError("--hud-style expects compact or detailed")
            }
            args.removeFirst()
            opts.hudStyle = style
        case "--hud-corner":
            let corners: [String: HUDCorner] = ["tl": .topLeft, "tr": .topRight, "bl": .bottomLeft, "br": .bottomRight]
            guard let a = args.first, let corner = corners[a] else {
                throw FGError("--hud-corner expects tl, tr, bl or br")
            }
            args.removeFirst()
            opts.hudCorner = corner
        case "--log":
            opts.logStats = true
        case "--mode":
            guard let a = args.first else { throw FGError("--mode expects 1, 2, 3 or auto") }
            if a == "auto" { opts.multiplier = 0 }
            else if let v = Int(a), (1...3).contains(v) { opts.multiplier = v }
            else { throw FGError("--mode expects 1, 2, 3 or auto") }
            args.removeFirst()
        case "--engine":
            guard let a = args.first, let e = Engine(rawValue: a) else { throw FGError("--engine expects neural or classic") }
            args.removeFirst()
            opts.engine = e
        case "--hdr":
            guard let a = args.first, let mode = HDRMode(rawValue: a) else { throw FGError("--hdr expects auto, on or off") }
            args.removeFirst()
            opts.hdrMode = mode
        case "--bgra":
            opts.forceBGRA = true
        case "--dump":
            guard let dir = args.first, !dir.isEmpty, !dir.hasPrefix("-") else { throw FGError("--dump expects a directory") }
            args.removeFirst()
            opts.dumpDir = URL(fileURLWithPath: dir, isDirectory: true)
        case "--show-flow":
            opts.debugView = .flow
        case "--debug-view":
            guard let a = args.first, let view = DebugView(rawValue: a) else {
                throw FGError("--debug-view expects off, flow, branch or kind")
            }
            args.removeFirst()
            opts.debugView = view
        case "--keep-warm":
            opts.keepANEWarm = true
        case "--scale":
            guard let a = args.first, let scale = Double(a), (0.5...1.0).contains(scale) else {
                throw FGError("--scale expects a number between 0.5 and 1.0")
            }
            args.removeFirst()
            opts.renderScale = scale
            usesHalfRes = false
        case "--half-res":
            opts.renderScale = 0.5
            usesHalfRes = true
        case "--content":
            guard let a = args.first, let c = ContentType(rawValue: a) else { throw FGError("--content expects anime, games or video") }
            args.removeFirst()
            opts.content = c
        default:
            if a.hasPrefix("-") { throw FGError("unknown option \(a)") }
            positional.append(a)
        }
    }
    guard let cmd = positional.first else { throw FGError("missing command") }
    let rest = Array(positional.dropFirst())
    switch cmd {
    case "list":
        opts.target = .list
    case "window":
        guard let s = rest.first, let id = UInt32(s) else { throw FGError("window expects a numeric window id") }
        opts.target = .window(CGWindowID(id))
    case "app":
        guard !rest.isEmpty else { throw FGError("app expects a name") }
        opts.target = .app(rest.joined(separator: " "))
    case "display":
        let idx = rest.first.flatMap(Int.init) ?? 0
        opts.target = .display(idx)
    case "selftest":
        opts.target = .selftest
    default:
        throw FGError("unknown command \(cmd)")
    }
    if opts.content == .games && usesHalfRes { opts.renderScale = 1 }
    return opts
}

func parseArgs() -> Options {
    let args = Array(cliArgs)
    do {
        let opts = try parseArgs(args)
        if opts.showHelp {
            print(usage)
            exit(0)
        }
        if opts.content == .games && args.last(where: { $0 == "--half-res" || $0 == "--scale" }) == "--half-res" {
            fputs("note: use --scale to reduce resolution for games\n", stderr)
        }
        return opts
    } catch {
        fputs("error: \(error)\n\n\(usage)\n", stderr)
        exit(2)
    }
}

// No arguments (e.g. launched from Finder) → menu bar app with a settings window.
// Arguments → command-line mode. Ignore flags the system or Xcode may inject.
let cliArgs = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") && !$0.hasPrefix("-NS") && !$0.hasPrefix("-Apple") }

// Offline tools that don't need the app machinery.
if cliArgs.first == "eval" {
    guard let o = Eval.parse(Array(cliArgs.dropFirst())) else { print(Eval.usage); exit(2) }
    do { exit(try Eval.run(o) ? 0 : 1) } catch { fputs("error: \(error)\n", stderr); exit(1) }
}
if cliArgs.first == "replay" {
    guard let o = Eval.parseReplay(Array(cliArgs.dropFirst())) else { print(Eval.replayUsage); exit(2) }
    do { exit(try Eval.runReplay(o) ? 0 : 1) } catch { fputs("error: \(error)\n", stderr); exit(1) }
}
if cliArgs.first == "record" {
    guard let o = Recorder.parse(Array(cliArgs.dropFirst())) else { print(Recorder.usage); exit(2) }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { exit(try await Recorder.run(o) ? 0 : 1) } catch { fputs("error: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }
    exit(1)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if cliArgs.isEmpty {
        let delegate = GUIAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    } else {
        let options = parseArgs()
        signal(SIGINT, SIG_IGN)
        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigintSource.setEventHandler {
            app.terminate(nil)
        }
        sigintSource.resume()
        let delegate = CLIAppDelegate(options: options)
        app.delegate = delegate
        withExtendedLifetime((delegate, sigintSource)) { app.run() }
    }
}
