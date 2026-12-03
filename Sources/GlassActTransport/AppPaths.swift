public import Foundation

/// Where Glass Act keeps things on this Mac (on an iPad, the same paths
/// inside the app's container):
/// - data in `~/Library/Application Support/Glass Act`: identities,
///   approvals, known hosts, traces, the agent sockets and the audit log;
/// - logs in `~/Library/Logs/Glass Act`.
/// Both are created (0700) on first use.
public enum AppPaths {
    public static let dataDirectory: URL = ensure(
        URL.applicationSupportDirectory.appendingPathComponent(folderName, isDirectory: true))

    public static let logsDirectory: URL = ensure(
        URL.libraryDirectory.appendingPathComponent("Logs/\(folderName)", isDirectory: true))

    /// The folder's name: the app's `GlassActAppFolder` Info.plist string,
    /// else "Glass Act". A fork's apps (DESIGN §15) set their own, so they
    /// keep their identities and approvals apart from a stock Glass Act's.
    public static let folderName: String = {
        let name = Bundle.main.object(forInfoDictionaryKey: "GlassActAppFolder") as? String ?? ""
        let safe = !name.isEmpty && !name.contains("/") && name != "." && name != ".."
        return safe ? name : "Glass Act"
    }()

    private static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return url
    }
}
