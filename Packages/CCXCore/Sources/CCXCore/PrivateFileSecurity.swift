import Darwin
import Foundation

/// Shared file-descriptor-anchored POSIX security helpers for private directories and user-owned files.
///
/// Every helper avoids path-based TOCTOU races by anchoring checks and mutations on open descriptors
/// (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, `fstat`, `fchmod`, `fstatat(AT_SYMLINK_NOFOLLOW)`, and
/// `unlinkat`) rather than sequences of path-based `lstat` + `chmod` / `unlink`.
public enum PrivateFileSecurity {
    private static let readChunkSize = 64 * 1024

    /// Strips trailing path separators while preserving `"/"`.
    public static func normalizedPath(_ path: String) -> String {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    /// Returns `true` when `component` is a non-empty single path component containing no path
    /// separators, NUL bytes, or traversal segments (`"."` / `".."`).
    public static func isValidSinglePathComponent(_ component: String) -> Bool {
        !component.isEmpty
            && component != "."
            && component != ".."
            && !component.contains("/")
            && !component.contains("\\")
            && !component.contains("\0")
    }

    /// Ensures `url` exists as a non-symlink directory owned by the current user with `0o700`
    /// permissions, using `open(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` + `fstat` +
    /// `fchmod(0o700)` to eliminate symlink TOCTOU races.
    @discardableResult
    public static func ensurePrivateDirectory(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = normalizedPath(url.path)
        guard !path.isEmpty else { return false }

        let existingFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if existingFD >= 0 {
            defer { _ = Darwin.close(existingFD) }
            return verifyAndSecureDirectoryFD(existingFD)
        }

        guard errno == ENOENT else { return false }

        if Darwin.mkdir(path, 0o700) != 0 && errno != EEXIST {
            guard errno == ENOENT else { return false }
            do {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path, isDirectory: true),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return false
            }
        }

        let createdFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard createdFD >= 0 else { return false }
        defer { _ = Darwin.close(createdFD) }
        return verifyAndSecureDirectoryFD(createdFD)
    }

    /// Returns `true` when `url` is an existing, non-symlink directory owned by the current user.
    public static func isOwnedRealDirectory(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let path = normalizedPath(url.path)
        guard !path.isEmpty else { return false }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        return Darwin.fstat(fd, &st) == 0
            && (st.st_mode & S_IFMT) == S_IFDIR
            && st.st_uid == Darwin.getuid()
    }

    /// Opens the immediate parent directory of `url` with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`
    /// and returns `(parentFD, leafName)`, rejecting traversal segments (`".."`), root `"/"`,
    /// non-file URLs, and symlinked immediate parent directories.
    ///
    /// Callers are responsible for closing `parentFD`.
    public static func openParentDirectory(for url: URL) -> (parentFD: Int32, fileName: String)? {
        guard url.isFileURL else { return nil }
        let rawPath = url.path
        guard !rawPath.isEmpty else { return nil }
        let rawSegments = rawPath.split(separator: "/")
        guard !rawSegments.contains("..") else { return nil }

        let cleanPath = normalizedPath(rawPath)
        guard !cleanPath.isEmpty, cleanPath != "/" else { return nil }

        let cleanURL = URL(fileURLWithPath: cleanPath, isDirectory: false)
        let fileName = cleanURL.lastPathComponent
        guard isValidSinglePathComponent(fileName) else { return nil }

        let parentPath = normalizedPath(cleanURL.deletingLastPathComponent().path)
        guard !parentPath.isEmpty else { return nil }

        let parentFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { return nil }
        return (parentFD, fileName)
    }

    /// Returns `true` when `url` is an existing regular file (not a symlink) owned by the current
    /// user, checked via fd-anchored `open(parent, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` +
    /// `fstatat(AT_SYMLINK_NOFOLLOW)`.
    public static func isOwnedRegularFile(
        at url: URL,
        requireExecutable: Bool = false,
        requireMode: mode_t? = nil,
        requireNonEmpty: Bool = false,
        allowHardLinks: Bool = true
    ) -> Bool {
        guard let (parentFD, fileName) = openParentDirectory(for: url) else { return false }
        defer { _ = Darwin.close(parentFD) }

        var st = stat()
        guard Darwin.fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid()
        else {
            return false
        }
        if !allowHardLinks && st.st_nlink != 1 {
            return false
        }
        if requireExecutable && (st.st_mode & 0o111) == 0 {
            return false
        }
        if let requireMode, (st.st_mode & 0o777) != requireMode {
            return false
        }
        if requireNonEmpty && st.st_size <= 0 {
            return false
        }
        return true
    }

    /// Safely removes a user-owned regular file at `url` if present, anchored on the parent directory
    /// descriptor (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`) + `fstatat(AT_SYMLINK_NOFOLLOW)` +
    /// `S_IFREG` + owner UID + `st_nlink == 1` (unless `allowHardLinks` is `true`) + `unlinkat`.
    ///
    /// - Returns: `true` if the file was safely unlinked or did not exist (`ENOENT`); `false` if
    ///   `url` is invalid, its parent is missing or a symlink, an existing entry is a symlink,
    ///   directory, special file, hard link (when `allowHardLinks == false`), or owned by another
    ///   user, or `unlinkat` fails.
    @discardableResult
    public static func removeOwnedRegularFileIfPresent(
        at url: URL,
        allowHardLinks: Bool = false
    ) -> Bool {
        guard let (parentFD, fileName) = openParentDirectory(for: url) else { return false }
        defer { _ = Darwin.close(parentFD) }

        var st = stat()
        if Darwin.fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              allowHardLinks || st.st_nlink == 1
        else {
            return false
        }
        if Darwin.unlinkat(parentFD, fileName, 0) == 0 {
            return true
        }
        return errno == ENOENT
    }

    /// Safely removes a user-owned regular file or symlink at `url` (without following the leaf
    /// symlink or removing directories), anchored on the parent directory descriptor.
    ///
    /// Intended for private cache cleanup where planted symlinks inside a user-owned cache directory
    /// must be unlinked without dereferencing them.
    @discardableResult
    public static func removeOwnedEntryIfPresent(at url: URL) -> Bool {
        guard let (parentFD, fileName) = openParentDirectory(for: url) else { return false }
        defer { _ = Darwin.close(parentFD) }

        var st = stat()
        if Darwin.fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT
        }
        let fileType = st.st_mode & S_IFMT
        guard st.st_uid == Darwin.getuid(),
              fileType == S_IFREG || fileType == S_IFLNK
        else {
            return false
        }
        if Darwin.unlinkat(parentFD, fileName, 0) == 0 {
            return true
        }
        return errno == ENOENT
    }

    /// A cache key for the current generation of a private file. It cannot authorize reads.
    static func privateFileVersion(at url: URL, maxBytes: Int) -> String? {
        guard let (parentFD, name) = openParentDirectory(for: url) else { return nil }
        defer { Darwin.close(parentFD) }
        var info = stat()
        guard Darwin.fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == Darwin.getuid(),
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
              info.st_size > 0, info.st_size <= maxBytes else { return nil }
        let modification = info.st_mtimespec
        let change = info.st_ctimespec
        return "\(info.st_dev).\(info.st_ino).\(info.st_size).\(modification.tv_sec).\(modification.tv_nsec)"
            + ".\(change.tv_sec).\(change.tv_nsec)"
    }

    /// Reads an owned, non-symlink regular file up to `maxBytes` via
    /// `open(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` + `fstat`, optionally self-healing
    /// its permissions to `0o600` on the already-open file descriptor via `fchmod`.
    public static func readOwnedRegularFile(
        at url: URL,
        maxBytes: Int,
        selfHealPermissions: Bool = false
    ) -> Data? {
        guard url.isFileURL, maxBytes >= 0 else { return nil }
        guard let (parentFD, name) = openParentDirectory(for: url) else { return nil }
        defer { Darwin.close(parentFD) }

        let descriptor = Darwin.openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }

        var st = stat()
        guard Darwin.fstat(descriptor, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              !selfHealPermissions || st.st_nlink == 1,
              st.st_size >= 0,
              st.st_size <= Int64(maxBytes)
        else {
            return nil
        }

        if selfHealPermissions, (st.st_mode & 0o777) != 0o600 {
            guard Darwin.fchmod(descriptor, 0o600) == 0 else { return nil }
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var chunk = [UInt8](repeating: 0, count: readChunkSize)

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(descriptor, buf.baseAddress, buf.count)
            }
            if bytesRead > 0 {
                if data.count + bytesRead > maxBytes {
                    return nil
                }
                data.append(chunk, count: bytesRead)
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return data
    }

    /// Stage an independent recording while keeping the original available for Save As.
    /// APFS clones are copy-on-write. Other volumes use a file-descriptor based copy.
    public static func copyPrivateFileExclusively(from source: URL, to destination: URL) throws {
        guard let (srcDir, srcName) = openParentDirectory(for: source) else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(srcDir) }
        let src = Darwin.openat(srcDir, srcName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard src >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(src) }
        var st = stat()
        guard fstat(src, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
              (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0,
              let (destDir, destName) = openParentDirectory(for: destination)
        else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(destDir) }
        guard fstat(destDir, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if fclonefileat(src, destDir, destName, 0) == 0 {
            guard restrictRegularFilePermissions(at: destination) else {
                removeOwnedRegularFileIfPresent(at: destination)
                throw CocoaError(.fileWriteNoPermission)
            }
            return
        }
        let fd = Darwin.openat(destDir, destName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd) }
        guard fcopyfile(src, fd, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            Darwin.unlinkat(destDir, destName, 0)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Tightens permissions on an existing owned, non-symlink regular file via
    /// `open(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` + `fstat` + `fchmod`.
    @discardableResult
    public static func restrictRegularFilePermissions(
        at url: URL,
        mode: mode_t = 0o600,
        allowHardLinks: Bool = false
    ) -> Bool {
        guard url.isFileURL else { return false }
        let path = normalizedPath(url.path)
        guard !path.isEmpty else { return false }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid(),
              allowHardLinks || st.st_nlink == 1
        else {
            return false
        }
        if (st.st_mode & 0o777) == mode {
            return true
        }
        return Darwin.fchmod(fd, mode) == 0
    }

    /// Atomically writes `data` to a private (`0o600` by default) regular file anchored on its parent
    /// directory descriptor (`openat` + `fchmod` + `fstatat` + `renameat`), refusing symlinks,
    /// directories, or files owned by another user.
    @discardableResult
    public static func writePrivateRegularFileAtomically(
        _ data: Data,
        to destinationURL: URL,
        mode: mode_t = 0o600
    ) -> Bool {
        guard let (parentFD, fileName) = openParentDirectory(for: destinationURL) else {
            return false
        }
        defer { _ = Darwin.close(parentFD) }

        let uid = Darwin.getuid()
        var destStat = stat()
        if Darwin.fstatat(parentFD, fileName, &destStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (destStat.st_mode & S_IFMT) == S_IFREG, destStat.st_uid == uid else {
                return false
            }
        } else if errno != ENOENT {
            return false
        }

        let tempName = ".tmp-\(UUID().uuidString)"
        let fd = Darwin.openat(parentFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { return false }

        var succeeded = false
        defer {
            if !succeeded {
                _ = Darwin.unlinkat(parentFD, tempName, 0)
            }
        }

        guard Darwin.fchmod(fd, mode) == 0 else {
            _ = Darwin.close(fd)
            return false
        }

        let writeResult = writeAllBytes(data, to: fd)
        let closeOK = Darwin.close(fd) == 0
        guard writeResult.succeeded, closeOK else { return false }

        if Darwin.fstatat(parentFD, fileName, &destStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (destStat.st_mode & S_IFMT) == S_IFREG, destStat.st_uid == uid else {
                return false
            }
        } else if errno != ENOENT {
            return false
        }

        guard Darwin.renameat(parentFD, tempName, parentFD, fileName) == 0 else {
            return false
        }
        succeeded = true
        return true
    }

    /// Writes all bytes of `data` to `fd`, retrying on `EINTR`.
    public static func writeAllBytes(_ data: Data, to fd: Int32) -> (succeeded: Bool, errorCode: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return (true, 0) }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return (false, errno)
                }
            }
            return (true, 0)
        }
    }

    // MARK: - Private Helpers

    private static func verifyAndSecureDirectoryFD(_ fd: Int32) -> Bool {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == Darwin.getuid()
        else {
            return false
        }
        if (st.st_mode & 0o777) != 0o700 {
            return Darwin.fchmod(fd, 0o700) == 0
        }
        return true
    }
}
