import Foundation

/// Enforces strict HTTPS host and path allowlisting for GitHub Releases metadata and downloads.
public enum AppUpdateURLPolicy {
    private static let primaryRepository = "gh-csteix/ccx"
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(primaryRepository)/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/\(primaryRepository)/releases/latest")!
    public static let releasesIndexURL = URL(string: "https://github.com/\(primaryRepository)/releases")!

    private static let allowedExactHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    // Keep the previous owner for release links issued before the transfer.
    private static let repositories = [primaryRepository, "lizhichaox/ccx"]
    // An API redirect may use the stable numeric repository ID. Only permit the latest release.
    private static let latestReleasePaths = Set(
        repositories.map { "/repos/\($0)/releases/latest" } + ["/repositories/1467289876/releases/latest"]
    )
    private static let releasePrefixes = repositories.map { "/\($0)/releases/" }

    /// Returns `true` only for credential-free `https://` URLs targeting exact official GitHub
    /// release hosts with safe, non-empty, traversal-free, control-character-free paths.
    /// Only the CCX latest-release endpoint is permitted on the API host.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        let rawString = url.absoluteString
        guard !rawString.contains("\\"),
              !containsASCIIControlCharacter(rawString)
        else {
            return false
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              url.user == nil,
              url.password == nil
        else {
            return false
        }

        if let port = components.port, port != 443 {
            return false
        }

        let encodedPath = components.percentEncodedPath
        guard hasSafeEncodedPath(encodedPath) else {
            return false
        }

        guard let rawHost = components.host, !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased()
        guard allowedExactHosts.contains(host) else {
            return false
        }

        let decodedPath = url.path
        let standardizedPath = url.standardized.path
        guard hasSafeDecodedPath(decodedPath, standardizedPath: standardizedPath) else {
            return false
        }

        if host == "api.github.com" {
            return decodedPath == standardizedPath && latestReleasePaths.contains(decodedPath.lowercased())
        }
        return true
    }

    /// Returns `true` only for an approved CCX metadata URL on the GitHub API host.
    public static func isAllowedGitHubAPIURL(_ url: URL) -> Bool {
        guard isAllowedDownloadURL(url),
              url.host?.lowercased() == "api.github.com"
        else {
            return false
        }
        return true
    }

    /// Returns `true` only when `url` passes `isAllowedDownloadURL`, scopes `github.com` paths strictly
    /// to CCX releases under either owner, ensures `*.githubusercontent.com` asset URLs have safe
    /// non-empty HTTPS paths, and excludes `api.github.com` for release pages and asset downloads.
    public static func isAllowedRepoReleaseURL(_ url: URL, requireGitHubHost: Bool) -> Bool {
        guard isAllowedDownloadURL(url),
              let host = url.host?.lowercased()
        else {
            return false
        }
        if host == "github.com" {
            return releasePrefixes.contains {
                hasScopedPrefix($0, decodedPath: url.path, standardizedPath: url.standardized.path)
            }
        }
        if requireGitHubHost || host == "api.github.com" {
            return false
        }
        return true
    }

    // MARK: - Path Hardening Helpers

    private static func containsASCIIControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func hasSafeEncodedPath(_ encodedPath: String) -> Bool {
        guard !encodedPath.isEmpty, encodedPath.hasPrefix("/") else {
            return false
        }
        let lower = encodedPath.lowercased()
        guard !lower.contains("%2f"),
              !lower.contains("%5c"),
              !lower.contains("%00")
        else {
            return false
        }
        // Reject any percent-encoded ASCII control character (%00..%1f or %7f).
        let bytes = Array(lower.utf8)
        var idx = 0
        while idx + 2 < bytes.count {
            if bytes[idx] == 0x25 { // '%'
                if let hi = hexValue(bytes[idx + 1]), let lo = hexValue(bytes[idx + 2]) {
                    let decodedByte = (hi << 4) | lo
                    if decodedByte < 0x20 || decodedByte == 0x7F {
                        return false
                    }
                }
                idx += 3
            } else {
                idx += 1
            }
        }
        return true
    }

    private static func hasSafeDecodedPath(_ decodedPath: String, standardizedPath: String) -> Bool {
        guard !decodedPath.isEmpty,
              decodedPath.hasPrefix("/"),
              !decodedPath.contains("\\"),
              !containsASCIIControlCharacter(decodedPath),
              !standardizedPath.contains("\\"),
              !containsASCIIControlCharacter(standardizedPath)
        else {
            return false
        }
        let rawSegments = decodedPath.split(separator: "/")
        guard !rawSegments.isEmpty,
              !rawSegments.contains("."),
              !rawSegments.contains("..")
        else {
            return false
        }
        let standardizedSegments = standardizedPath.split(separator: "/")
        guard !standardizedSegments.isEmpty,
              !standardizedSegments.contains("."),
              !standardizedSegments.contains("..")
        else {
            return false
        }
        return true
    }

    private static func hasScopedPrefix(
        _ prefix: String,
        decodedPath: String,
        standardizedPath: String
    ) -> Bool {
        let lowerPath = decodedPath.lowercased()
        let lowerStandardized = standardizedPath.lowercased()
        guard lowerPath.hasPrefix(prefix),
              lowerStandardized.hasPrefix(prefix),
              lowerPath.count > prefix.count,
              lowerStandardized.count > prefix.count
        else {
            return false
        }
        let remainder = lowerPath.dropFirst(prefix.count)
        return !remainder.split(separator: "/").isEmpty
    }

    private static func hexValue(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 48...57: ascii - 48
        case 97...102: ascii - 97 + 10
        default: nil
        }
    }
}
