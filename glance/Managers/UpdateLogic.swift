import Foundation

// Pure decisions behind self-updating, kept free of networking, disk images and
// the filesystem so they can be unit tested. UpdateInstaller does the side
// effects; UpdateManager wires the two to the UI.

// MARK: - Versions

/// A release version, `MAJOR.MINOR.PATCH` with an optional pre-release suffix,
/// ordered by SemVer precedence: 1.10.0 > 1.9.0, and 1.3.0-beta.2 < 1.3.0.
/// A leading "v" (GitHub tags) and build metadata ("+…") are ignored; a
/// missing minor or patch number counts as 0.
struct SemanticVersion: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    init?(_ string: String) {
        var text = Substring(string)
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        if let plus = text.firstIndex(of: "+") { text = text[..<plus] }

        var prerelease: [String] = []
        if let dash = text.firstIndex(of: "-") {
            prerelease = text[text.index(after: dash)...]
                .split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
            let allowed = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-")
            guard prerelease.allSatisfy({ !$0.isEmpty && $0.allSatisfy(allowed.contains) }) else { return nil }
            text = text[..<dash]
        }

        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part) else { return nil }
            numbers.append(number)
        }
        while numbers.count < 3 { numbers.append(0) }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2], prerelease: prerelease)
    }

    var description: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : core + "-" + prerelease.joined(separator: ".")
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let left = (lhs.major, lhs.minor, lhs.patch)
        let right = (rhs.major, rhs.minor, rhs.patch)
        if left != right { return left < right }
        // A pre-release sorts before its release.
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true): return false
        case (true, false): return false
        case (false, true): return true
        case (false, false): break
        }
        for (l, r) in zip(lhs.prerelease, rhs.prerelease) where l != r {
            switch (Int(l), Int(r)) {
            case let (a?, b?): return a < b      // numeric identifiers compare numerically
            case (.some, nil): return true       // numeric < alphanumeric
            case (nil, .some): return false
            case (nil, nil): return l < r        // ASCII order
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

// MARK: - Release feed

/// The newest release, as read from the GitHub "latest release" JSON.
struct UpdateRelease: Equatable {
    struct Asset: Equatable {
        let url: URL
        let size: Int
    }

    let version: SemanticVersion
    let pageURL: URL?
    /// The release's `Glance-X.Y.Z.dmg`, or nil if it has none we'd accept.
    let asset: Asset?
}

enum ReleaseFeed {
    /// Glance's DMG is about 10 MB; anything far bigger is not ours.
    static let maximumAssetSize = 200 * 1024 * 1024

    static func assetName(for version: SemanticVersion) -> String {
        "Glance-\(version).dmg"
    }

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int
        let state: String?
    }

    /// Parses a GitHub release. Drafts, pre-releases and unparseable tags give
    /// nil. The asset is the one named exactly `Glance-<version>.dmg`, fully
    /// uploaded, of a plausible size, at a URL `UpdateURLPolicy` allows.
    static func parse(_ data: Data, allowLoopbackHTTP: Bool) -> UpdateRelease? {
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              release.draft != true, release.prerelease != true,
              let version = SemanticVersion(release.tag_name) else { return nil }

        let pageURL = release.html_url.flatMap(URL.init(string:)).flatMap {
            UpdateURLPolicy.isAllowed($0, allowLoopbackHTTP: allowLoopbackHTTP) ? $0 : nil
        }
        let expectedName = assetName(for: version)
        let asset = (release.assets ?? [])
            .first { $0.name == expectedName }
            .flatMap { asset -> UpdateRelease.Asset? in
                guard asset.state == nil || asset.state == "uploaded",
                      (1...maximumAssetSize).contains(asset.size),
                      let url = URL(string: asset.browser_download_url),
                      UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: allowLoopbackHTTP) else { return nil }
                return UpdateRelease.Asset(url: url, size: asset.size)
            }
        return UpdateRelease(version: version, pageURL: pageURL, asset: asset)
    }
}

/// Which URLs the updater talks to: HTTPS only. Debug builds pointed at a local
/// feed (see `UpdateFeed`) may also use plain HTTP to this Mac.
enum UpdateURLPolicy {
    static func isAllowed(_ url: URL, allowLoopbackHTTP: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        return allowLoopbackHTTP && scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)
    }
}

enum UpdateFeed {
    static let defaultURL = URL(string: "https://api.github.com/repos/adikondepudi/glance/releases/latest")!
    static let fallbackReleasePage = URL(string: "https://github.com/adikondepudi/glance/releases/latest")!

    /// The release feed to check.
    static var url: URL {
        #if DEBUG
        if let override = overrideURL { return override }
        #endif
        return defaultURL
    }

    /// Whether plain HTTP to this Mac is allowed — only in Debug builds using
    /// the feed override.
    static var allowsLoopbackHTTP: Bool {
        #if DEBUG
        return overrideURL != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    /// Debug builds only: `defaults write com.glance.app debugUpdateFeedURL
    /// http://localhost:8000/latest.json` checks a local server serving
    /// GitHub-style release JSON instead of GitHub. Release builds have no
    /// such override.
    static let overrideDefaultsKey = "debugUpdateFeedURL"

    static var overrideURL: URL? {
        overrideURL(from: UserDefaults.standard.string(forKey: overrideDefaultsKey))
    }

    static func overrideURL(from string: String?) -> URL? {
        guard let string, let url = URL(string: string),
              UpdateURLPolicy.isAllowed(url, allowLoopbackHTTP: true) else { return nil }
        return url
    }
    #endif
}

// MARK: - Code signing

enum UpdateSignature {
    static let bundleIdentifier = "com.glance.app"

    /// Apple team IDs are ten uppercase letters or digits. Checked before a
    /// team goes into a requirement string, so it can't change its meaning.
    static func isValidTeamID(_ team: String) -> Bool {
        team.count == 10 && team.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        }
    }

    /// A code requirement for something signed with a Developer ID
    /// Application certificate from `teamID` (Apple's anchor, the Developer ID
    /// intermediate and leaf markers, and the team as the leaf's OU), and, if
    /// given, with signing identifier `identifier`. nil for a malformed team.
    static func developerIDRequirement(teamID: String, identifier: String?) -> String? {
        guard isValidTeamID(teamID) else { return nil }
        var requirement = "anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
        if let identifier {
            guard identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
                return nil
            }
            requirement += " and identifier \"\(identifier)\""
        }
        return requirement
    }
}

// MARK: - Install location

/// What the updater knows about where the running app lives.
struct InstallLocationFacts: Equatable {
    var bundlePath: String
    var isDirectory: Bool
    var isOnReadOnlyVolume: Bool
    var bundleWritable: Bool
    var contentsWritable: Bool
    var parentWritable: Bool
}

enum InstallEligibility: Equatable {
    case eligible
    case notAnAppBundle
    /// Gatekeeper is running the app from a randomized read-only copy.
    case translocated
    case readOnlyVolume
    /// Replacing the app would need an administrator — we never ask.
    case notWritable

    static func evaluate(_ facts: InstallLocationFacts) -> InstallEligibility {
        guard facts.isDirectory, facts.bundlePath.hasSuffix(".app") else { return .notAnAppBundle }
        if facts.bundlePath.contains("/AppTranslocation/") { return .translocated }
        if facts.isOnReadOnlyVolume { return .readOnlyVolume }
        guard facts.bundleWritable, facts.contentsWritable, facts.parentWritable else { return .notWritable }
        return .eligible
    }
}

// MARK: - When to install

enum UpdateInstallTiming {
    /// How long the user must have left the keyboard and mouse alone.
    static let minimumIdle: TimeInterval = 120
    /// Keep clear of the pre-break heads-up by this much more.
    static let breakMargin = 60

    /// Whether a downloaded update may install (and relaunch Glance) now:
    /// the user has been away for a couple of minutes, and no break, heads-up,
    /// smart pause or user pause would be interrupted. A relaunch forgets a
    /// pause, so a paused Glance waits until it's resumed or quit.
    static func isQuietMoment(state: BreakState, secondsUntilBreak: Int, headsUpSeconds: Int,
                              systemIdle: TimeInterval) -> Bool {
        guard systemIdle >= minimumIdle else { return false }
        switch state {
        case .idle, .outsideSchedule:
            return true
        case .working:
            return secondsUntilBreak > max(headsUpSeconds, 0) + breakMargin
        case .reminding, .onBreak, .smartPaused, .paused:
            return false
        }
    }
}
