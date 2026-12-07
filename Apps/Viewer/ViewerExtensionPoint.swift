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
    /// The connect window's Connect, for the address typed there (or picked
    /// from Nearby), before the Viewer dials it. True takes it over (say, to
    /// race a saved Mac's addresses for it): the extension then dials through
    /// `ViewerAppControls.connect(host:port:fingerprint:name:)`, or
    /// `request.dialAsTyped()`, the Viewer's own dial of what was typed, or
    /// neither. The first extension to return true wins; false, the Viewer
    /// dials what was typed. Not asked for a redial or `--connect`.
    func connectTyped(_ request: ViewerTypedConnect) -> Bool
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
}

extension ViewerExtension {
    func viewerDidLaunch(_ app: any ViewerAppControls) {}
    func connectSection() -> AnyView? { nil }
    func settingsPictureSection() -> AnyView? { nil }
    func viewMenuItems() -> [NSMenuItem] { [] }
    func connectTyped(_ request: ViewerTypedConnect) -> Bool { false }
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        decoders
    }
    func makeController(for target: ViewerDialTarget) -> ViewerController? { nil }
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {}
    func sessionDidEnd() {}
}

/// The connect window's Connect (`ViewerExtension.connectTyped`): what was
/// typed, the port checked.
struct ViewerTypedConnect {
    var host: String
    var port: UInt16
    /// The host key typed under Advanced ("" = none).
    var typedKey: String
    /// The Viewer's own dial of `host:port`, as it would have made it then
    /// (the typed key, else the key remembered for the address, else trust on
    /// first use). Main thread; ignored while a connection is in progress.
    var dialAsTyped: @MainActor () -> Void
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
}
