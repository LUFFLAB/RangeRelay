import CryptoKit
import Darwin
import Foundation

/// Returns nil only for an absent file. Never follow a link into another file
/// or write through a second hard link to the same inode.
func managedFileSize(_ url: URL, relativeTo directory: Int32 = AT_FDCWD) throws -> Int64? {
    var info = stat()
    let path = directory == AT_FDCWD ? url.path : url.lastPathComponent
    guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    try validate(info)
    return info.st_size
}

private func validate(_ info: stat) throws {
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else {
        throw RangeDownloadError.invalidCheckpoint
    }
}

/// The lease is tied to an open directory descriptor, so process termination
/// releases it even if a partial download survives.
final class DownloadStorage: @unchecked Sendable {
    private static let prefix = ".rangerelay-"
    private let destination: URL
    private let directory: URL
    private let lease: Int32
    let file: URL
    private var metadata: URL { file.appendingPathExtension("json") }

    init(destination: URL) throws {
        guard destination.isFileURL, !destination.hasDirectoryPath,
              destination.host?.isEmpty != false || destination.host == "localhost",
              !destination.path.utf8.contains(0),
              !["", ".", "..", "/"].contains(destination.lastPathComponent) else {
            throw RangeDownloadError.invalidDestination
        }
        guard let path = realpath(destination.deletingLastPathComponent().path, nil) else {
            throw RangeDownloadError.invalidDestination
        }
        defer { free(path) }
        let parent = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        guard let volume = try? parent.resourceValues(forKeys: [.isDirectoryKey, .volumeSupportsCaseSensitiveNamesKey]),
              volume.isDirectory == true,
              !parent.pathComponents.contains(where: { $0.lowercased().hasPrefix(Self.prefix) }) else {
            throw RangeDownloadError.invalidDestination
        }

        let name = destination.lastPathComponent
        self.destination = parent.appendingPathComponent(name, isDirectory: false)
        try Self.requireAbsent(self.destination)
        let key = volume.volumeSupportsCaseSensitiveNames == true ? name : name.lowercased()
        let digest = SHA256.hash(data: Data(key.precomposedStringWithCanonicalMapping.utf8))
        let token = digest.map { String(format: "%02x", $0) }.joined()
        directory = parent.appendingPathComponent(Self.prefix + token, isDirectory: true)
        file = directory.appendingPathComponent("payload", isDirectory: false)
        lease = try Self.acquire(directory)

        try Self.requireAbsent(self.destination)
        if try managedFileSize(file, relativeTo: lease) == nil {
            let fd = openat(lease, file.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            close(fd)
        }
    }

    deinit {
        // Avoid leaving empty downloads after a failed probe. Never recursively
        // remove a directory, as it may contain unrelated files.
        if (try? managedFileSize(file, relativeTo: lease)) == 0,
           (try? hasNoMetadata()) == true {
            unlinkat(lease, file.lastPathComponent, 0)
        }
        rmdir(directory.path)
        close(lease)
    }

    private func hasNoMetadata() throws -> Bool {
        try managedFileSize(metadata, relativeTo: lease) == nil
    }

    /// Revalidate the open descriptor after the probe, before any truncation.
    static func openPayload(_ file: URL) throws -> FileHandle {
        let directory = try openDirectory(file.deletingLastPathComponent())
        defer { close(directory) }
        let fd = openat(directory, file.lastPathComponent, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw RangeDownloadError.invalidCheckpoint }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RangeDownloadError.invalidCheckpoint }
        try validate(info)
        return handle
    }

    private static func requireAbsent(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) != 0 else { throw RangeDownloadError.destinationExists }
        guard errno == ENOENT else { throw RangeDownloadError.invalidDestination }
    }

    private static func openDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RangeDownloadError.invalidDestination }
        return fd
    }

    private static func acquire(_ directory: URL) throws -> Int32 {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = try openDirectory(directory)
        var opened = stat()
        var current = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0,
              fstat(fd, &opened) == 0, lstat(directory.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            close(fd)
            throw RangeDownloadError.destinationBusy
        }
        guard opened.st_uid == geteuid(), opened.st_mode & 0o077 == 0 else {
            close(fd)
            throw RangeDownloadError.invalidDestination
        }
        return fd
    }

    func publish(expectedSize: Int64) throws {
        let parent = try Self.openDirectory(destination.deletingLastPathComponent())
        defer { close(parent) }
        guard expectedSize > 0, try managedFileSize(file, relativeTo: lease) == expectedSize else {
            throw RangeDownloadError.incomplete
        }
        guard renameatx_np(lease, file.lastPathComponent, parent, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw RangeDownloadError.destinationExists }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // The exclusive rename is the commit point. A cleanup failure must not
        // report failure after a caller can already observe the completed file.
        try? remove(metadata)
    }

    func discard() throws {
        try remove(metadata)
        try remove(file)
    }

    private func remove(_ url: URL) throws {
        guard try managedFileSize(url, relativeTo: lease) != nil else { return }
        if unlinkat(lease, url.lastPathComponent, 0) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
