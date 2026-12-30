import AppKit
import GlassActCore
import GlassActSession
import GlassActTransport
import Security
import SwiftUI

// Extension seams for a fork's Viewer app (DESIGN §15). A fork compiles these
// app sources unchanged and supplies `makeViewerExtensions()` in a file of its
// own instead of `ViewerExtensions+Default.swift`; upstream's project compiles
// the default, which returns none, so every seam below is a no-op there.

// A fork's command line: `handleViewerCLI(CommandLine.arguments)`, defined
// beside `makeViewerExtensions()`, is the very first thing
// `ViewerAppDelegate.main` runs, before the build line is printed and before
// `NSApplication` exists, so a command that prints machine-readable output
// (`--json`) owns stdout. An exit code ends the process with it (the app never
// starts); nil, the Viewer launches as usual. Upstream's default returns nil.

/// Viewer app hooks. Main thread.
@MainActor
protocol ViewerExtension: AnyObject {
    /// Once, at the end of `applicationDidFinishLaunching`, after the connect
    /// window and the menus were built.
    func viewerDidLaunch(_ app: any ViewerAppControls)
    /// A section of the connect window, below Nearby. Built once, with the
    /// window: it keeps itself current.
    func connectSection() -> AnyView?
    /// Rows at the end of Settings › Picture. Built with the Settings window.
    func settingsPictureSection() -> AnyView?
    /// Items at the end of the View menu. Built once, at launch.
    func viewMenuItems() -> [NSMenuItem]
    /// Items in the Help menu, right after Send Logs to Host. Built once, at
    /// launch.
    func helpMenuItems() -> [NSMenuItem]
    /// The connect window's Connect, for the address typed there (or picked
    /// from Nearby), before the Viewer dials it. True takes it over (say, to
    /// race a saved Mac's addresses for it): the extension then calls
    /// `request.finish()` and, when that's true, dials through
    /// `ViewerAppControls.connect(host:port:fingerprint:name:)` (or not at
    /// all), or calls `request.dialAsTyped()`, the Viewer's own dial of what
    /// was typed. Until then the window shows it connecting, with Cancel; a
    /// newer Connect or Cancel makes both refuse. The first extension to
    /// return true wins; false, the Viewer dials what was typed. Not asked
    /// for a redial or `--connect`.
    func connectTyped(_ request: ViewerTypedConnect) -> Bool
    /// The connect window's Connect was pressed (before what was typed is
    /// checked, so a port to fix counts too) or its Cancel: a probe the
    /// extension still runs for an earlier Connect of its own (say, a saved
    /// Mac's row) must dial nothing.
    func connectsSuperseded()
    /// No redial comes for the lost or failed dial, whose `sessionDidEnd` came
    /// already: the user gave up between two, the attempts ran out, or the
    /// host asks for a sign-in first. A path the extension was finding for
    /// them isn't needed.
    func redialsEnded()
    /// What the next dial, to `host:port`, decodes and offers, given what the
    /// Viewer would. Before that dial's `sessionWillStart`.
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders
    /// The controller for a dial (e.g. `ViewerController(path:…)` over a
    /// path the extension connected, DESIGN §6.10), or nil for the Viewer's
    /// own `ViewerController(host:…)`. The first extension to return one
    /// wins; the Viewer wires and starts it like its own.
    func makeController(for target: ViewerDialTarget) -> ViewerController?
    /// A dial's controller, before `start`: attach engine and session hooks
    /// here (`controller.engine` is confined to `controller.queue`).
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16)
    /// That dial's controller was stopped: the session ended, or it failed
    /// (a redial starts over with `sessionWillStart`).
    func sessionDidEnd()
    /// Forget Saved Key, in the key-changed alert: `host:port` presented
    /// another key than `fingerprint`, the key its dial pinned, and the
    /// Viewer has forgotten its own pin for that address. The extension
    /// forgets what it keeps under that key (a saved Mac's record, its other
    /// addresses' pins), so its next dial doesn't pin the old key again.
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String)
    /// Synthetic Unicode text extracted from a `keyCode == 0` keyboard event
    /// (e.g. `CGEventKeyboardSetUnicodeString`): true when the extension handled it
    /// (so `CanvasView` suppresses the `keyCode 0` down/up pair instead of forwarding `'a'`).
    func sendSyntheticText(_ text: String) -> Bool
}

extension ViewerExtension {
    func viewerDidLaunch(_ app: any ViewerAppControls) {}
    func connectSection() -> AnyView? { nil }
    func settingsPictureSection() -> AnyView? { nil }
    func viewMenuItems() -> [NSMenuItem] { [] }
    func helpMenuItems() -> [NSMenuItem] { [] }
    func connectTyped(_ request: ViewerTypedConnect) -> Bool { false }
    func connectsSuperseded() {}
    func redialsEnded() {}
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        decoders
    }
    func makeController(for target: ViewerDialTarget) -> ViewerController? { nil }
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {}
    func sessionDidEnd() {}
    func hostKeyForgotten(host: String, port: UInt16, fingerprint: String) {}
    func sendSyntheticText(_ text: String) -> Bool { false }
}

/// The connect window's Connect (`ViewerExtension.connectTyped`): what was
/// typed when Connect was pressed (a later edit doesn't change it), the port
/// checked. Its closures are this Connect's own (`TypedConnectAttempts`): a
/// newer Connect, Cancel or the session's end makes them refuse.
struct ViewerTypedConnect {
    var host: String
    var port: UInt16
    /// The host key typed under Advanced ("" = none).
    var typedKey: String
    /// The extension's work for this Connect is over: true while it's still
    /// the latest Connect (the window is ready again, for the extension's own
    /// `ViewerAppControls.connect` next, or nothing); false once a newer
    /// Connect or Cancel superseded it, and nothing may be dialed for it.
    /// True once only. Main thread.
    var finish: @MainActor () -> Bool
    /// `finish`, then the Viewer's own dial of `host:port` with `typedKey`,
    /// as it would have made it when Connect was pressed (that key, else the
    /// key remembered for the address, else trust on first use): true when
    /// it dialed. Main thread; does nothing (false) once superseded or while
    /// a connection is in progress.
    var dialAsTyped: @MainActor () -> Bool
}

/// A dial the Viewer is about to make: what its own
/// `ViewerController(host:…)` would be made with.
struct ViewerDialTarget {
    var host: String
    var port: UInt16
    /// The pinned host key ("" = trust on first use).
    var fingerprint: String
    /// This Viewer's certificate (mutual TLS).
    var identity: SecIdentity?
    var cursorMetadata: Bool
    /// After every extension's `videoDecoders`.
    var videoDecoders: ViewerVideoDecoders
    var deviceName: String
}

/// What an extension may ask of the Viewer app. `ViewerAppDelegate` conforms.
@MainActor
protocol ViewerAppControls: AnyObject {
    /// The host keys this Viewer pins (trust on first use): the instance its
    /// dials read, so a key remembered here is the next dial's pin.
    var knownHosts: KnownHosts { get }
    /// What the connect window's Nearby browse lists now (Bonjour,
    /// `NearbyHosts`; empty before it starts or while Local Network access is
    /// blocked). A listing is no identity: a dial to one must still pin the
    /// key it expects.
    var nearbyHosts: [NearbyHost] { get }
    /// Dials `host:port` pinned to `fingerprint`, whatever was typed or
    /// remembered for that address (never trust on first use); its redials
    /// keep the pin. The session is called `name`. Ignored while a connection
    /// is in progress.
    func connect(host: String, port: UInt16, fingerprint: String, name: String)
    /// Moves the extension's own dial (`connect` above) to another address of
    /// the same Mac, for its next redial and everything that asks the dialed
    /// host: still pinned to the same key. False, with nothing changed, for
    /// any other dial, one no longer connecting or reconnecting, and one whose
    /// address has shown its key.
    func moveDial(host: String, port: UInt16) -> Bool
    /// The host's user is still deciding whether to allow this viewer, over
    /// every redial until they do: only the address that asked them answers.
    var isAwaitingApproval: Bool { get }
    /// A short status over the session's picture, inside its window (a
    /// fork's input pause, say: "Connection paused"); nil hides it. Kept for
    /// a session window that opens later; cleared when the session ends.
    func showSessionStatus(_ text: String?)
}
