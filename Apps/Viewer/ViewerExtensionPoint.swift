import AppKit
import GlassActCore
import GlassActSession
import GlassActTransport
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
    /// What the next dial, to `host:port`, decodes and offers, given what the
    /// Viewer would. Before that dial's `sessionWillStart`.
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders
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
    func videoDecoders(_ decoders: ViewerVideoDecoders, host: String, port: UInt16) -> ViewerVideoDecoders {
        decoders
    }
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {}
    func sessionDidEnd() {}
}

/// What an extension may ask of the Viewer app. `ViewerAppDelegate` conforms.
@MainActor
protocol ViewerAppControls: AnyObject {
    /// The host keys this Viewer pins (trust on first use): the instance its
    /// dials read, so a key remembered here is the next dial's pin.
    var knownHosts: KnownHosts { get }
    /// Dials `host:port` pinned to `fingerprint`, whatever was typed or
    /// remembered for that address (never trust on first use); its redials
    /// keep the pin. The session is called `name`. Ignored while a connection
    /// is in progress.
    func connect(host: String, port: UInt16, fingerprint: String, name: String)
}
