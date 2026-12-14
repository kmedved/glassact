/// The Host's extensions (`HostExtensionPoint.swift`): none. A fork compiles
/// its own definition in place of this file.
@MainActor
func makeHostExtensions() -> [any HostExtension] { [] }

/// A fork's command line (`HostExtensionPoint.swift`): none. A fork compiles
/// its own definition in place of this file.
@MainActor
func handleHostCLI(_ args: [String]) -> Int32? { nil }
