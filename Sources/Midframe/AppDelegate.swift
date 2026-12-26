import AppKit

@MainActor
final class CLIAppDelegate: NSObject, NSApplicationDelegate {
    let options: Options
    private var session: Session?
    private var statusItem: NSStatusItem?

    init(options: Options) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                if case .list = options.target {
                    try await Targeting.printList()
                    exit(0)
                }
                if case .selftest = options.target {
                    exit(try SelfTest.run() ? 0 : 1)
                }
                let target = try await Targeting.resolve(options.target)
                let session = try Session(target: target, options: options)
                session.onEnded = { reason in
                    print(reason.map { "\($0); exiting." } ?? "session ended")
                    exit(reason == nil ? 0 : 1)
                }
                try await session.start()
                print("Midframe running on \(session.targetDescription), mode \(options.modeName). Ctrl-C to quit.")
                self.session = session
                installStatusItem()
            } catch {
                fputs("error: \(error)\n", stderr)
                exit(1)
            }
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = StatusIcon.running
            button.toolTip = "Midframe"
        }
        let menu = NSMenu()
        let hud = NSMenuItem(title: "Toggle HUD", action: #selector(toggleHUD), keyEquivalent: "h")
        hud.target = self
        menu.addItem(hud)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Midframe", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleHUD() {
        session?.toggleHUD()
    }

    @objc private func quit() {
        Task { @MainActor in
            await session?.stop()
            exit(0)
        }
    }
}
