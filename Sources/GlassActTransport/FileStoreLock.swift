public import Foundation

/// An exclusive advisory lock (`flock`) for a small store file that more than one process edits (the Host and a
/// command line, two Viewer windows): `<store>.lock` beside it, never the store itself. Stores are replaced by an
/// atomic rename, which swaps the inode, so a lock held on the store's own file would guard a file no longer at
/// that path. The lock file is made 0600 (its directory 0700 if missing) and stays; it holds no data.
///
/// Each `withLock` opens its own descriptor, so two threads of one process exclude each other as two processes
/// do. A process that dies holding it releases it (the kernel closes its descriptors).
public struct FileStoreLock: Sendable {
    /// `<store>.lock`.
    public let url: URL

    public init(store: URL) {
        url = URL(fileURLWithPath: store.path + ".lock")
    }

    /// Runs `body` holding the lock, waiting for it as long as another holder keeps it. Throws `POSIXError` when
    /// the lock file can't be opened or locked; `body`'s own error otherwise. Unlocked and closed on every path.
    public func withLock<R>(_ body: () throws -> R) throws -> R {
        let fd = try acquire()
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    private func acquire() throws -> Int32 {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var fd: Int32
        repeat {
            fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        } while fd < 0 && errno == EINTR
        guard fd >= 0 else { throw StoreFile.posixError() }
        while flock(fd, LOCK_EX) != 0 {
            let code = errno
            guard code == EINTR else {
                close(fd)
                throw StoreFile.posixError(code)
            }
        }
        return fd
    }
}

/// Whole-file reads and atomic replaces for the stores behind a `FileStoreLock`.
enum StoreFile {
    /// The file's bytes, or nil when there is no file. Any other failure (a directory there, no permission)
    /// throws: a store must not take an unreadable file for an empty one and write that back.
    static func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    /// Replaces `url` with `bytes`: a sibling created 0600 (never wider), written whole, then renamed over it.
    /// The rename is the last step that can fail, so a write that throws leaves the file exactly as it was, and
    /// no temporary file behind.
    static func write(_ bytes: [UInt8], to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var failure: Int32 = 0
        bytes.withUnsafeBytes { buf in
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + offset, buf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += n
            }
        }
        if close(fd) != 0, failure == 0 { failure = errno }
        if failure == 0, Darwin.rename(temp, url.path) != 0 { failure = errno }
        guard failure != 0 else { return }
        unlink(temp)
        throw posixError(failure)
    }

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
