import Darwin
import Foundation

/// For reusable save destinations and clipboard file imports. An explicit Save As
/// selection is a one-time export and is never implicit permission for future saves.
public enum LocalFileAccess {
    public static func isWritableDirectory(atPath path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let checked = inspect(url, type: S_IFDIR) else { return false }
        return Darwin.access(checked.path, W_OK | X_OK) == 0
    }

    /// Reject placeholders before requesting bytes. Match the opened descriptor to
    /// the metadata-only probe so a replaced file cannot silently supply input.
    static func openImageFile(_ url: URL) -> Int32? {
        guard let checked = inspect(url, type: S_IFREG) else { return nil }
        let descriptor = Darwin.open(checked.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0, status.st_dev == checked.device, status.st_ino == checked.inode,
              (status.st_mode & S_IFMT) == S_IFREG, status.st_flags & UInt32(SF_DATALESS) == 0 else {
            _ = Darwin.close(descriptor)
            return nil
        }
        return descriptor
    }

    private struct CheckedPath {
        let path: String
        let device: dev_t
        let inode: ino_t
    }

    private static func inspect(_ url: URL, type: mode_t) -> CheckedPath? {
        guard let path = candidatePath(url), isOnLocalMount(path) else { return nil }
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        var status = stat()
        var volume = statfs()
        guard Darwin.fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == type,
              status.st_flags & UInt32(SF_DATALESS) == 0,
              Darwin.fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              !FileManager.default.isUbiquitousItem(at: url) else { return nil }
        return CheckedPath(path: path, device: status.st_dev, inode: status.st_ino)
    }

    static func candidatePath(_ url: URL) -> String? {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let raw = url.path
        let components = raw.split(separator: "/")
        guard raw.first == "/", !raw.contains("\0"), !components.contains(".."),
              !components.contains("."), !components.isEmpty else { return nil }
        var path = "/" + components.joined(separator: "/")
        // macOS exposes these system directories through canonical aliases.
        if ["/tmp", "/var"].contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            path = "/private" + path
        }
        let folded = path.lowercased() + "/"
        guard !["/network/", "/net/", "/home/", "/automount/", "/.file/", "/dev/"].contains(where: folded.hasPrefix),
              !folded.contains("/library/cloudstorage/"),
              !folded.contains("/library/mobile documents/") else { return nil }
        return path
    }

    /// Consult the cached mount table first, so a stale share is never probed
    /// merely to decide if a remembered destination is safe to reuse.
    private static func isOnLocalMount(_ path: String) -> Bool {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return false }
        defer { free(mounts) }
        let target = path.precomposedStringWithCanonicalMapping.lowercased() + "/"
        var matchedVolume = !target.hasPrefix("/volumes/")
        for index in 0..<Int(count) {
            let flags = mounts[index].f_flags
            let local = flags & UInt32(MNT_LOCAL) != 0 && flags & UInt32(MNT_AUTOMOUNTED) == 0
            if local && matchedVolume { continue }
            let name = withUnsafeBytes(of: &mounts[index].f_mntonname) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let mount = name?.precomposedStringWithCanonicalMapping.lowercased() else { return false }
            guard mount != "/", target.hasPrefix(mount + "/") else { continue }
            if !local { return false }
            matchedVolume = true
        }
        return matchedVolume
    }
}
