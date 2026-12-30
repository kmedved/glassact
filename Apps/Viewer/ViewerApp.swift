import AppKit
import GlassActAV1Decode
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import SwiftUI
import os

/// Viewer app (§9): dial the host, render. Thin — engine logic is in the package.
///
/// One connect window does double duty: the form (nearby Macs, address,
/// what to show) and, while a connection is in progress, its live status —
/// connecting, waiting for the host's approval, reconnecting. The session
/// itself gets its own window, titled with the host's name.
@main
@MainActor
final class ViewerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    /// Status paper trail. stdout only exists under Xcode/terminal; os_log
    /// makes `log show --predicate 'subsystem == "app.glassact.viewer"'` work
    /// for Finder-launched instances too.
    nonisolated static let log = Logger(subsystem: "app.glassact.viewer", category: "status")

    nonisolated(unsafe) private static var signalSources: [any DispatchSourceSignal] = []

    static func main() {
        // A fork's command line (ViewerExtensionPoint.swift) runs before anything prints or AppKit starts.
        if let code = handleViewerCLI(CommandLine.arguments) { exit(code) }
        setvbuf(stdout, nil, _IOLBF, 0) // stream prints when stdout is a pipe
        print("glassact-viewer: build \(BuildInfo.stamp)")
        log.notice("build \(BuildInfo.stamp, privacy: .public)")
        let app = NSApplication.shared
        let delegate = ViewerAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // `kill` / Ctrl-C quit through NSApp, so the session log still gets
        // its end-of-session summary.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            source.resume()
            signalSources.append(source)
        }
        app.run()
    }

    private let model = ConnectModel()
    /// A fork's extensions (ViewerExtensionPoint.swift); none upstream.
    private let extensions = makeViewerExtensions()
    /// MetricKit crash and hang reports, and the notice after one (§13).
    private var crashReporter: CrashReporter!
    /// Sparkle updates (§13).
    private var updater: AppUpdater!
    private let settings = ViewerSettings.shared
    private var connectWindow: NSWindow!
    private var connectHosting: NSHostingController<ConnectView>?
    private var connectRefitPending = false
    private var settingsWindow: NSWindow?
    /// The open session window (nil: none open).
    private var canvasWindow: NSWindow?
    /// The session window kept between sessions (`CanvasWindowReuse`): made
    /// deferred at launch, ordered out (not closed) when a session ends, and
    /// ordered in again at the next one, so a connect doesn't hold the main
    /// thread making a window while the first picture waits. Nil while the
    /// window is open, and after one closed in full screen (the next session
    /// makes a fresh one).
    private var spareCanvasWindow: NSWindow?
    /// The session window is closing on its own (its close button in full
    /// screen): the teardown neither closes it again nor keeps it.
    private var canvasWindowClosing = false
    /// What a fork shows over the picture (`ViewerAppControls.showSessionStatus`),
    /// kept for a session window that opens later.
    private var sessionStatus: String?
    private var controller: ViewerController?
    /// Dialed, waiting for the HELLO to configure the canvas (`onConfigured`).
    private var awaitingConfigure = false
    /// Connected, waiting for the first picture before showing the session
    /// window (`presentOnFirstPicture`): whether that's the shared window's
    /// (nil: not waiting). The generation drops a check begun by an older wait.
    private var pictureWait: Bool?
    private var pictureWaitGeneration = 0
    /// The scheduled automatic redial, cancellable from the connect window.
    private var pendingRedial: DispatchWorkItem?
    /// When this run of approval-wait redials began (nil when not waiting).
    private var approvalWaitStarted: Date?
    private static let approvalWaitLimit: TimeInterval = 180
    /// This viewer's TLS identity (in the keychain; a file in unsigned
    /// builds), presented to hosts; they admit it once their user approves
    /// its key.
    private var viewerIdentity: SecIdentity?
    private var viewerIdentitySource = ""
    private var viewerFingerprint = ""
    /// Remembered host keys (trust on first use, ~/Library/Application Support/Glass Act/known_host_keys).
    let knownHosts = KnownHosts(
        url: AppPaths.dataDirectory.appendingPathComponent(IdentityFiles.knownHosts))
    /// Remembered session window content sizes per host and display mode (#194).
    private let windowSizes = SessionWindowSizeStore()
    private var dialHost = ""
    private var dialPort: UInt16 = 0
    /// The key this dial pinned ("" = trust on first use).
    private var dialPin = ""
    /// `dialPin` is the connect window's Host key (not a fork's key, nor a
    /// remembered one): remembered once a session proves it.
    private var dialPinIsEnteredKey = false
    /// A fork's pinned dial (`ViewerAppControls.connect`): its address, key
    /// and name, kept for its redials (which never end the session) until
    /// the session ends or the user connects anew.
    private var extensionDial: (host: String, port: UInt16, fingerprint: String, name: String)?
    /// This dial came from the launch arguments (`--auto-connect`): a demo or
    /// a benchmark's, so it and its redials leave the user's saved address and
    /// host key alone. The next Connect in the window is the user's again.
    private var dialFromCommandLine = false
    /// The connect window's Connects a fork's extension may take over
    /// (`connectTyped`): a newer Connect, Cancel or the session's end
    /// invalidates an older one's probe.
    private var typedConnects = TypedConnectAttempts()
    /// This Connect already asked the host how new viewers get in (§3.9);
    /// later redials don't ask again.
    private var askedHowToJoin = false
    /// Bumped by endSession: an answer for an abandoned attempt is dropped.
    private var signInGeneration = 0
    /// What the session window is called: the nearby Mac's name, else the address.
    private var sessionName = ""
    private var trustingOnFirstUse = false
    // Per-canvas-window session state, released in teardownCanvasWindow().
    private var titleTimer: Timer?
    private var occlusionObserver: NSObjectProtocol?

    private var noPause = false
    private var startFullScreen = false
    private var cursorMetadata = true
    private var reconnect = ReconnectPolicy()
    // Single-window mode + Host screen-lock flow (§4.10)
    private var singleWindowFlow = SingleWindowFlow()
    private var singleWindowMode: Bool { singleWindowFlow.sharingSingleWindow }
    private var selectedWindowID: UInt32 { singleWindowFlow.selectedWindowID }
    private var selectedWindowTitle = ""
    private var windowPicker: WindowPicker?
    /// Display choice (§4.10): the title bar's Displays pull-down and View ▸ Displays.
    private let displaysMenu = DisplaysMenu()
    /// The picture's grid now: the window's first, then each in-session change (a display
    /// pick, a refit), for the live subtitle's size.
    private var shownGrid: TileGrid?
    // Agents (Settings › Agents): the socket other programs on this Mac use
    // to drive this session, and whether one is driving right now.
    private let agentTarget = AgentTarget()
    private var agentServer: AgentSocketServer?
    private var agentActive = false
    private var agentIdleTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let dir = AppPaths.dataDirectory
            let (identity, source) = try QUICIdentity.loadForApp(directory: dir, name: "viewer-identity",
                                                                 commonName: "glassact-viewer")
            viewerIdentity = identity
            viewerIdentitySource = source.description
            viewerFingerprint = try QUICIdentity.fingerprint(of: identity)
            print("glassact-viewer key: \(QUICIdentity.keyString(viewerFingerprint)) (\(source.description))")
        } catch {
            print("glassact-viewer: identity error: \(error)")
        }
        SessionLog.shared.writeHeader(arguments: CommandLine.arguments, displays: NSScreen.screens.map { s in
            "\(Int(s.frame.width))x\(Int(s.frame.height))@\(Int(s.backingScaleFactor))x"
        })
        SessionLog.shared.write("identity", "viewer_fp=\(viewerFingerprint) source=\(viewerIdentitySource)")
        print("glassact-viewer: session log \(SessionLog.shared.url.path)")
        crashReporter = CrashReporter(appName: "Glass Act Viewer", prefix: "viewer") { [weak self] text in
            self?.note(text)
        }
        crashReporter.onNotice = { [weak self] notice in self?.model.crashNotice = notice }
        model.onReportCrash = { [weak self] in self?.crashReporter.report() }
        model.onDismissCrash = { [weak self] in self?.crashReporter.dismiss() }
        crashReporter.start()
        updater = AppUpdater { [weak self] text in self?.note(text) }
        updater.start()
        model.restore()
        model.onConnect = { [weak self] in
            self?.extensionDial = nil
            self?.connectTyped()
        }
        model.onCancel = { [weak self] in self?.cancelConnecting() }
        model.onSignIn = { [weak self] in self?.signIn() }
        buildMainMenu()
        buildConnectWindow()
        NSApp.activate()
        // The session window, ahead of the first connect (deferred: no window
        // server backing until it is first shown), once launch is done.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.prewarmCanvasWindow() }
        }
        NotificationCenter.default.addObserver(forName: ViewerSettings.allowAgentsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAgentSharing() }
        }
        updateAgentSharing()
        if viewerFingerprint.isEmpty {
            model.notice = .init(kind: .problem,
                                 text: "This viewer has no identity, so hosts will refuse it. See the session log.")
        }
        for e in extensions { e.viewerDidLaunch(self) }
        // Scriptable demos: --host H --port P --fingerprint F auto-connects.
        let args = CommandLine.arguments
        func value(of flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        noPause = args.contains("--no-pause")
        startFullScreen = args.contains("--full-screen")
        // Cursor as metadata (§5) is client policy: the metadata cursor
        // (default) wins on pointer latency; --burned-cursor keeps the host
        // drawing it into pixels
        // (exact transient shapes, e.g. drag badges, at frame latency).
        cursorMetadata = !args.contains("--burned-cursor")
        // Quality policy: floor + sharpness preference (presented-scale is
        // automatic). --quality-floor auto|high|medium|low ; --prefer-sharpness ; --prefer-smoothness
        switch value(of: "--quality-floor") {
        case "auto": settings.qualityFloor = 0
        case "high": settings.qualityFloor = 1
        case "medium": settings.qualityFloor = 2
        case "low": settings.qualityFloor = 3
        default: break
        }
        if args.contains("--prefer-sharpness") { settings.motionPreference = 1 }
        if args.contains("--prefer-smoothness") { settings.motionPreference = 2 }
        // Prefill from args, but only auto-dial when explicitly asked
        // (--auto-connect / --connect) — otherwise wait for the Connect button.
        if let host = value(of: "--host") { model.host = host }
        if let port = value(of: "--port") { model.port = port }
        if let fp = value(of: "--fingerprint") {
            model.hostKey = fp
            model.bindHostKey() // --host's: never carried to a Nearby Mac or another address
        }
        if args.contains("--auto-connect") || args.contains("--connect") {
            dialFromCommandLine = true
            connect()
        }
    }

    /// Clicking the Dock icon with nothing on screen brings back the connect window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showConnectWindow() }
        return true
    }

    /// A status line: the session log and the console, not the UI — the
    /// UI shows phases (ConnectModel), not the protocol's narration.
    private func note(_ text: String) {
        print("glassact-viewer: \(text)")
        SessionLog.shared.text("status", text)
    }

    @objc private func showSessionLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([SessionLog.shared.url])
    }

    @objc private func showCrashReports() {
        crashReporter.revealReports()
    }

    @objc private func openCurrentLog() {
        SessionLog.shared.flush()
        NSWorkspace.shared.open(SessionLog.shared.url)
    }

    /// Help › Send Logs to Host: this launch's log, the crash and hang
    /// reports (§13), and other logs from the last 24 h of sessions with
    /// this host only, over the live session.
    /// Whether an earlier launch's log was only about this host: it has a
    /// session, and every session in it was with this host (by address, or
    /// by its key when the address differs). Another host's address, key
    /// and session details stay off this one.
    nonisolated static func logIsOnlyAbout(_ url: URL, target: String, hostKey: String) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var sessions = 0
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: " session_start ") else { continue }
            sessions += 1
            let fields = line[range.upperBound...]
            let sameHost = fields.hasPrefix(target + " ")
                || (!hostKey.isEmpty && fields.contains(" host_fp=\(hostKey) "))
            if !sameHost { return false }
        }
        return sessions > 0
    }

    @objc private func sendLogsToHost() {
        guard let controller else {
            model.notice = .init(kind: .info, text: "Connect to a host first, then send it your logs.")
            showConnectWindow()
            return
        }
        SessionLog.shared.flush()
        let dir = SessionLog.shared.url.deletingLastPathComponent()
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let (target, hostKey) = (controller.logTarget, controller.uploadHostKey)
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("viewer-") && $0.pathExtension == "log" }
            .compactMap { url -> (URL, Date, Int)? in
                let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                guard let date = v?.contentModificationDate, date >= cutoff,
                      url == SessionLog.shared.url || Self.logIsOnlyAbout(url, target: target, hostKey: hostKey)
                else { return nil }
                return (url, date, v?.fileSize ?? 0)
            }
            .sorted { $0.1 > $1.1 }
        // Crash and hang reports first (newest first, any age: there are at
        // most 20). Their bare names (`viewer-crash-….json`) are valid
        // upload names, so they land beside the logs in the Host's
        // from-viewer folder.
        let reports = crashReporter.store.reports().map { url in
            (url, Date.distantPast, (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let candidates = reports + files
        // Only what this host doesn't have yet: a file goes again only if it
        // grew since it was sent (the current log always has). Re-sending the
        // whole day each time would cost ~2.7 MB on a tether.
        let sentSizes = Self.uploadedLogs(for: hostKey)
        // ≤ 512 KB per upload, newest first (~30 s at the paced 16 KB/s);
        // anything older still unsent goes on a later upload.
        var picked: [URL] = [], budget = 512 << 10, skipped = 0
        for (url, _, size) in candidates where size <= budget {
            if sentSizes[url.lastPathComponent] == size { skipped += 1; continue }
            picked.append(url)
            budget -= size
        }
        if !picked.contains(SessionLog.shared.url) { picked.insert(SessionLog.shared.url, at: 0) }
        SessionLog.shared.write("log_upload", "files=\(picked.count) already_sent=\(skipped)")
        controller.sendLogs(picked, onFileSent: { name, size in
            MainActor.assumeIsolated { Self.noteUploadedLog(name, size: size, for: hostKey) }
        }) { [weak self] text in
            MainActor.assumeIsolated { self?.note(text) } // delivered on main
        }
    }

    /// Per-host ledger of uploaded logs: file name → size when sent.
    private static let uploadedLogsKey = "glassact.viewer.uploadedLogs"
    private static func uploadedLogs(for host: String) -> [String: Int] {
        let all = UserDefaults.standard.dictionary(forKey: uploadedLogsKey) as? [String: [String: Int]] ?? [:]
        return all[host] ?? [:]
    }
    private static func noteUploadedLog(_ name: String, size: Int, for host: String) {
        var all = UserDefaults.standard.dictionary(forKey: uploadedLogsKey) as? [String: [String: Int]] ?? [:]
        var mine = all[host] ?? [:]
        mine[name] = size
        // Bounded: names older than the 24 h window never match again anyway.
        if mine.count > 200 {
            for key in mine.keys.sorted().prefix(mine.count - 200) { mine[key] = nil }
        }
        all[host] = mine
        UserDefaults.standard.set(all, forKey: uploadedLogsKey)
    }

    @objc private func showConnectWindow() {
        if let window = connectWindow, let hosting = connectHosting {
            HostedWindowSizing.fit(window, hosting)
        }
        connectWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The connect window, back in place of a session window that is going:
    /// at once, without the window's appear animation.
    private func showConnectWindowInstantly() {
        guard let window = connectWindow else { return }
        let behavior = window.animationBehavior
        window.animationBehavior = .none
        showConnectWindow()
        window.animationBehavior = behavior
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let extras = extensions.compactMap { $0.settingsPictureSection() }
            let view = SettingsView(settings: settings, viewerFingerprint: viewerFingerprint, knownHosts: knownHosts,
                                    nearby: model.nearby, pictureExtras: extras) { [weak self] key, fingerprint in
                self?.forgetRememberedWindowSizes(addressKey: key, fingerprint: fingerprint)
            }
            let hosting = NSHostingController(rootView: view)
            if !HostedWindowSizing.swiftUISizesWindows {
                // Grouped Form scrolls inside a fixed 500×430 window; clearing
                // SwiftUI sizing constraints below macOS 27 keeps AppKit out of
                // the update-constraints loop (#173) without using sizeThatFits
                // (which a scrolling Form fills greedily).
                hosting.sizingOptions = []
            }
            let window = NSWindow(contentViewController: hosting)
            window.title = "Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            if !HostedWindowSizing.swiftUISizesWindows {
                window.setContentSize(NSSize(width: 500, height: 430))
            }
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func showAbout() {
        AboutPanel.show(tagline: "Shows and controls another Mac’s screen — pixel-exact, over a lossy network.")
    }

    /// The standard menus. Key equivalents are safe while a session has
    /// focus: CanvasView claims every key equivalent first
    /// (performKeyEquivalent) and forwards it to the host, so ⌘C, ⌘Q… act on
    /// the remote Mac; these menus are for the mouse and the other windows.
    private func buildMainMenu() {
        let main = NSMenu()
        @discardableResult
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = modifiers
            i.target = target
            return i
        }
        let services = NSMenu()
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApp.servicesMenu = services
        submenu("Glass Act Viewer", [
            item("About Glass Act Viewer", #selector(showAbout), target: self),
        ] + (updater.isEnabled ? [updater.menuItem()] : []) + [
            .separator(),
            item("Settings…", #selector(showSettings), ",", target: self),
            .separator(),
            servicesItem,
            .separator(),
            item("Hide Glass Act Viewer", #selector(NSApplication.hide(_:)), "h", target: NSApp),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option],
                 target: NSApp),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp),
            .separator(),
            item("Quit Glass Act Viewer", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
        ])
        submenu("Connection", [
            item("Connect…", #selector(showConnectWindow), "k", target: self),
            item("Disconnect", #selector(disconnect), "d", [.command, .shift], target: self),
            item("Stop Agent", #selector(stopAgent), "", target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        displaysMenu.onPick = { [weak self] id in self?.controller?.selectDisplay(id) }
        submenu("View", [
            // Hidden unless the host has displays to pick from (DisplaysMenu).
            displaysMenu.viewMenuItem,
            // Mouse-driven while a session has focus: every key equivalent
            // goes to the host (CanvasView.performKeyEquivalent).
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ] + extensions.flatMap { $0.viewMenuItems() })
        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp),
        ])
        NSApp.windowsMenu = window
        let help = submenu("Help", [
            item("Send Logs to Host", #selector(sendLogsToHost), target: self),
        ] + extensions.flatMap { $0.helpMenuItems() } + [
            .separator(),
            item("Open Current Log", #selector(openCurrentLog), target: self),
            item("Show Logs in Finder", #selector(showSessionLogs), target: self),
            item("Show Crash Reports in Finder", #selector(showCrashReports), target: self),
            .separator(),
            item("Copy Viewer ID", #selector(copyViewerFingerprint), target: self),
        ])
        NSApp.helpMenu = help
        NSApp.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(disconnect), #selector(sendLogsToHost):
            return controller != nil
        case #selector(stopAgent):
            return agentActive
        case #selector(copyViewerFingerprint):
            return !viewerFingerprint.isEmpty
        default:
            return true
        }
    }

    @objc private func copyViewerFingerprint() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(viewerFingerprint, forType: .string)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func buildConnectWindow() {
        let sections = extensions.compactMap { $0.connectSection() }
        let view = ConnectView(model: model, extraSections: sections) { [weak self] in
            self?.scheduleConnectWindowRefit()
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = HostedWindowSizing.sizingOptions
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Connect" // Window menu
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false // ARC owns it; avoid AppKit double-release on close
        HostedWindowSizing.fitInitial(window, hosting) // its real size, so centering is centered
        window.center()
        window.makeKeyAndOrderFront(nil)
        connectWindow = window
        connectHosting = hosting
    }

    /// Below macOS 27, SwiftUI doesn't size the connect window directly
    /// (`HostedWindowSizing`, #173). Coalesce content-size changes onto the
    /// next main-queue turn so resizing always runs outside AppKit's display
    /// cycle.
    private func scheduleConnectWindowRefit() {
        guard !HostedWindowSizing.swiftUISizesWindows, !connectRefitPending else { return }
        connectRefitPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.connectRefitPending = false
            guard let window = self.connectWindow, let hosting = self.connectHosting else { return }
            HostedWindowSizing.fit(window, hosting)
        }
    }

    /// The connect window's Connect: a fork's extension may take it over
    /// (`ViewerExtension.connectTyped`); otherwise, or with a port to fix,
    /// what was typed is dialed. Every Connect begins a new attempt, so an
    /// extension's probe for an older one never dials (`TypedConnectAttempts`).
    /// What it carries is what was typed now: a later edit changes nothing.
    /// While the extension probes, the window shows it connecting, with Cancel.
    private func connectTyped() {
        guard controller == nil else { return }
        dialFromCommandLine = false
        let attempt = typedConnects.begin()
        // Before anything is checked: an extension's own probe for an earlier
        // Connect (a saved Mac's row) dials nothing once this one was pressed.
        for e in extensions { e.connectsSuperseded() }
        let host = model.trimmedHost
        guard !host.isEmpty, let port = UInt16(model.port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            _ = typedConnects.finish(attempt)
            return connect()
        }
        let typedKey = model.hostKey.trimmingCharacters(in: .whitespaces)
        let request = ViewerTypedConnect(
            host: host, port: port, typedKey: typedKey,
            finish: { [weak self] in self?.finishTypedConnect(attempt) ?? false },
            dialAsTyped: { [weak self] in
                guard let self, self.finishTypedConnect(attempt), self.controller == nil,
                      self.model.phase == .idle else { return false }
                self.extensionDial = nil
                self.model.host = host
                self.model.port = String(port)
                self.model.hostKey = typedKey
                self.connect()
                return true
            })
        for e in extensions where e.connectTyped(request) {
            // Probing (it neither dialed nor finished during the call): connecting, with Cancel.
            if controller == nil, typedConnects.takenOver(attempt) {
                model.notice = nil
                model.phase = .connecting
            } else {
                _ = typedConnects.finish(attempt)
            }
            return
        }
        _ = typedConnects.finish(attempt)
        connect()
    }

    /// An extension's probe for a typed Connect is over: true when that
    /// Connect is still the latest (the window back to ready for the dial
    /// that follows), false when a newer Connect or Cancel came first.
    private func finishTypedConnect(_ attempt: TypedConnectAttempts.Token) -> Bool {
        let probing = typedConnects.probing
        guard typedConnects.finish(attempt) else { return false }
        if probing, controller == nil, model.phase == .connecting { model.phase = .idle }
        return true
    }

    @objc private func connect() {
        guard controller == nil else { return }
        pendingRedial?.cancel()
        pendingRedial = nil
        let host = model.trimmedHost
        guard !host.isEmpty else { return }
        guard let port = UInt16(model.port.trimmingCharacters(in: .whitespaces)), port > 0 else {
            model.notice = .init(kind: .problem, text: "Enter a port number from 1 to 65535.")
            model.showAdvanced = true
            return
        }
        let typed = model.hostKey.trimmingCharacters(in: .whitespaces)
        let pinned = extensionDial.flatMap { $0.host == host && $0.port == port ? $0 : nil }
        // Pin: a fork's pinned dial's key, else what the user typed, else the
        // key remembered for this host:port, else trust on first use
        // (remembered once a session actually comes up — see rememberHostKeyIfNew).
        let fingerprint = pinned?.fingerprint
            ?? (typed.isEmpty ? (knownHosts.fingerprint(host: host, port: port) ?? "") : typed)
        // Other spellings of this address hold different saved keys (written
        // by an older Viewer): never trust on first use, and never pick one.
        if fingerprint.isEmpty, knownHosts.isConflicted(host: host, port: port) {
            model.notice = .init(kind: .problem, text: "Different keys are saved for \(host).",
                                 detail: "Enter its host key under Advanced, or forget the keys you don’t trust "
                                    + "in Settings › Known Hosts.")
            model.showAdvanced = true
            return
        }
        trustingOnFirstUse = fingerprint.isEmpty
        dialHost = host
        dialPort = port
        dialPin = fingerprint
        dialPinIsEnteredKey = pinned == nil && !typed.isEmpty
        if dialPinIsEnteredKey { model.bindHostKey() } // dialed here: another address clears it
        sessionName = pinned?.name ?? model.displayName
        if !dialFromCommandLine { model.save() }
        model.notice = nil
        if model.phase == .idle { model.phase = .connecting }
        note(trustingOnFirstUse ? "connecting to a new host (trust on first use)…" : "connecting…")
        let target = ViewerDialTarget(host: host, port: port, fingerprint: fingerprint,
                                      identity: viewerIdentity, cursorMetadata: cursorMetadata,
                                      videoDecoders: extensions.reduce(.glassAct(av1: settings.videoAV1)) {
                                          $1.videoDecoders($0, host: host, port: port)
                                      },
                                      deviceName: ViewerSession.computerName)
        var extensionController: ViewerController?
        for e in extensions where extensionController == nil { extensionController = e.makeController(for: target) }
        let controller = extensionController
            ?? ViewerController(host: target.host, port: target.port, fingerprint: target.fingerprint,
                                identity: target.identity, cursorMetadata: target.cursorMetadata,
                                videoDecoders: target.videoDecoders, deviceName: target.deviceName)
        controller.pasteboard = MacPasteboard()
        controller.onStatus = { text in
            print("glassact-viewer: \(text)")
            SessionLog.shared.text("status", text)
            Self.log.notice("\(text, privacy: .public)")
        }
        canvasNotice = nil
        controller.onHostNotice = { [weak self, weak controller] code in
            guard let self, let controller, self.controller === controller else { return }
            self.hostNoticeChanged(code)
        }
        // Identity-checked: a late failure from a controller we already
        // replaced must not tear down the new session.
        controller.onConnectionFailed = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.handleConnectionFailure()
        }
        controller.onHostKeyChanged = { [weak self, weak controller] expected, presented in
            guard let self, let controller, self.controller === controller else { return }
            self.handleHostKeyChanged(expected: expected, presented: presented)
        }
        controller.onWindowList = { [weak self, weak controller] windows in
            guard let self, let controller, self.controller === controller else { return }
            let ids = windows.map(\.windowID)
            switch self.singleWindowFlow.receivedWindowList(ids) {
            case .restoreWindow(let id):
                self.selectWindow(id)
            case .showPicker:
                self.showWindowPicker(windows)
            case nil:
                guard self.model.phase == .loadingPicture, self.pictureWait == nil,
                      self.selectedWindowID != 0, !ids.contains(self.selectedWindowID) else { return }
                self.singleWindowFlow.reopenPicker()
                self.model.phase = .choosingWindow
                self.showWindowPicker(windows)
            }
        }
        controller.onHostEndedSession = { [weak self, weak controller] reason in
            guard let self, let controller, self.controller === controller else { return }
            self.handleHostEndedSession(reason)
        }
        controller.onIncompatibleHost = { [weak self, weak controller] version in
            guard let self, let controller, self.controller === controller else { return }
            self.handleIncompatibleHost(version)
        }
        controller.onGeometryChanged = { [weak self, weak controller] grid in
            guard let self, let controller, self.controller === controller else { return }
            self.handleGeometryChanged(grid)
        }
        controller.onDisplayPickerChanged = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller else { return }
            self.displaysMenu.update(controller.displayPicker)
        }
        controller.onConfigured = { [weak self, weak controller] grid in
            guard let self, let controller, self.controller === controller, self.awaitingConfigure else { return }
            self.configured(grid: grid)
        }
        controller.onPictureReady = { [weak self, weak controller] grid in
            guard let self, let controller, self.controller === controller else { return }
            self.pictureReady(grid: grid)
        }
        singleWindowFlow.beginSession(singleWindow: model.shareMode == .window)
        controller.singleWindow = singleWindowFlow.userChoseSingleWindow
        controller.setQualityPrefs(floor: settings.qualityFloor, motionPreference: settings.motionPreference)
        self.controller = controller
        updateAgentSharing() // a new dial gets a new driver; agents keep their socket
        if noPause {
            controller.setPauseEnabled(false)
            print("glassact-viewer: --no-pause — pausing while occluded disabled (demo mode)")
        }
        for e in extensions { e.sessionWillStart(controller, host: host, port: port) }

        // Handshake geometry (set BEFORE start): the request rides HELLO_OK,
        // the host holds pixels until settled — no data at a rejected size.
        // Single-window mode skips this: the canvas is the window's own pixels,
        // so there's no display resolution to negotiate.
        handshakeUsedRememberedSize = false
        if !singleWindowFlow.userChoseSingleWindow,
           let screen = NSScreen.main ?? connectWindow?.screen ?? NSScreen.screens.first {
            let mode = model.resolution.rawValue + 1 // 1=ClientRes 2=Scale 3=Native 4=Virtual
            let scale = Int(screen.backingScaleFactor)
            // frame, not visibleFrame: display MODES are full-screen sizes.
            var pts = screen.frame.size
            if mode == Int(GeometryMode.virtualDisplay) || mode == Int(GeometryMode.scale) {
                // A virtual display the size of the session window (it then
                // follows the window — see requestVirtualDisplaySize): the
                // remembered windowed size clamped to this screen, else most of
                // the screen. Scale Down fits the same window, so its picture
                // shows 1:1: scaled to the full screen, it overflowed the
                // visible area (menu bar, Dock) and opened a pan viewport instead.
                let screenMax = Self.largestWindowContentSize(on: screen)
                if let windowMode = SessionWindowMode(geometryMode: UInt8(mode)),
                   let remembered = windowSizes.size(fingerprint: activeHostFingerprint,
                                                     addressKey: activeAddressKey,
                                                     mode: windowMode) {
                    windowSizes.promote(fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: windowMode)
                    pts = SessionWindowSizing.handshakeContentSize(remembered: remembered,
                                                                   mode: windowMode,
                                                                   screenMax: screenMax)
                    handshakeUsedRememberedSize = true
                } else {
                    pts = screenMax
                }
            }
            let name = ["", "Client Resolution", "Scale", "Native", "Virtual Display"][mode]
            print("glassact-viewer: geometry request: \(name) \(Int(pts.width))×\(Int(pts.height)) @\(scale)x"
                  + (handshakeUsedRememberedSize ? " (remembered)" : ""))
            controller.setRequestedGeometry(mode: UInt8(mode),
                                            widthPoints: Int(pts.width),
                                            heightPoints: Int(pts.height), scale: scale)
            requestedGeometry = (UInt8(mode), Int(pts.width), Int(pts.height), scale)
        }
        // `onConfigured` takes it from here (and the session window waits on
        // `onPictureReady`): no polling.
        awaitingConfigure = true
        controller.start()
    }

    private func configured(grid: TileGrid) {
        awaitingConfigure = false
        approvalWaitStarted = nil
        rememberHostKeyIfNew()
        // (a snapshot written on the apply queue before this callback hopped here: no wait on it)
        let supportsWindowList = controller?.hostSupportsWindowList() == true
        if singleWindowFlow.userChoseSingleWindow && singleWindowFlow.selectedWindowID == 0
            && !supportsWindowList && singleWindowFlow.hostNotice != HostNotice.screenLocked {
            note("host did not offer window list — showing full display")
        }
        let actions = singleWindowFlow.sessionConfigured(hostSupportsWindowList: supportsWindowList)
        applySingleWindowActions(actions)
    }

    private func stopPictureWait() {
        pictureWait = nil
        pictureWaitGeneration += 1
    }

    /// Show the session window only once the canvas has content: on a slow
    /// link the first tiles or video frame can take seconds, and a window
    /// shown at the handshake sat black meanwhile. The connect window says
    /// what's happening until then. Uses the canvas as configured when the
    /// picture arrives (an in-session resize before it only changes the size).
    private func presentOnFirstPicture(sharedWindow: Bool) {
        if pictureWait == sharedWindow { return }
        stopPictureWait()
        pictureWait = sharedWindow
        let generation = pictureWaitGeneration
        model.phase = .loadingPicture
        // The picture may be here already; `onPictureReady` brings it otherwise. Read from the
        // controller's snapshot (written on the apply queue before `onPictureReady` hops here,
        // so a picture that isn't there yet is announced later), on the next turn: never a wait
        // on the apply queue, and never a window opened in the middle of the caller's actions.
        guard let controller else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pictureWaitGeneration == generation, self.controller === controller,
                      controller.hasPictureNow, let grid = controller.configuredGrid() else { return }
                self.pictureReady(grid: grid)
            }
        }
    }

    /// The canvas has content (`onPictureReady`, or the check as the wait
    /// began): show the session window the wait is for, if one is.
    private func pictureReady(grid: TileGrid) {
        guard let sharedWindow = pictureWait else { return }
        stopPictureWait()
        openCanvasWindow(grid: grid, sharedWindow: sharedWindow)
        if sharedWindow { maybeRequestHostFit(grid: grid) }
    }

    /// Trust on first use: the first session with an unpinned host proved
    /// out (both TLS directions + the HELLO), so remember the key it used.
    /// A Host key the user entered is remembered too, where nothing is saved
    /// for the address yet (`rememberEnteredHostKey`).
    private func rememberHostKeyIfNew() {
        if dialPinIsEnteredKey, let presented = controller?.observedHostFingerprint {
            return rememberEnteredHostKey(presented)
        }
        guard trustingOnFirstUse, let presented = controller?.observedHostFingerprint else { return }
        trustingOnFirstUse = false
        do {
            try knownHosts.remember(host: dialHost, port: dialPort, fingerprint: presented)
            windowSizes.migrateAddressToFingerprint(addressKey: KnownHosts.key(host: dialHost, port: dialPort),
                                                    fingerprint: presented)
            let code = controller?.verificationCode().map { " · code \($0)" } ?? ""
            note("trusted new host key \(presented) for \(dialHost):\(dialPort)\(code)")
        } catch {
            note("couldn't remember the host key: \(error.localizedDescription)")
        }
    }

    /// The session proved the Host key the user entered: Known Hosts pins it
    /// for this address unless another key is saved there (replacing that is
    /// the user's call: Forget Saved Key), and once it does, the field is
    /// cleared, so the next address typed isn't dialed with this Mac's key.
    private func rememberEnteredHostKey(_ presented: String) {
        do {
            guard try knownHosts.rememberEntered(host: dialHost, port: dialPort, fingerprint: presented) else {
                return note("another key is saved for \(dialHost):\(dialPort): kept, and the host key entered stays")
            }
        } catch {
            return note("couldn't remember the host key: \(error.localizedDescription)")
        }
        windowSizes.migrateAddressToFingerprint(addressKey: KnownHosts.key(host: dialHost, port: dialPort),
                                                fingerprint: presented)
        note("remembered the host key entered for \(dialHost):\(dialPort)")
        if QUICIdentity.normalize(model.hostKey) == QUICIdentity.normalize(presented) { model.hostKey = "" }
    }

    /// The host ended the session on purpose (single-window mode: the shared
    /// window closed or its app quit). Back to the connect window — no
    /// redial: there's nothing to reconnect to.
    private func handleHostEndedSession(_ reason: String) {
        SessionLog.shared.write("ended_by_host", "reason=\"\(reason)\"")
        endSession()
        model.notice = .init(kind: .info, text: "“\(sessionName)” ended the session: \(reason).")
    }

    /// The host runs a different build (another wire version): the two
    /// ends must match (until 1.0 the protocol changes between builds), so
    /// redialing can't help. Say which side is behind, and offer to update.
    private func handleIncompatibleHost(_ hostVersion: UInt8) {
        SessionLog.shared.write("incompatible_host", "host_wire=\(hostVersion) viewer_wire=\(WireVersion.current)")
        endSession()
        let hostNewer = hostVersion > WireVersion.current
        let which = hostNewer ? "this Viewer" : "Glass Act Host on “\(sessionName)”"
        model.notice = .init(kind: .problem,
                             text: "Didn’t connect: “\(sessionName)” runs a \(hostNewer ? "newer" : "older") "
                                 + "version of Glass Act. Update \(which).",
                             detail: "host protocol \(hostVersion), this Viewer \(WireVersion.current)")
        let alert = NSAlert()
        alert.messageText = "“\(sessionName)” runs a different version of Glass Act"
        alert.informativeText = "This Host and Viewer are too far apart in version to work together. "
            + (hostNewer ? "The Host is newer: update this Viewer."
                         : "This Viewer is newer: update Glass Act Host on “\(sessionName)” (its menu › Check for Updates…).")
        if hostNewer && updater.isEnabled {
            alert.addButton(withTitle: "Check for Updates…")
            alert.addButton(withTitle: "Not Now")
            if alert.runModal() == .alertFirstButtonReturn { updater.checkForUpdates(nil) }
        } else {
            alert.runModal()
        }
    }

    /// A pinned host presented a different key: never redial into it. Like
    /// SSH, re-trusting is a deliberate act (forget, then connect again).
    private func handleHostKeyChanged(expected: String, presented: String) {
        let host = dialHost, port = dialPort
        // The key this dial pinned was remembered (Known Hosts, or a fork's
        // saved Mac: `ViewerAppControls.connect`, pinned whether or not its
        // key could be written to Known Hosts), unless it is the Host key
        // entered under Advanced: that gets Cancel only. So does a sign-in's
        // key on a dial that pinned none (trust on first use): nothing saved.
        let remembered = !dialPinIsEnteredKey && !dialPin.isEmpty
            && QUICIdentity.normalize(expected) == QUICIdentity.normalize(dialPin)
        endSession() // a fork's pinned dial (`extensionDial`) ends with it
        model.notice = .init(kind: .problem, text: "Didn’t connect: “\(sessionName)” presented a different key.",
                             detail: "expected \(expected), presented \(presented)")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = remembered ? "“\(sessionName)” has a new identity"
                                       : "The host key doesn’t match"
        let source = remembered ? "the one remembered from earlier connections" : "the host key you entered"
        // A Host key entered for this dial gets no way past it here (Cancel only): say what to do instead.
        let advice = !remembered && dialPinIsEnteredKey
            ? "If you copied this key from the host, don’t connect. If it belongs to another Mac, "
                + "clear Host key under Advanced and try again."
            : "Only continue if you know why it changed."
        alert.informativeText = """
            \(host) presented a different key than \(source).

            Expected:  \(SettingsView.abbreviated(expected))
            Presented: \(SettingsView.abbreviated(presented))

            This happens when the host’s identity was reset — and it’s also exactly \
            what someone listening in between would look like. \(advice)
            """
        alert.addButton(withTitle: "Cancel") // Escape
        if remembered {
            let forget = alert.addButton(withTitle: "Forget Saved Key")
            // Liquid Glass (macOS 26+) draws an alert's destructive button
            // as red text on a translucent red pill: about 1.5:1 in Dark
            // Mode, 2.2:1 in Light. NSAlert overrides its buttons' bezel
            // color, content tint, tint prominence and title color, so the
            // standard button (the label color on glass, as Cancel) is the
            // legible one; the critical style and the text carry the warning.
            if #unavailable(macOS 26) { forget.hasDestructiveAction = true }
        }
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        try? knownHosts.forget(host: host, port: port)
        forgetRememberedWindowSizes(addressKey: KnownHosts.key(host: host, port: port), fingerprint: expected)
        // A fork's saved Mac under that key goes too (its other addresses'
        // pins with it), or its next Connect would pin the old key again.
        for e in extensions { e.hostKeyForgotten(host: host, port: port, fingerprint: expected) }
        model.notice = .init(kind: .info,
                             text: "Forgot the saved key. Connect again to trust the host’s new key — "
                                + "then check the code it shows matches.")
    }

    /// The user cancelled from the connect window (connecting, waiting for
    /// approval, reconnecting, or choosing a window).
    private func cancelConnecting() {
        note("cancelled")
        for e in extensions { e.connectsSuperseded() }
        endSession()
    }

    /// Connection › Disconnect, or the session window closed.
    @objc private func disconnect() {
        guard controller != nil else { return }
        note("disconnected by the user")
        let name = sessionName
        endSession()
        model.notice = .init(kind: .info, text: "Disconnected from “\(name)”.")
    }

    /// Drop the session (whatever stage it reached) and return to the
    /// connect window, ready for the next Connect.
    private func endSession() {
        pendingRedial?.cancel(); pendingRedial = nil
        typedConnects.cancel() // an extension's probe for the Connect it ends dials nothing
        // Redials keep a fork's pinned dial (they never come through here);
        // the next session is a new Connect, which pins its own key.
        extensionDial = nil
        awaitingConfigure = false
        stopPictureWait()
        windowPicker?.close(); windowPicker = nil
        // The connect window comes back as it stays, idle: not animating
        // out of the session's status as it appears.
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { model.phase = .idle }
        teardownCanvasWindow(showConnect: true)
        controller?.agentDriver?.endAgentSession()
        let ended = controller != nil
        controller?.stop(); controller = nil
        for e in extensions { if ended { e.sessionDidEnd() } else { e.redialsEnded() } }
        updateAgentSharing()
        reconnect.reset()
        approvalWaitStarted = nil
        askedHowToJoin = false
        signInGeneration += 1
        model.signInPassword = ""
        model.signInError = nil
        model.signInBusy = false
        model.signInHostKey = nil
        model.connectHint = nil
        singleWindowFlow.reset() // the next Connect re-picks a window
        selectedWindowTitle = ""
        canvasNotice = nil
        sessionStatus = nil
        handshakeUsedRememberedSize = false
        model.phase = .idle
        showConnectWindow()
    }

    /// The host sent its shareable-window list → show the picker. On pick, tell
    /// the host to swap its capture to that window: the host reconfigures in
    /// place (no reconnect) and re-HELLOs at the window's dimensions, which
    /// arrives as onGeometryChanged and waits for the picked window's first
    /// frame before opening the presentation window.
    private func showWindowPicker(_ windows: [WireWindow]) {
        let picker = WindowPicker()
        windowPicker = picker
        picker.show(windows: windows, hostName: sessionName, onPick: { [weak self] id in
            guard let self else { return }
            self.windowPicker = nil
            self.selectedWindowTitle = windows.first { $0.windowID == id }.map {
                [$0.appName, $0.title].filter { !$0.isEmpty }.joined(separator: " — ")
            } ?? "Shared window"
            self.note("sharing \(self.selectedWindowTitle)…")
            self.selectWindow(id)
        }, onCancel: { [weak self] in
            guard let self else { return }
            self.windowPicker = nil
            self.singleWindowFlow.cancelledPicker()
            self.cancelConnecting()
        })
    }

    private func selectWindow(_ id: UInt32) {
        singleWindowFlow.pickedWindow(id)
        syncSingleWindowControllerFlag()
        model.phase = .loadingPicture
        controller?.selectWindow(id)
    }

    /// In-session geometry change (§4.10; window pick / resize / fullscreen /
    /// revert): the canvas was reconfigured on the live connection. After a
    /// pick (when no canvas is up yet), wait for the picked window's first
    /// real frame so no stale Lock Screen frame flashes; otherwise rebuild its
    /// present surfaces to the new grid in place — no reconnect, no window
    /// recreation.
    private func handleGeometryChanged(_ grid: TileGrid) {
        note("geometry \(grid.width)×\(grid.height)")
        if canvasWindow == nil {
            if let action = singleWindowFlow.receivedGeometryChanged(canvasOpen: false) {
                applySingleWindowActions([action])
            }
        } else {
            shownGrid = grid
            rebuildCanvasContent(grid: grid)
        }
    }

    /// If the shared window's native size is larger than the viewer's screen,
    /// ask the host to resize the real window down to fit (preserving
    /// aspect). The host resizes + re-HELLOs, and the content settles crisp at
    /// native pixels instead of pan-scrolling or minifying. Sent once per open;
    /// a window that already fits is left at native (crispest).
    private func maybeRequestHostFit(grid: TileGrid) {
        guard let visible = NSScreen.main?.visibleFrame.size else { return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let naturalW = CGFloat(grid.width) / scale
        let naturalH = CGFloat(grid.height) / scale
        let maxW = visible.width * 0.9, maxH = visible.height * 0.9
        guard naturalW > maxW || naturalH > maxH else { return } // already fits → keep native
        let fit = min(maxW / naturalW, maxH / naturalH)
        let tw = Int((naturalW * fit).rounded())
        let th = Int((naturalH * fit).rounded())
        note("fitting window to screen (\(tw)×\(th))…")
        controller?.windowControl(action: WindowAction.resize, width: tw, height: th)
    }

    /// Reconfigure the presentation to a new grid IN PLACE, keeping the same
    /// window (and its user-chosen size) and the same CanvasView — the new-dim
    /// canvas fit-scales into it, crisp once the host's native pixels match.
    /// Swapping the contentView here would crash AppKit's window-transform
    /// animation, so we reconfigure the existing view instead.
    private func rebuildCanvasContent(grid: TileGrid) {
        (canvasWindow?.contentView as? CanvasView)?.reconfigure(grid: grid)
        refitWindow(to: grid)
    }

    static let unlimitedSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

    /// The remote screen changed size mid-session (someone at the host
    /// picked another resolution, the shared display changed, auto-scale
    /// halved the capture). A fit window keeps its aspect lock on the new
    /// picture, so it stays edge to edge: left on the old one, a new shape
    /// would sit in black bars. Same shape (auto-scale, a Scale Down
    /// re-fit): the window keeps its size and the picture scales to fill
    /// it. A new shape: the window reshapes at about its current area.
    private func refitWindow(to grid: TileGrid) {
        guard let window = canvasWindow, !singleWindowMode, !virtualMode, !canvasPanMode else { return }
        let scale = window.backingScaleFactor
        let natural = NSSize(width: CGFloat(grid.width) / scale, height: CGFloat(grid.height) / scale)
        let fullScreen = window.styleMask.contains(.fullScreen)
        let current = window.contentLayoutRect.size
        let previous = (fullScreen ? windowedLimits?.aspect : window.contentAspectRatio) ?? natural
        let sameShape = previous.width > 0
            && abs((natural.width / natural.height) / (previous.width / previous.height) - 1) < 0.005
        if fullScreen {
            // Applied on leaving full screen; a full-screen reshape's
            // picture isn't the windowed one (its restore re-fits).
            guard !fullScreenReshaped else { return }
            windowedLimits = (Self.unlimitedSize, natural)
            return
        }
        window.contentAspectRatio = natural
        guard !sameShape else { return }
        let bound = window.screen?.visibleFrame.size ?? current
        let area = current.width * current.height
        let wantW = (area * natural.width / natural.height).squareRoot()
        let target = Self.aspectFitSize(natural, within: NSSize(
            width: min(bound.width - 40, wantW),
            height: min(bound.height - 40, wantW * natural.height / natural.width)),
            allowUpscale: true)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: target))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height) // keep the top-left
        isProgrammaticResize = true
        window.setFrame(frame, display: true, animate: false)
        openedCanvasSize = window.contentView?.bounds.size
        isProgrammaticResize = false
        // Reshaped programmatically for a new display aspect (e.g. Displays menu);
        // don't overwrite the user's saved size on teardown unless they resize again.
        windowSizeEditedByUser = false
    }

    /// The largest size with `natural`'s aspect that fits `bound`, never
    /// past 1:1 unless `allowUpscale`. The height follows the rounded width, so the aspect is
    /// exact to the point and no sliver of the window goes uncovered.
    static func aspectFitSize(_ natural: NSSize, within bound: NSSize, allowUpscale: Bool = false) -> NSSize {
        SessionWindowSizing.aspectFitSize(natural, within: bound, allowUpscale: allowUpscale)
    }

    /// A flaky radio should cost seconds, not a manual re-dial: tear the
    /// session down and redial with the same parameters, bounded.
    private func handleConnectionFailure() {
        guard let failed = controller else { return }
        let wasInSession = canvasWindow != nil
        // A host that hasn't approved this viewer refuses the handshake until
        // its user answers; keep redialing (outside the retry budget) while
        // both screens show the code, up to a limit.
        let awaitingApproval = failed.lastFailureAwaitsApproval && !wasInSession
        // A refused redial usually fails before the host's key is seen, so
        // without a code; while its user is still deciding, keep the code
        // shown (the same host and key, the same code). Otherwise the wait
        // turned into "Reconnecting" and gave up after the retry budget
        // instead of the approval limit.
        let code = awaitingApproval ? failed.verificationCode() : model.phase.approvalCode
        let presentedKey = failed.observedHostFingerprint
        let reason = failed.lastFailureReason
        // A dial over peer-to-peer Wi-Fi: its host can't be asked at `dialHost`, and has asked its user already.
        let overPeerToPeer = failed.pathInfo.kind == .peerToPeer
        awaitingConfigure = false
        stopPictureWait()
        windowPicker?.close()
        windowPicker = nil
        singleWindowFlow.connectionLost()
        canvasNotice = nil
        teardownCanvasWindow(showConnect: wasInSession)
        failed.stop()
        controller = nil
        for e in extensions { e.sessionDidEnd() }
        // A first dial that never reached a session may be the host refusing
        // a key it hasn't approved — under TLS 1.3 that can look like any
        // dropped connection from here. Ask it (once per Connect) how new
        // viewers get in: a sign-in with its Mac's account, its user's
        // approval, or not at all.
        // darko-display: a pinned dial that never saw a key (`pinnedSilence`) didn't reach the Mac at all, so
        // don't burn a slow `askHowToJoin` SignInClient probe against an unreachable address (matches iOS).
        let pinnedSilence = !dialPin.isEmpty && presentedKey == nil
        if !wasInSession, !askedHowToJoin, !pinnedSilence, !overPeerToPeer, model.phase == .connecting {
            askedHowToJoin = true
            askHowToJoin(code: code, presentedKey: presentedKey, reason: reason)
            return
        }
        continueAfterFailure(code: code, wasInSession: wasInSession, reason: reason)
    }

    /// Redial (or give up) after a failed dial or a lost session. `code`:
    /// the host's user is deciding whether to approve this viewer.
    private func continueAfterFailure(code: String?, wasInSession: Bool, reason: String) {
        if let code {
            let started = approvalWaitStarted ?? Date()
            approvalWaitStarted = started
            if Date().timeIntervalSince(started) > Self.approvalWaitLimit {
                SessionLog.shared.write("gave_up", "reason=approval_timeout")
                endSession()
                model.notice = .init(kind: .problem,
                                     text: "“\(sessionName)” didn’t approve this viewer. Connect again, "
                                        + "then click Allow on the host.")
                return
            }
            reconnect.reset()
            model.phase = .awaitingApproval(code: code)
        }
        guard let attempt = reconnect.nextAttempt() else {
            SessionLog.shared.write("gave_up", "attempts=\(ReconnectPolicy.maxAttempts)")
            endSession()
            model.notice = .init(kind: .problem,
                                 text: model.nearby.isBlocked
                                    ? "Couldn’t reach “\(sessionName)”. Glass Act Viewer isn’t allowed on the local "
                                        + "network — turn on Local Network for it in Privacy & Security."
                                    : "Couldn’t reach “\(sessionName)”. Check that Glass Act Host is running "
                                        + "there and that both Macs are on the same network.",
                                 detail: reason.isEmpty ? nil : reason)
            return
        }
        print("glassact-viewer: reconnecting (attempt \(attempt)/\(ReconnectPolicy.maxAttempts))…")
        SessionLog.shared.write("reconnect", "attempt=\(attempt) of=\(ReconnectPolicy.maxAttempts)")
        if code == nil, wasInSession || model.phase != .connecting {
            model.phase = .reconnecting(attempt: attempt)
        } else if code == nil, trustingOnFirstUse {
            // A host that hasn't approved this viewer can also just hold the
            // handshake while its user decides.
            model.connectHint = "If this is your first time connecting, “\(sessionName)” may be asking "
                + "its user to allow this viewer."
        }
        showConnectWindow()
        let redial = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.connect() }
        }
        pendingRedial = redial
        DispatchQueue.main.asyncAfter(deadline: .now() + ReconnectPolicy.delaySeconds, execute: redial)
    }

    // MARK: - Signing in to a host (§3.9)

    /// Ask the host how new viewers get in: sign in (show the form), ask its
    /// user (the code), or not at all. No answer (unreachable, or a host
    /// without sign-in) carries on with the usual redial.
    private func askHowToJoin(code: String?, presentedKey: String?, reason: String) {
        let generation = signInGeneration
        // Pin what this dial pinned; on a first connection, the key the host
        // just presented — so the form talks to the same machine.
        let pin = dialPin.isEmpty ? (presentedKey ?? "") : dialPin
        note("asking how new viewers join…")
        SignInClient.send(SignInRequest(op: .query, device: ViewerSession.computerName),
                          host: dialHost, port: dialPort, pinnedFingerprint: pin,
                          identity: viewerIdentity, timeout: 5) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.controller == nil else { return }
                    self.handleHowToJoin(outcome, code: code, pin: pin, reason: reason)
                }
            }
        }
    }

    private func handleHowToJoin(_ outcome: SignInClient.Outcome, code: String?, pin: String, reason: String) {
        note("join: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .signInAvailable?:
            model.signInHostKey = trustingOnFirstUse ? (outcome.hostFingerprint ?? pin) : nil
            if model.signInUser.isEmpty { model.signInUser = NSUserName() }
            model.signInPassword = ""
            model.signInError = nil
            model.phase = .signingIn
            for e in extensions { e.redialsEnded() }
            showConnectWindow()
        case .approved?: // this key is approved: the failure was something else
            continueAfterFailure(code: nil, wasInSession: false, reason: reason)
        case .closed?:
            hostIsClosed()
        case .askOnHost?: // its user decides; both screens show the code
            let hostKey = outcome.hostFingerprint ?? presentedOrPin(pin)
            let askCode = code ?? hostKey.map {
                QUICIdentity.verificationCode(hostFingerprint: $0, viewerFingerprint: viewerFingerprint)
            }
            continueAfterFailure(code: askCode, wasInSession: false, reason: reason)
        default: // no answer: unreachable, or a host without sign-in
            continueAfterFailure(code: code, wasInSession: false, reason: reason)
        }
    }

    private func presentedOrPin(_ pin: String) -> String? { pin.isEmpty ? nil : pin }

    private func signIn() {
        guard model.canSignIn else { return }
        let generation = signInGeneration
        let pin = dialPin.isEmpty ? (model.signInHostKey ?? "") : dialPin
        let request = SignInRequest(op: .signIn, user: model.signInUser.trimmingCharacters(in: .whitespaces),
                                    password: model.signInPassword, device: ViewerSession.computerName)
        model.signInPassword = ""
        model.signInBusy = true
        model.signInError = nil
        note("signing in…")
        SignInClient.send(request, host: dialHost, port: dialPort, pinnedFingerprint: pin,
                          identity: viewerIdentity) { [weak self] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.signInGeneration == generation, self.model.phase == .signingIn else { return }
                    self.handleSignIn(outcome, pin: pin)
                }
            }
        }
    }

    private func handleSignIn(_ outcome: SignInClient.Outcome, pin: String) {
        model.signInBusy = false
        note("sign in: \(outcome.response.map { "\($0.status)" } ?? "no answer (\(outcome.error ?? "?"))")")
        if outcome.hostKeyMismatch, let presented = outcome.hostFingerprint {
            return handleHostKeyChanged(expected: pin, presented: presented)
        }
        switch outcome.response?.status {
        case .approved?:
            // The key the password went to is this host's: remember it now
            // (a first connection would otherwise wait for the session).
            if trustingOnFirstUse, let key = outcome.hostFingerprint {
                try? knownHosts.remember(host: dialHost, port: dialPort, fingerprint: key)
                windowSizes.migrateAddressToFingerprint(addressKey: KnownHosts.key(host: dialHost, port: dialPort),
                                                        fingerprint: key)
            }
            model.signInHostKey = nil
            model.signInError = nil
            model.phase = .connecting
            reconnect.reset()
            connect()
        case .wrongCredentials?:
            model.signInError = "The name or password is incorrect."
        case .tooManyAttempts?:
            let minutes = max(1, (Int(outcome.response?.retryAfterSeconds ?? 60) + 59) / 60)
            model.signInError = minutes == 1 ? "Too many attempts. Try again in a minute."
                                             : "Too many attempts. Try again in \(minutes) minutes."
        case .closed?:
            hostIsClosed()
        case .askOnHost?:
            // Its user changed the setting meanwhile: dial, and they'll be asked.
            model.phase = .connecting
            connect()
        default:
            model.signInError = "Couldn’t reach “\(sessionName)”. Check that it’s still on the network and try again."
        }
    }

    private func hostIsClosed() {
        endSession()
        model.notice = .init(kind: .problem,
                             text: "“\(sessionName)” isn’t accepting new viewers. On that Mac, choose who can "
                                + "connect in Glass Act Host › Options › New Viewers.")
    }

    /// Drop the presentation window and everything scoped to it (otherwise
    /// the title timer and occlusion observer would pile up across
    /// reconnects and keep polling the old session). The window itself is
    /// kept, cleared and ordered out, for the next session
    /// (`CanvasWindowReuse`), unless it is in full screen: then it closes.
    /// `showConnect`: the connect window takes its place, shown first.
    private func teardownCanvasWindow(showConnect: Bool = false) {
        saveWindowSizeOnTeardown()
        activeWindowMode = nil
        windowSizeEditedByUser = false
        openedCanvasSize = nil
        virtualResizeWork?.cancel()
        virtualResizeWork = nil
        scaleRefitWork?.cancel()
        scaleRefitWork = nil
        fullScreenReshaped = false
        titleTimer?.invalidate()
        titleTimer = nil
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        displaysMenu.attach(to: nil)
        guard let window = canvasWindow else {
            if showConnect { showConnectWindowInstantly() }
            return
        }
        let steps = CanvasWindowReuse.teardownSteps(fullScreen: window.styleMask.contains(.fullScreen),
                                                    inTransition: inFullScreenTransition,
                                                    alreadyClosing: canvasWindowClosing, showConnect: showConnect)
        let canvas = window.contentView as? CanvasView
        // No delegate calls from here on (a close below ends nothing twice).
        window.delegate = nil
        for step in steps {
            switch step {
            case .stopPresenting:
                canvas?.stopPresenting()
            case .clearPicture:
                canvas?.clearForReuse()
            case .showConnectWindow:
                showConnectWindowInstantly()
            case .orderOut:
                // At once: no fade showing the cleared window on its way out.
                let behavior = window.animationBehavior
                window.animationBehavior = .none
                window.orderOut(nil)
                window.animationBehavior = behavior
                // Hidden, and no transform animation under way: the canvas view (and the ended session it holds)
                // goes now, not at the next connect.
                window.contentView = nil
            case .close:
                window.close()
            }
        }
        canvasWindow = nil
        spareCanvasWindow = CanvasWindowReuse.keepsWindow(steps) ? window : nil
        // Per window: the next one starts windowed, with no limits saved from this one's full screen.
        inFullScreenTransition = false
        windowedLimits = nil
    }

    /// The session window, made ahead of the first connect.
    private func prewarmCanvasWindow() {
        guard canvasWindow == nil, spareCanvasWindow == nil else { return }
        spareCanvasWindow = Self.makeCanvasWindow()
    }

    /// A new session window, deferred: the window server's side of it waits until it is first shown.
    private static func makeCanvasWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it; avoid AppKit double-release on close
        return window
    }

    /// The session window for a new session, `size` in content points: the
    /// kept one if there is one, else a new one. Either way it starts as a
    /// fresh window would (`CanvasWindowReuse.Limits.fresh`), with nothing of
    /// the last session's aspect lock, limits or titles.
    private func takeCanvasWindow(contentSize size: NSSize) -> NSWindow {
        let window = spareCanvasWindow ?? Self.makeCanvasWindow()
        spareCanvasWindow = nil
        let fresh = CanvasWindowReuse.Limits.fresh
        window.resizeIncrements = fresh.resizeIncrements // clears an aspect lock
        window.contentResizeIncrements = fresh.resizeIncrements
        window.contentMinSize = fresh.contentMinSize
        window.contentMaxSize = fresh.contentMaxSize
        window.title = ""
        window.subtitle = ""
        window.setContentSize(size)
        return window
    }

    // MARK: - Agents (Settings › Agents)

    /// The driver agents reach through the socket (swapped per dial).
    private final class AgentTarget: @unchecked Sendable {
        private let lock = NSLock()
        private var current: AgentDriver?
        var driver: AgentDriver? { lock.withLock { current } }
        func set(_ driver: AgentDriver?) { lock.withLock { current = driver } }
    }

    /// Serve `viewer.sock` while agents are allowed, pointed at the current
    /// session's driver (none between sessions).
    private func updateAgentSharing() {
        let allowed = settings.allowAgents
        if let controller {
            if allowed, controller.agentDriver == nil {
                agentActiveChanged(false) // a new session starts with no agent driving
                let driver = AgentDriver(session: controller.session, label: "agent")
                let host = sessionName
                driver.statusExtras = { ["host": host, "via": "Glass Act Viewer"] }
                driver.onActiveChanged = { [weak self] active in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.agentActiveChanged(active) } }
                }
                controller.agentDriver = driver
            } else if !allowed, let driver = controller.agentDriver {
                driver.endAgentSession()
                controller.agentDriver = nil
            }
        }
        agentTarget.set(allowed ? controller?.agentDriver : nil)
        if !allowed || controller == nil { agentActiveChanged(false) }
        if allowed, agentServer == nil {
            let target = agentTarget
            let server = AgentSocketServer(path: AgentPaths.viewerSocket) { op, args in
                guard let driver = target.driver else {
                    if op == "status" { return ["connected": false, "via": "Glass Act Viewer", "error": "Glass Act Viewer isn't connected to a host"] }
                    throw AgentDriver.Failure("Glass Act Viewer isn't connected to a host")
                }
                return try driver.perform(op, args)
            }
            do {
                try server.start()
                agentServer = server
                note("agents can use this session (\(AgentPaths.viewerSocket.path))")
            } catch {
                note("agents: \(error)")
            }
            // CLI agents connect per command: an agent quiet for 30 s is done.
            agentIdleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.agentActive, let driver = self.agentTarget.driver,
                          driver.idleUS > 30_000_000 else { return }
                    driver.endAgentSession()
                }
            }
        } else if !allowed, let server = agentServer {
            server.stop()
            agentServer = nil
            agentIdleTimer?.invalidate()
            agentIdleTimer = nil
        }
    }

    /// What the host's HOST_NOTICE asks this window to show (nil: nothing).
    private var canvasNotice: CanvasNotice?

    private func syncSingleWindowControllerFlag() {
        controller?.singleWindow = singleWindowFlow.sharingSingleWindow || singleWindowFlow.awaitingUnlockForPicker
    }

    private func applyCanvasBanner(_ banner: SingleWindowFlow.CanvasBanner?) {
        switch banner {
        case .sessionOffScreen?:
            canvasNotice = CanvasNotice(
                text: "This Mac switched to another user, so its screen can't be shared right now. "
                    + "Switch back at the Mac, or use Screen Sharing to reach its login window.",
                placement: .center)
        case .unlockToChooseWindow?:
            canvasNotice = CanvasNotice(
                text: "This Mac is locked — unlock it to choose a window.",
                placement: .topBanner)
        case nil:
            canvasNotice = nil
        }
        (canvasWindow?.contentView as? CanvasView)?.showNotice(canvasNotice)
    }

    private func applySingleWindowActions(_ actions: [SingleWindowFlow.Action]) {
        syncSingleWindowControllerFlag()
        for action in actions {
            switch action {
            case let .updateBanner(banner):
                applyCanvasBanner(banner)
            case .closeWindowPicker:
                windowPicker?.close()
                windowPicker = nil
            case let .requestWindowList(closeTemporaryCanvas):
                stopPictureWait()
                if closeTemporaryCanvas {
                    teardownCanvasWindow(showConnect: true)
                    controller?.windowVisibilityChanged(visible: true)
                    showConnectWindow()
                }
                note("loading window list…")
                model.phase = .choosingWindow
                controller?.requestWindowList()
            case let .presentFullDisplay(closeExistingCanvas):
                if closeExistingCanvas {
                    stopPictureWait()
                    teardownCanvasWindow(showConnect: true)
                    controller?.windowVisibilityChanged(visible: true)
                    showConnectWindow()
                }
                presentOnFirstPicture(sharedWindow: false)
            case .presentPickedWindow:
                presentOnFirstPicture(sharedWindow: true)
            }
        }
    }

    private func hostNoticeChanged(_ code: UInt8) {
        let previous = singleWindowFlow.hostNotice
        switch code {
        case HostNotice.sessionOffScreen:
            if previous != code { note("the host's session went off the screen (another user)") }
        case HostNotice.screenLocked:
            if previous != code { note("the host's screen is locked") }
        case HostNotice.none:
            if previous == HostNotice.sessionOffScreen {
                note("the host's session is back on the screen")
            } else if previous == HostNotice.screenLocked {
                note("the host's screen unlocked")
            }
        default:
            return // a newer host's notice this viewer doesn't know
        }
        let actions = singleWindowFlow.receivedHostNotice(code, canvasOpen: canvasWindow != nil)
        applySingleWindowActions(actions)
    }

    private func agentActiveChanged(_ active: Bool) {
        guard agentActive != active else { return }
        agentActive = active
        note(active ? "an agent is using this session" : "the agent stopped")
        if let window = canvasWindow {
            let current = window.subtitle
            window.subtitle = active ? "Agent active · " + current : current.replacingOccurrences(of: "Agent active · ", with: "")
        }
    }

    /// Connection › Stop Agent: end the agent's turn and drop its connections.
    @objc private func stopAgent() {
        agentTarget.driver?.endAgentSession()
        agentServer?.stop()
        agentServer = nil
        agentIdleTimer?.invalidate()
        agentIdleTimer = nil
        agentActiveChanged(false)
        updateAgentSharing()
    }

    /// Quit closes the session cleanly (the host otherwise waits out its
    /// liveness timeout before accepting the next viewer), saying why: the
    /// wait (normally one round trip) lets the goodbye out before exit.
    func applicationWillTerminate(_ notification: Notification) {
        saveWindowSizeOnTeardown()
        controller?.agentDriver?.endAgentSession()
        agentServer?.stop()
        controller?.stop(bye: ViewerBye.quit)
        controller?.waitUntilClosed(timeout: 1)
        SessionLog.shared.write("quit")
        SessionLog.shared.flush() // the session_end summary must reach disk
    }

    private func openCanvasWindow(grid: TileGrid, sharedWindow: Bool = false) {
        guard let controller else { return }
        teardownCanvasWindow() // never stack a second window's timers/observers
        reconnect.sessionEstablished() // a configured session resets the retry budget
        print("glassact-viewer: HELLO applied — canvas \(grid.width)×\(grid.height), presenting"
              + (sharedWindow ? " (single window)" : ""))
        let screen = NSScreen.main ?? connectWindow?.screen ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2
        let natural = NSSize(width: CGFloat(grid.width) / scale, height: CGFloat(grid.height) / scale)
        // Native mode and the canvas doesn't fit this screen at 1:1 → pan
        // viewport (1:1, edge-scroll). Otherwise fit-scale the whole canvas:
        // only Native promises every pixel at full size, and any other mode's
        // picture that turns out a little too big (the menu bar and Dock
        // aren't part of a display mode) should shrink, not scroll.
        let visible = screen?.visibleFrame.size ?? natural
        let screenMax = screen.map(Self.largestWindowContentSize(on:))
        // Windowed mode always fit-scales into the viewer's screen — never pan
        // (pan is for a full display that exceeds the screen at 1:1). We also
        // ask the host to shrink the real window to fit (see maybeRequestHostFit),
        // so the fit-scale is transient and it settles crisp at native pixels.
        // A temporary full-display Lock Screen while waiting to pick a window
        // also fit-scales cleanly (no pan viewport, no virtual-display resize).
        let temporaryLockDisplay = !sharedWindow && singleWindowFlow.userChoseSingleWindow
        var panMode = !temporaryLockDisplay && model.resolution == .native
            && (natural.width > visible.width || natural.height > visible.height)
        // Virtual Display: the canvas IS the window's size (1:1), never a
        // pan viewport; the window's size drives the host display's.
        virtualMode = !sharedWindow && !temporaryLockDisplay
            && model.resolution.rawValue + 1 == Int(GeometryMode.virtualDisplay)
            && controller.hostSupportsVirtualDisplay()
        lastVirtualRequest = virtualMode ? (Int(natural.width.rounded()), Int(natural.height.rounded())) : nil
        if sharedWindow || virtualMode || temporaryLockDisplay { panMode = false }
        canvasPanMode = panMode
        let sessionMode: SessionWindowMode? = (!sharedWindow && !temporaryLockDisplay)
            ? SessionWindowMode(geometryMode: UInt8(model.resolution.rawValue + 1))
            : nil
        let remembered: CGSize? = sessionMode.flatMap { mode in
            let saved = windowSizes.size(fingerprint: activeHostFingerprint,
                                         addressKey: activeAddressKey,
                                         mode: mode)
            if saved != nil {
                windowSizes.promote(fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
            }
            return saved
        }
        let size = SessionWindowSizing.initialContentSize(
            natural: natural,
            visibleFrameSize: screen?.visibleFrame.size,
            screenMax: screenMax,
            mode: sessionMode,
            virtualMode: virtualMode,
            panMode: panMode,
            remembered: remembered,
            handshakeAppliedRemembered: handshakeUsedRememberedSize
        )
        SessionLog.shared.write("presenting",
                                "canvas=\(grid.width)x\(grid.height) single_window=\(sharedWindow ? 1 : 0)"
                                    + " window=\(Int(size.width))x\(Int(size.height)) remembered=\(remembered != nil ? 1 : 0)")
        let window = takeCanvasWindow(contentSize: size)
        // Set for every session: a kept window has the last session's role.
        switch CanvasWindowReuse.fullScreenRole(sharedWindow: sharedWindow) {
        case .primary:
            window.collectionBehavior.remove(.fullScreenNone)
            window.collectionBehavior.insert(.fullScreenPrimary)
        case .none:
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.insert(.fullScreenNone)
        }
        if sharedWindow {
            // Present the remote window as a native-feeling local window: its
            // own title, and the traffic-light buttons drive the host window
            // (green → host fullscreen, red → end session, yellow → local
            // minimize + auto-pause). We deliberately do NOT make the viewer
            // window itself fullscreen/zoom — a local window-transform
            // animation over the live present layer crashes AppKit's animation
            // machinery. The host fullscreens; our window fit-scales the result.
            window.title = selectedWindowTitle.isEmpty ? "Shared Window" : selectedWindowTitle
            window.subtitle = sessionName
            window.delegate = self
        } else {
            window.title = sessionName
            window.subtitle = Self.sizeSubtitle(grid, panMode: panMode)
            // Full screen takes over the whole screen (aspect-fit on black;
            // edge to edge with Virtual Display). Pushing the pointer to the
            // very top reveals the menu bar and window controls as usual
            // (`CanvasWindowReuse.FullScreenRole.primary`, above).
            window.delegate = self
        }
        if sharedWindow {
            // Free resize: dragging the frame fit-scales locally, and the
            // committed size drives a host window resize (windowDidEndLiveResize
            // → WINDOW_CONTROL resize) so the host re-captures at native pixels.
            // No aspect/max lock — the host is authoritative over the real size.
            window.contentMinSize = NSSize(width: 160, height: 120)
        } else if virtualMode {
            // Free resize: the committed size becomes the host display's.
            window.contentMinSize = NSSize(width: 320, height: 200)
        } else if panMode {
            window.contentMaxSize = NSSize(width: natural.width, height: natural.height)
        } else {
            // Locked to the picture's shape, any size: a window bigger than
            // the picture upscales it (Scale Down then re-fits the host's
            // picture to the window, `scheduleScaleRefit`).
            window.contentAspectRatio = natural
        }
        window.center()
        let canvas = CanvasView(controller: controller, grid: grid, panMode: panMode, cursorMetadata: cursorMetadata)
        canvas.onSyntheticText = { [weak self] text in
            self?.extensions.contains(where: { $0.sendSyntheticText(text) }) ?? false
        }
        canvas.frame = NSRect(origin: .zero, size: size)
        canvas.autoresizingMask = [.width, .height]
        if !sharedWindow && !temporaryLockDisplay {
            canvas.onSizeSettled = { [weak self] settledSize in
                self?.handleCanvasSizeSettled(settledSize)
            }
        }
        activeWindowMode = sessionMode
        windowSizeEditedByUser = false
        openedCanvasSize = size
        isProgrammaticResize = true
        window.contentView = canvas // the window is ordered out: no transform animation to upset
        canvas.showNotice(canvasNotice)
        canvas.showStatus(sessionStatus)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas) // keyboard/mouse capture
        window.acceptsMouseMovedEvents = true
        canvas.startPresenting()
        if startFullScreen, !window.styleMask.contains(.fullScreen),
           window.collectionBehavior.contains(.fullScreenPrimary) {
            DispatchQueue.main.async { [weak window] in window?.toggleFullScreen(nil) }
        }
        canvasWindow = window
        openedCanvasSize = canvas.bounds.size
        isProgrammaticResize = false
        if !handshakeUsedRememberedSize, remembered != nil {
            if virtualMode {
                let target = (Int(size.width.rounded()), Int(size.height.rounded()))
                if lastVirtualRequest.map({ $0 != target }) ?? true {
                    scheduleVirtualDisplayResize()
                }
            } else if !virtualMode && !panMode && model.resolution == .scaleToFit {
                scheduleScaleRefit()
            }
        }
        displaysMenu.attach(to: window)
        displaysMenu.update(controller.displayPicker)
        // The connect window goes as it stays, still: no animating its status
        // into the session's as the first picture's frame is flipped.
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) {
            model.phase = .inSession
            model.noteConnected()
        }
        // Content pauses while the window can't be seen (minimized, hidden,
        // fully covered).
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window,
            queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let window else { return }
                self?.controller?.windowVisibilityChanged(
                    visible: window.occlusionState.contains(.visible))
            }
        }
        // At once, with no fade: the connect window's animation work lands
        // on the session window's first frames otherwise.
        if let connect = connectWindow {
            let behavior = connect.animationBehavior
            connect.animationBehavior = .none
            connect.orderOut(nil)
            connect.animationBehavior = behavior
        }
        // Live subtitle: bandwidth (+ codec) for every session; g2g appended
        // on full-display sessions. The title stays the host's (or the shared
        // window's) name.
        shownGrid = grid
        // Common modes: the subtitle keeps up while a menu is open.
        let titleTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSubtitle(grid: self?.shownGrid ?? grid, sharedWindow: sharedWindow) }
        }
        RunLoop.main.add(titleTimer, forMode: .common)
        self.titleTimer = titleTimer
    }

    /// The picture's size, and the host display's beside it where they differ (HOST_DISPLAY: Scale
    /// Down, a halved capture): "5120 × 2880 shown at 2896 × 1628".
    private static func sizeText(_ grid: TileGrid, hostDisplay: (width: Int, height: Int)?) -> String {
        guard let d = hostDisplay, d.width != grid.width || d.height != grid.height else { return "\(grid.width) × \(grid.height)" }
        return "\(d.width) × \(d.height) shown at \(grid.width) × \(grid.height)"
    }

    private static func sizeSubtitle(_ grid: TileGrid, panMode: Bool) -> String {
        "\(grid.width) × \(grid.height)" + (panMode ? " · move to an edge to pan" : "")
    }

    private func refreshSubtitle(grid: TileGrid, sharedWindow: Bool) {
        guard let window = canvasWindow else { return }
        let base = (agentActive ? "Agent active · " : "") + (sharedWindow ? sessionName : Self.sizeText(grid, hostDisplay: controller?.hostDisplaySize))
        let g2g = sharedWindow ? nil : controller?.glassToGlassMedianMS().map { String(format: "%.0f ms latency", $0) }
        controller?.bandwidthSummary { [weak window] bw in
            window?.subtitle = ([base] + [bw, g2g].compactMap { $0 }).joined(separator: " · ")
        }
    }

    // MARK: - Window-chrome control (single-window sessions)

    /// Green → drive the HOST window fullscreen and REFUSE the local zoom
    /// (return false). The host reconfigures in-session and re-HELLOs at
    /// fullscreen dims, which fit-scale crisp into our window — no local
    /// window-transform animation (that path crashes AppKit).
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        guard window == canvasWindow, selectedWindowID != 0 else { return true }
        controller?.windowControl(action: WindowAction.fullscreen)
        note("full-screen requested on host…")
        return false
    }

    // MARK: - Full screen (full-display sessions)

    /// The full-screen transition animates the window; presenting into it
    /// mid-animation crashes AppKit (see windowShouldZoom), so presents
    /// pause across the transition. The windowed size limits (≤ 1:1, canvas
    /// aspect) are lifted while full screen — the canvas aspect-fits on
    /// black.
    private var windowedLimits: (max: NSSize, aspect: NSSize)?

    /// Full screen means "I'm using the other Mac": a pointer sweep into a
    /// corner is aimed at the remote screen, so this Mac's hot corners stay
    /// quiet (macOS 27; full screen's auto-hidden Dock satisfies its
    /// precondition).
    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = [])
        -> NSApplication.PresentationOptions {
        guard window == canvasWindow else { return proposedOptions }
        var options = proposedOptions
        // Hot corners stay live in full screen before macOS 27, which has no option for them.
        if #available(macOS 27, *) { options.formUnion(.disableScreenCornerInteractions) }
        // AppKit raises on hideDock + autoHideDock together; add one only if neither is set.
        if options.isDisjoint(with: [.hideDock, .autoHideDock]) { options.insert(.autoHideDock) }
        return options
    }

    /// Zoom (the green button's option-click, a title-bar double-click)
    /// fills the screen, which can ignore the aspect lock: keep it.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        guard window == canvasWindow, window.contentAspectRatio.width > 0,
              !virtualMode, !canvasPanMode, !singleWindowMode else { return newFrame }
        let room = window.contentRect(forFrameRect: newFrame).size
        let content = Self.aspectFitSize(window.contentAspectRatio, within: NSSize(
            width: min(room.width, window.contentMaxSize.width), height: min(room.height, window.contentMaxSize.height)))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: newFrame.midX - frame.width / 2, y: newFrame.maxY - frame.height)
        return frame
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        inFullScreenTransition = true
        (window.contentView as? CanvasView)?.stopPresenting()
        windowedLimits = (window.contentMaxSize, window.contentAspectRatio)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        window.resizeIncrements = NSSize(width: 1, height: 1) // clears the aspect lock
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        inFullScreenTransition = false
        (window.contentView as? CanvasView)?.startPresenting()
        SessionLog.shared.write("full_screen", "on=1 size=\(Int(window.frame.width))x\(Int(window.frame.height))")
        scheduleVirtualDisplayResize()
        reshapeHostForFullScreen(window)
        // Scale Down re-fits to the full-screen window (unless the host took the screen's shape)
        if model.resolution == .scaleToFit, !fullScreenReshaped { scheduleScaleRefit() }
    }

    /// Full screen with a picture of another shape: ask the host to take
    /// this screen's shape, so it fills the screen edge to edge. A virtual
    /// display of the screen's size when the host can make one, else Client
    /// Resolution. Not Native ("every pixel at full size"), Fit to Window
    /// (it already follows the window) or a single shared window.
    private func reshapeHostForFullScreen(_ window: NSWindow) {
        guard settings.fullScreenReshapesHost, !virtualMode, !singleWindowMode,
              !singleWindowFlow.userChoseSingleWindow, !canvasPanMode,
              model.resolution != .native, let controller, let screen = window.screen,
              let grid = controller.configuredGrid() else { return }
        let screenSize = screen.frame.size
        let pictureAspect = CGFloat(grid.width) / CGFloat(grid.height)
        let screenAspect = screenSize.width / screenSize.height
        guard abs(pictureAspect / screenAspect - 1) > 0.005 else { return } // already its shape
        let mode = controller.hostSupportsVirtualDisplay() ? GeometryMode.virtualDisplay : GeometryMode.clientResolution
        let scale = Int(screen.backingScaleFactor)
        fullScreenReshaped = true
        SessionLog.shared.write("full_screen_reshape", "on=1 mode=\(mode) size=\(Int(screenSize.width))x\(Int(screenSize.height))")
        controller.requestResize(mode: mode, widthPoints: Int(screenSize.width),
                                 heightPoints: Int(screenSize.height), scale: scale)
    }

    /// Leaving full screen after a reshape: ask for the session's own
    /// geometry again; the window re-fits to it when it arrives.
    private func restoreHostShapeAfterFullScreen() {
        guard fullScreenReshaped else { return }
        fullScreenReshaped = false
        guard let controller, let g = requestedGeometry else { return }
        SessionLog.shared.write("full_screen_reshape", "on=0 mode=\(g.mode) size=\(g.w)x\(g.h)")
        controller.requestResize(mode: g.mode, widthPoints: g.w, heightPoints: g.h, scale: g.scale)
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        inFullScreenTransition = true
        (window.contentView as? CanvasView)?.stopPresenting()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        if let limits = windowedLimits {
            window.contentMaxSize = limits.max
            if limits.aspect.width > 0 { window.contentAspectRatio = limits.aspect }
            windowedLimits = nil
        }
        inFullScreenTransition = false
        (window.contentView as? CanvasView)?.startPresenting()
        SessionLog.shared.write("full_screen", "on=0")
        scheduleVirtualDisplayResize()
        // (after a reshape, its restore asks for the session's own geometry; else Scale Down re-fits
        // to the window it's back in)
        let reshaped = fullScreenReshaped
        restoreHostShapeAfterFullScreen()
        if model.resolution == .scaleToFit, !reshaped { scheduleScaleRefit() }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard window == canvasWindow else { return }
        inFullScreenTransition = false
        (window.contentView as? CanvasView)?.startPresenting()
    }

    // MARK: - Virtual Display follows the window

    /// The session uses a host virtual display sized to this window.
    private var virtualMode = false
    /// The session window is a 1:1 pan viewport (Native on a smaller screen).
    private var canvasPanMode = false
    /// The geometry this session asked for at connect, to ask for again
    /// when a full-screen reshape ends.
    private var requestedGeometry: (mode: UInt8, w: Int, h: Int, scale: Int)?
    /// The host took this screen's shape for full screen
    /// (`ViewerSettings.fullScreenReshapesHost`).
    private var fullScreenReshaped = false
    private var scaleRefitWork: DispatchWorkItem?
    /// The last size (points) asked of the host.
    private var lastVirtualRequest: (Int, Int)?
    private var virtualResizeWork: DispatchWorkItem?
    private var inFullScreenTransition = false
    /// The display mode of the open session window whose size should be remembered
    /// (nil for single-window sessions and the temporary Lock Screen before picking).
    private var activeWindowMode: SessionWindowMode?
    /// True once a non-programmatic resize settled on the current session window, so moving
    /// to a smaller display (clamped on open) doesn't overwrite a larger saved size on close.
    private var windowSizeEditedByUser = false
    /// Guards programmatic frame changes (initial open, aspect refit on display switch) so
    /// they don't look like manual user resizes.
    private var isProgrammaticResize = false
    /// True when `connect()` already applied a remembered size to `setRequestedGeometry`.
    private var handshakeUsedRememberedSize = false
    /// Initial content size of the open canvas window (points), to ignore zero-delta live-resize ends.
    private var openedCanvasSize: CGSize?

    private var activeHostFingerprint: String? {
        controller?.observedHostFingerprint ?? (dialPin.isEmpty ? nil : dialPin)
    }

    private var activeAddressKey: String? {
        guard !dialHost.isEmpty, dialPort > 0 else { return nil }
        return KnownHosts.key(host: dialHost, port: dialPort)
    }

    private func forgetRememberedWindowSizes(addressKey: String, fingerprint: String) {
        let stillKnown = knownHosts.all.contains { $0.fingerprint == fingerprint }
        windowSizes.forget(fingerprint: stillKnown ? nil : fingerprint, addressKey: addressKey)
    }

    private func canSaveCanvasWindowSize(_ window: NSWindow) -> Bool {
        activeWindowMode != nil
            && !singleWindowMode
            && !singleWindowFlow.userChoseSingleWindow
            && !inFullScreenTransition
            && !window.styleMask.contains(.fullScreen)
            && !window.isMiniaturized
    }

    private func handleCanvasSizeSettled(_ size: CGSize) {
        if virtualMode {
            scheduleVirtualDisplayResize()
        } else if !singleWindowMode, !singleWindowFlow.userChoseSingleWindow, !canvasPanMode,
                  model.resolution == .scaleToFit {
            scheduleScaleRefit()
        }
        guard !isProgrammaticResize else { return }
        recordWindowSizeIfEligible(size)
    }

    private func recordWindowSizeIfEligible(_ size: CGSize) {
        guard let window = canvasWindow, canSaveCanvasWindowSize(window),
              let mode = activeWindowMode else { return }
        if !windowSizeEditedByUser, let opened = openedCanvasSize,
           Int(size.width.rounded()) == Int(opened.width.rounded()),
           Int(size.height.rounded()) == Int(opened.height.rounded()) {
            return
        }
        windowSizeEditedByUser = true
        windowSizes.save(size, fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
    }

    private func saveWindowSizeOnTeardown() {
        guard let window = canvasWindow,
              windowSizeEditedByUser || window.inLiveResize,
              canSaveCanvasWindowSize(window),
              let mode = activeWindowMode,
              let size = window.contentView?.bounds.size
        else { return }
        windowSizes.save(size, fingerprint: activeHostFingerprint, addressKey: activeAddressKey, mode: mode)
    }

    /// Once the window's size has settled (end of a drag, full screen in or
    /// out), ask the host for a virtual display that size. Until it arrives
    /// the old picture fit-scales; then it's 1:1 again.
    private func scheduleVirtualDisplayResize() {
        guard virtualMode else { return }
        virtualResizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.requestVirtualDisplaySize() }
        }
        virtualResizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Scale Down follows the window: once a resize settles, ask the host to
    /// re-fit its picture to the window, so a bigger window gets more host
    /// pixels instead of an upscaled picture (never past the host display's
    /// own resolution). Not during a full-screen reshape, which asks for the
    /// screen's shape itself.
    private func scheduleScaleRefit() {
        scaleRefitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.requestScaleRefit() }
        }
        scaleRefitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func requestScaleRefit() {
        guard model.resolution == .scaleToFit, !fullScreenReshaped, !inFullScreenTransition,
              let window = canvasWindow, let size = window.contentView?.bounds.size,
              let screen = window.screen, let controller else { return }
        // Only when it matters (`ScaleRefit`): the window outgrew the picture
        // (it would upscale) or is clearly smaller, either way. A small
        // difference, like the window's first layout, isn't worth a capture
        // rebuild.
        guard let grid = controller.configuredGrid() else { return }
        let px = (width: Double(size.width * screen.backingScaleFactor), height: Double(size.height * screen.backingScaleFactor))
        guard ScaleRefit.shouldRefit(window: px, picture: (grid.width, grid.height)) else { return }
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let scale = Int(screen.backingScaleFactor)
        if let g = requestedGeometry, g.mode == GeometryMode.scale, g.w == w, g.h == h, g.scale == scale { return }
        requestedGeometry = (GeometryMode.scale, w, h, scale)
        SessionLog.shared.write("scale_refit", "size=\(w)x\(h) scale=\(scale)")
        controller.requestResize(mode: GeometryMode.scale, widthPoints: w, heightPoints: h, scale: scale)
    }

    private func requestVirtualDisplaySize() {
        guard virtualMode, !inFullScreenTransition, let window = canvasWindow,
              let size = window.contentView?.bounds.size, let screen = window.screen else { return }
        let w = Int(size.width.rounded()), h = Int(size.height.rounded())
        let fullScreen = window.styleMask.contains(.fullScreen)
        if let last = lastVirtualRequest, last == (w, h) { return }
        lastVirtualRequest = (w, h)
        let scale = Int(screen.backingScaleFactor)
        let f = window.frame, v = screen.visibleFrame
        SessionLog.shared.write("virtual_resize", "size=\(w)x\(h) scale=\(scale) full_screen=\(fullScreen ? 1 : 0)"
            + " window=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))"
            + " visible=\(Int(v.minX)),\(Int(v.minY)),\(Int(v.width))x\(Int(v.height))")
        controller?.requestResize(mode: GeometryMode.virtualDisplay, widthPoints: w, heightPoints: h, scale: scale)
    }

    /// Like Client Resolution's window: the largest session window that
    /// fits this screen's usable area under its title bar (a small margin
    /// all round, as the Client Resolution window has).
    static func largestWindowContentSize(on screen: NSScreen) -> NSSize {
        let vis = screen.visibleFrame
        let frame = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                       styleMask: [.titled, .closable, .miniaturizable, .resizable])
        let chromeH = frame.height - 100
        return NSSize(width: (vis.width - 20).rounded(.down), height: (vis.height - chromeH - 20).rounded(.down))
    }

    /// The session window closed on its own (its close button in full
    /// screen, `windowShouldClose`): the session ends and the connect window
    /// returns (whose own close quits the app).
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        canvasWindowClosing = true
        endSessionForClosedCanvas()
        canvasWindowClosing = false
    }

    /// Red → end the session and return to the connect window; a shared
    /// window's session first tells the host to stop single-window capture
    /// (revert to display). Windowed, the session window doesn't close: it
    /// is ordered out, kept for the next session (`CanvasWindowReuse`), after
    /// the connect window is shown, so the app never finds itself without a
    /// window. In full screen (or its transition) it closes as usual.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        switch CanvasWindowReuse.closeAction(isCanvas: sender == canvasWindow,
                                             fullScreen: sender.styleMask.contains(.fullScreen),
                                             inTransition: inFullScreenTransition,
                                             sharedWindowID: selectedWindowID) {
        case .close:
            return true
        case let .closeAndEndSession(endHostWindow):
            if endHostWindow { controller?.windowControl(action: WindowAction.endSession) }
            return true // `windowWillClose` ends the session
        case let .keepForNextSession(endHostWindow):
            if endHostWindow { controller?.windowControl(action: WindowAction.endSession) }
            endSessionForClosedCanvas()
            return false
        }
    }

    /// The person closed the session window: the session ends.
    private func endSessionForClosedCanvas() {
        if controller != nil {
            disconnect()
        } else {
            teardownCanvasWindow(showConnect: true)
        }
    }

    /// Resize-drag ended → commit the host window to the new size (points).
    /// During the drag the canvas just fit-scales locally (instant); on release
    /// the host re-captures at native pixels and re-HELLOs, and the content
    /// snaps crisp — one round-trip per drag, not per mouse-move.
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == canvasWindow else { return }
        if selectedWindowID != 0 {
            let size = window.contentView?.frame.size ?? window.frame.size
            controller?.windowControl(action: WindowAction.resize,
                                      width: Int(size.width.rounded()),
                                      height: Int(size.height.rounded()))
            return
        }
        if let size = window.contentView?.bounds.size,
           windowSizeEditedByUser || size != openedCanvasSize {
            recordWindowSizeIfEligible(size)
        }
    }
}

// MARK: - Extensions (ViewerExtensionPoint.swift, DESIGN §15)

extension ViewerAppDelegate: ViewerAppControls {
    var nearbyHosts: [NearbyHost] { model.nearby.hosts }

    var isAwaitingApproval: Bool { model.phase.approvalCode != nil }

    func moveDial(host: String, port: UInt16) -> Bool {
        guard let dial = extensionDial, controller?.observedHostFingerprint == nil else { return false }
        switch model.phase {
        case .connecting, .reconnecting: break
        default: return false
        }
        extensionDial = (host, port, dial.fingerprint, dial.name)
        model.host = host
        model.port = String(port)
        return true
    }

    func showSessionStatus(_ text: String?) {
        sessionStatus = text
        (canvasWindow?.contentView as? CanvasView)?.showStatus(text)
    }

    func connect(host: String, port: UInt16, fingerprint: String, name: String) {
        guard controller == nil, model.phase == .idle else { return }
        dialFromCommandLine = false
        extensionDial = (host, port, fingerprint, name)
        model.host = host
        model.port = String(port)
        // Pinned to its own key: a Host key typed for another Mac isn't kept
        // (nor saved) with this address.
        model.hostKey = ""
        connect()
    }
}
