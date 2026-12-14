/// The Viewer's extensions (`ViewerExtensionPoint.swift`): none. A fork
/// compiles its own definition in place of this file.
@MainActor
func makeViewerExtensions() -> [any ViewerExtension] { [] }

/// A fork's command line (`ViewerExtensionPoint.swift`): none. A fork
/// compiles its own definition in place of this file.
@MainActor
func handleViewerCLI(_ args: [String]) -> Int32? { nil }
