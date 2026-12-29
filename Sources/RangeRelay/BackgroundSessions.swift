import CryptoKit
import Darwin
import Foundation

/// A live session holds an exclusive lock on its own record. Process exit releases
/// the lock even when the system keeps downloading on the app's behalf.
struct BackgroundSessions: Sendable {
    static let shared: BackgroundSessions = {
        let host = Bundle.main.bundleIdentifier ?? Bundle.main.executableURL?.path ?? ProcessInfo.processInfo.processName
        let directory = URL.cachesDirectory.appending(path: "org.lufflab.RangeRelay." + digest(host))
        return BackgroundSessions(directory: directory)
    }()

    let directory: URL
    private static let maxBytes = 4096
    private static let flags = O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func openDirectory() throws -> FileHandle {
        let fd = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        return handle
    }

    struct Record {
        fileprivate let parent: FileHandle
        fileprivate let name: String
        fileprivate let handle: FileHandle

        // The cache entry can disappear or be replaced while its descriptor is open.
        fileprivate var size: off_t? {
            var opened = stat()
            var current = stat()
            guard fstat(handle.fileDescriptor, &opened) == 0,
                  fstatat(parent.fileDescriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
                  opened.st_mode & S_IFMT == S_IFREG, opened.st_nlink == 1,
                  opened.st_uid == geteuid() else { return nil }
            return opened.st_size
        }

        func remove() {
            // Retire the identifier before releasing the lock, even if unlink fails.
            if size != nil, unlinkat(parent.fileDescriptor, name, 0) != 0 {
                try? handle.truncate(atOffset: 0)
            }
            try? handle.close()
        }
    }

    func register(_ identifier: String) throws -> Record {
        guard !identifier.isEmpty, !identifier.utf8.contains(0), identifier.utf8.count <= Self.maxBytes else {
            throw POSIXError(.EINVAL)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parent = try openDirectory()
        let name = Self.digest(identifier) + ".session"
        let fd = openat(parent.fileDescriptor, name, Self.flags | O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let record = Record(parent: parent, name: name, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        do {
            try record.handle.write(contentsOf: Data(identifier.utf8))
            return record
        } catch {
            record.remove()
            throw error
        }
    }

    func cancelAbandoned(cancel: (String) -> Void) -> Int {
        let sessions = claimAbandoned()
        for session in sessions {
            cancel(session.identifier)
            session.record.remove()
        }
        return sessions.count
    }

    /// Takes over the records of exited processes. Remove each one after closing its session.
    func claimAbandoned() -> [(identifier: String, record: Record)] {
        guard let parent = try? openDirectory(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var claimed: [(identifier: String, record: Record)] = []
        for name in names where name.hasSuffix(".session") {
            let fd = openat(parent.fileDescriptor, name, Self.flags | O_RDWR)
            guard fd >= 0 else { continue }
            let record = Record(parent: parent, name: name, handle: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            guard let size = record.size, size > 0, size <= Self.maxBytes,
                  let bytes = try? record.handle.read(upToCount: Self.maxBytes), bytes.count == size,
                  !bytes.contains(0), let identifier = String(data: bytes, encoding: .utf8),
                  Self.digest(identifier) + ".session" == name else { continue }
            claimed.append((identifier, record))
        }
        return claimed
    }
}
