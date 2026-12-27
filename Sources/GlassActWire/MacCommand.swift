private let macCommandVersion: UInt8 = 1

/// §3.9 — one command on the `darko-command` connection.
public enum MacCommand: UInt8, Sendable {
    case lock = 1
    case sleep = 2

    public static let encodedBytes = 2

    public func encoded() -> [UInt8] { [macCommandVersion, rawValue] }

    public enum Request: Equatable, Sendable {
        case known(MacCommand)
        case unknown

        public static func parse(_ bytes: [UInt8]) -> Self? {
            guard bytes.count == MacCommand.encodedBytes, bytes[0] == macCommandVersion else { return nil }
            return MacCommand(rawValue: bytes[1]).map(Self.known) ?? .unknown
        }
    }
}

public enum MacCommandStatus: UInt8, Sendable {
    case ok = 0
    case notAllowed = 1
    case failed = 2
    case unknownCommand = 3

    public static let encodedBytes = 2

    public func encoded() -> [UInt8] { [macCommandVersion, rawValue] }

    public static func parse(_ bytes: [UInt8]) -> Self? {
        guard bytes.count == encodedBytes, bytes[0] == macCommandVersion else { return nil }
        return Self(rawValue: bytes[1])
    }
}
