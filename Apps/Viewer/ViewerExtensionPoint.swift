import AppKit
import GlassActCore
import GlassActSession
import SwiftUI

// Extension seams for a fork's Viewer app (DESIGN §15). A fork compiles these
// app sources unchanged and supplies `makeViewerExtensions()` in a file of its
// own instead of `ViewerExtensions+Default.swift`; upstream's project compiles
// the default, which returns none, so every seam below is a no-op there.

/// Viewer app hooks. Main thread.
@MainActor
protocol ViewerExtension: AnyObject {
    /// A section of the connect window, below Nearby. Built once, with the
    /// window: it keeps itself current.
    func connectSection() -> AnyView?
    /// Rows at the end of Settings › Picture. Built with the Settings window.
    func settingsPictureSection() -> AnyView?
    /// Items at the end of the View menu. Built once, at launch.
    func viewMenuItems() -> [NSMenuItem]
    /// What the next dial decodes and offers, given what the Viewer would.
    func videoDecoders(_ decoders: ViewerVideoDecoders) -> ViewerVideoDecoders
    /// A dial's controller, before `start`: attach engine and session hooks
    /// here (`controller.engine` is confined to `controller.queue`).
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16)
    /// That dial's controller was stopped: the session ended, or it failed
    /// (a redial starts over with `sessionWillStart`).
    func sessionDidEnd()
}

extension ViewerExtension {
    func connectSection() -> AnyView? { nil }
    func settingsPictureSection() -> AnyView? { nil }
    func viewMenuItems() -> [NSMenuItem] { [] }
    func videoDecoders(_ decoders: ViewerVideoDecoders) -> ViewerVideoDecoders { decoders }
    func sessionWillStart(_ controller: ViewerController, host: String, port: UInt16) {}
    func sessionDidEnd() {}
}
