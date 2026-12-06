import XCTest
import Security
@testable import glance

/// The pure decisions behind self-updating. Nothing here downloads, mounts or
/// installs anything; the helper-script tests swap dummy directories in a
/// scratch folder.
final class UpdateTests: XCTestCase {
    private static let settingsKeys = ["installUpdatesAutomatically", UpdateManager.attemptedVersionKey]

    // MARK: Versions

    private func v(_ string: String) -> SemanticVersion {
        guard let version = SemanticVersion(string) else {
            XCTFail("unparseable \(string)")
            return SemanticVersion(major: 0, minor: 0, patch: 0)
        }
        return version
    }

    func testParsesVersionsAndTags() {
        XCTAssertEqual(v("1.2.0").description, "1.2.0")
        XCTAssertEqual(v("v1.10.3"), SemanticVersion(major: 1, minor: 10, patch: 3))
        XCTAssertEqual(v("2"), v("2.0.0"))
        XCTAssertEqual(v("1.2"), v("1.2.0"))
        XCTAssertEqual(v("1.3.0-beta.1").prerelease, ["beta", "1"])
        XCTAssertEqual(v("1.3.0+build.7"), v("1.3.0"))
        for bad in ["", "v", "1..2", "1.2.3.4", "a.b.c", "1.2.x", "1.2.3-", "1.2.3-beta..1", " 1.2.3", "1.2.3-bet@", "-1.2.3",
                    "１.２.３", "1234567890.0.0"] {
            XCTAssertNil(SemanticVersion(bad), bad)
        }
    }

    func testOrdersBySemVerPrecedence() {
        XCTAssertGreaterThan(v("1.10.0"), v("1.9.0"))
        XCTAssertGreaterThan(v("1.2.10"), v("1.2.9"))
        XCTAssertGreaterThan(v("2.0.0"), v("1.99.99"))
        XCTAssertGreaterThan(v("v1.3.0"), v("1.2.0"))
        XCTAssertFalse(v("1.2.0") > v("1.2.0"))
        XCTAssertFalse(v("1.2.0") < v("1.2"))
        // Pre-releases sort before their release, then by identifiers.
        let ordered = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2",
                       "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"].map(v)
        for (lower, higher) in zip(ordered, ordered.dropFirst()) {
            XCTAssertLessThan(lower, higher, "\(lower) < \(higher)")
            XCTAssertFalse(higher < lower, "\(higher) < \(lower)")
        }
    }

    // MARK: Release feed

    private func releaseJSON(tag: String = "v1.3.0", draft: Bool = false, prerelease: Bool = false,
                             assets: [[String: Any]]? = nil) -> Data {
        let defaultAssets: [[String: Any]] = [
            ["name": "Glance-1.3.0.dmg.sha256", "size": 64, "state": "uploaded",
             "browser_download_url": "https://github.com/adikondepudi/glance/releases/download/v1.3.0/Glance-1.3.0.dmg.sha256"],
            ["name": "Glance-1.3.0.dmg", "size": 9_876_543, "state": "uploaded",
             "browser_download_url": "https://github.com/adikondepudi/glance/releases/download/v1.3.0/Glance-1.3.0.dmg"],
        ]
        let json: [String: Any] = [
            "tag_name": tag, "draft": draft, "prerelease": prerelease,
            "html_url": "https://github.com/adikondepudi/glance/releases/tag/\(tag)",
            "assets": assets ?? defaultAssets,
        ]
        return try! JSONSerialization.data(withJSONObject: json)
    }

    private func asset(name: String = "Glance-1.3.0.dmg", size: Int = 1000, state: String = "uploaded",
                       url: String = "https://github.com/adikondepudi/glance/releases/download/v1.3.0/Glance-1.3.0.dmg") -> [String: Any] {
        ["name": name, "size": size, "state": state, "browser_download_url": url]
    }

    func testPicksTheVersionedDMGFromTheRelease() throws {
        let release = try XCTUnwrap(ReleaseFeed.parse(releaseJSON(), allowLoopbackHTTP: false))
        XCTAssertEqual(release.version, v("1.3.0"))
        XCTAssertEqual(release.pageURL?.absoluteString, "https://github.com/adikondepudi/glance/releases/tag/v1.3.0")
        XCTAssertEqual(release.asset?.url.lastPathComponent, "Glance-1.3.0.dmg")
        XCTAssertEqual(release.asset?.size, 9_876_543)
        XCTAssertEqual(ReleaseFeed.assetName(for: v("v2.0.1")), "Glance-2.0.1.dmg")
    }

    func testRejectsAssetsItShouldNotInstall() throws {
        let rejected: [String: [[String: Any]]] = [
            "no assets": [],
            "other version": [asset(name: "Glance-1.2.0.dmg")],
            "different case": [asset(name: "glance-1.3.0.dmg")],
            "zip": [asset(name: "Glance-1.3.0.zip")],
            "plain http": [asset(url: "http://github.com/Glance-1.3.0.dmg")],
            "loopback http": [asset(url: "http://localhost:8000/Glance-1.3.0.dmg")],
            "file url": [asset(url: "file:///tmp/Glance-1.3.0.dmg")],
            "empty": [asset(size: 0)],
            "huge": [asset(size: ReleaseFeed.maximumAssetSize + 1)],
            "still uploading": [asset(state: "starter")],
        ]
        for (reason, assets) in rejected {
            let release = try XCTUnwrap(ReleaseFeed.parse(releaseJSON(assets: assets), allowLoopbackHTTP: false), reason)
            XCTAssertNil(release.asset, reason)
            XCTAssertEqual(release.version, v("1.3.0"), reason)
        }
    }

    func testIgnoresDraftsPrereleasesAndGarbage() {
        XCTAssertNil(ReleaseFeed.parse(releaseJSON(draft: true), allowLoopbackHTTP: false))
        XCTAssertNil(ReleaseFeed.parse(releaseJSON(prerelease: true), allowLoopbackHTTP: false))
        XCTAssertNil(ReleaseFeed.parse(releaseJSON(tag: "latest"), allowLoopbackHTTP: false))
        XCTAssertNil(ReleaseFeed.parse(Data("not json".utf8), allowLoopbackHTTP: false))
        XCTAssertNil(ReleaseFeed.parse(Data("{\"message\":\"API rate limit exceeded\"}".utf8), allowLoopbackHTTP: false))
    }

    func testLoopbackHTTPOnlyWhenAllowed() throws {
        let local = asset(url: "http://127.0.0.1:8000/Glance-1.3.0.dmg")
        let release = try XCTUnwrap(ReleaseFeed.parse(releaseJSON(assets: [local]), allowLoopbackHTTP: true))
        XCTAssertEqual(release.asset?.url.absoluteString, "http://127.0.0.1:8000/Glance-1.3.0.dmg")

        let allowed = ["https://github.com/x", "HTTPS://objects.githubusercontent.com/x"]
        let refused = ["http://github.com/x", "http://localhost/x", "file:///x", "ftp://github.com/x", "https:///x", "github.com/x"]
        for string in allowed { XCTAssertTrue(UpdateURLPolicy.isAllowed(URL(string: string)!, allowLoopbackHTTP: false), string) }
        for string in refused { XCTAssertFalse(UpdateURLPolicy.isAllowed(URL(string: string)!, allowLoopbackHTTP: false), string) }
        for string in ["http://localhost:8000/x", "http://127.0.0.1/x", "http://[::1]:8000/x"] {
            XCTAssertTrue(UpdateURLPolicy.isAllowed(URL(string: string)!, allowLoopbackHTTP: true), string)
        }
        for string in ["http://example.com/x", "http://192.168.1.5/x", "http://localhost.example.com/x"] {
            XCTAssertFalse(UpdateURLPolicy.isAllowed(URL(string: string)!, allowLoopbackHTTP: true), string)
        }
    }

    func testDebugFeedOverride() {
        XCTAssertEqual(UpdateFeed.defaultURL.absoluteString, "https://api.github.com/repos/adikondepudi/glance/releases/latest")
        #if DEBUG
        XCTAssertEqual(UpdateFeed.overrideURL(from: "http://localhost:8000/latest.json")?.absoluteString,
                       "http://localhost:8000/latest.json")
        XCTAssertNotNil(UpdateFeed.overrideURL(from: "https://example.com/latest.json"))
        XCTAssertNil(UpdateFeed.overrideURL(from: "http://example.com/latest.json"))
        XCTAssertNil(UpdateFeed.overrideURL(from: ""))
        XCTAssertNil(UpdateFeed.overrideURL(from: nil))
        #endif
    }

    // MARK: Code signing

    func testDeveloperIDRequirementPinsTeamAndIdentifier() throws {
        let requirement = try XCTUnwrap(UpdateSignature.developerIDRequirement(teamID: "AB12CD34EF", identifier: "com.glance.app"))
        XCTAssertEqual(requirement, "anchor apple generic"
                       + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                       + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
                       + " and certificate leaf[subject.OU] = \"AB12CD34EF\""
                       + " and identifier \"com.glance.app\"")
        let diskImage = try XCTUnwrap(UpdateSignature.developerIDRequirement(teamID: "AB12CD34EF", identifier: nil))
        XCTAssertFalse(diskImage.contains("identifier"))
        XCTAssertTrue(requirement.hasPrefix(diskImage))

        // Both compile.
        for string in [requirement, diskImage] {
            var compiled: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(string as CFString, [], &compiled), errSecSuccess, string)
        }
    }

    func testMalformedTeamsNeverReachARequirement() {
        for team in ["", "AB12CD34E", "AB12CD34EFG", "ab12cd34ef", "AB12CD34E\"", "AB\" or tru", "AB12CD34É1", "AB12 CD34E"] {
            XCTAssertFalse(UpdateSignature.isValidTeamID(team), team)
            XCTAssertNil(UpdateSignature.developerIDRequirement(teamID: team, identifier: "com.glance.app"), team)
        }
        XCTAssertNil(UpdateSignature.developerIDRequirement(teamID: "AB12CD34EF", identifier: "com.glance.app\" or anchor apple"))
    }

    /// Test builds aren't Developer ID signed, so they never update themselves.
    @MainActor func testTestHostHasNoDeveloperIDTeam() {
        XCTAssertNil(UpdateInstaller.runningDeveloperIDTeam())
        XCTAssertFalse(UpdateManager.shared.canInstallInPlace)
    }

    // MARK: Install location

    private func facts(_ path: String = "/Applications/Glance.app", directory: Bool = true, readOnly: Bool = false,
                       bundle: Bool = true, contents: Bool = true, parent: Bool = true) -> InstallLocationFacts {
        InstallLocationFacts(bundlePath: path, isDirectory: directory, isOnReadOnlyVolume: readOnly,
                             bundleWritable: bundle, contentsWritable: contents, parentWritable: parent)
    }

    func testInstallLocationEligibility() {
        XCTAssertEqual(InstallEligibility.evaluate(facts()), .eligible)
        XCTAssertEqual(InstallEligibility.evaluate(facts("/Users/me/Applications/glance.app")), .eligible)
        XCTAssertEqual(InstallEligibility.evaluate(facts("/Applications/Glance.app/Contents/MacOS/glance")), .notAnAppBundle)
        XCTAssertEqual(InstallEligibility.evaluate(facts(directory: false)), .notAnAppBundle)
        XCTAssertEqual(InstallEligibility.evaluate(facts("/private/var/folders/x/AppTranslocation/1234/d/Glance.app")), .translocated)
        XCTAssertEqual(InstallEligibility.evaluate(facts("/Volumes/Glance/glance.app", readOnly: true)), .readOnlyVolume)
        XCTAssertEqual(InstallEligibility.evaluate(facts(parent: false)), .notWritable)
        XCTAssertEqual(InstallEligibility.evaluate(facts(bundle: false)), .notWritable)
        XCTAssertEqual(InstallEligibility.evaluate(facts(contents: false)), .notWritable)
    }

    // MARK: Quiet moments

    private func quiet(_ state: BreakState, untilBreak: Int = 900, headsUp: Int = 60, idle: TimeInterval = 300) -> Bool {
        UpdateInstallTiming.isQuietMoment(state: state, secondsUntilBreak: untilBreak, headsUpSeconds: headsUp, systemIdle: idle)
    }

    func testInstallsOnlyWhenTheUserIsAwayAndNothingIsHappening() {
        XCTAssertTrue(quiet(.working))
        XCTAssertTrue(quiet(.idle))
        XCTAssertTrue(quiet(.outsideSchedule))
        XCTAssertFalse(quiet(.onBreak(isLong: false)))
        XCTAssertFalse(quiet(.onBreak(isLong: true)))
        XCTAssertFalse(quiet(.reminding))
        XCTAssertFalse(quiet(.smartPaused(reason: "Meeting")))
        XCTAssertFalse(quiet(.paused), "a relaunch would forget the pause")
    }

    func testWaitsForACoupleOfIdleMinutes() {
        XCTAssertFalse(quiet(.working, idle: 0))
        XCTAssertFalse(quiet(.idle, idle: UpdateInstallTiming.minimumIdle - 1))
        XCTAssertTrue(quiet(.working, idle: UpdateInstallTiming.minimumIdle))
        XCTAssertEqual(UpdateInstallTiming.minimumIdle, 120)
    }

    func testKeepsClearOfTheComingHeadsUp() {
        XCTAssertFalse(quiet(.working, untilBreak: 120, headsUp: 60))
        XCTAssertTrue(quiet(.working, untilBreak: 121, headsUp: 60))
        XCTAssertFalse(quiet(.working, untilBreak: 60, headsUp: 0))
        XCTAssertTrue(quiet(.working, untilBreak: 61, headsUp: 0))
        XCTAssertFalse(quiet(.working, untilBreak: 0, headsUp: 60))
    }

    // MARK: Settings

    /// Off for 1.3.0: users get the notice and one-click Update instead.
    func testAutomaticInstallDefaultsOff() {
        let sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)
        defer { sandbox.restoreAll() }
        UserDefaults.standard.removeObject(forKey: "installUpdatesAutomatically")
        XCTAssertFalse(AppSettings.shared.installUpdatesAutomatically)
        AppSettings.shared.installUpdatesAutomatically = true
        XCTAssertEqual(UserDefaults.standard.object(forKey: "installUpdatesAutomatically") as? Bool, true)
    }

    // MARK: Helper script (dummy bundles in a scratch folder)

    private var scratch: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Spaces, quotes and shell syntax in every path: none of it may run.
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("glanceTests-update \"$(touch PWNED)\" `id` ; \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
        try super.tearDownWithError()
    }

    private func makeBundle(_ name: String, marker: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: url.appendingPathComponent("Contents/marker"))
        return url
    }

    private func marker(_ bundle: URL) -> String? {
        (try? Data(contentsOf: bundle.appendingPathComponent("Contents/marker"))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The pid of a process that has already exited and been reaped.
    private func exitedPID() throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    private func runHelper(target: URL, staged: URL, backup: URL, work: URL) throws -> Int32 {
        let pid = try exitedPID()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.currentDirectoryURL = scratch
        process.arguments = ["-c", UpdateInstaller.helperScript, "glance-update"]
            + UpdateInstaller.helperArguments(pid: pid, target: target, staged: staged, backup: backup,
                                              workDirectory: work, relaunch: false)
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func testHelperSwapsInTheNewAppAndCleansUp() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "old")
        let staged = try makeBundle(".glance-update-1.app", marker: "new")
        let backup = scratch.appendingPathComponent(".glance-old-1.app")
        let work = scratch.appendingPathComponent("glance-update.work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        XCTAssertEqual(try runHelper(target: target, staged: staged, backup: backup, work: work), 0)
        XCTAssertEqual(marker(target), "new")
        for gone in [staged, backup, work] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path), gone.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("PWNED").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), ["Glance $HOME.app"])
    }

    func testHelperLeavesTheOldAppWhenThereIsNothingToSwapIn() throws {
        let target = try makeBundle("Glance.app", marker: "old")
        let staged = scratch.appendingPathComponent(".glance-update-2.app")
        let backup = scratch.appendingPathComponent(".glance-old-2.app")
        let work = scratch.appendingPathComponent("glance-update.work")

        XCTAssertNotEqual(try runHelper(target: target, staged: staged, backup: backup, work: work), 0)
        XCTAssertEqual(marker(target), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testHelperStopsBeforeMovingAnythingIfTheBackupSlotIsTaken() throws {
        let target = try makeBundle("Glance.app", marker: "old")
        let staged = try makeBundle(".glance-update-3.app", marker: "new")
        let backup = scratch.appendingPathComponent(".glance-old-3.app")
        let work = scratch.appendingPathComponent("glance-update.work")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)

        XCTAssertNotEqual(try runHelper(target: target, staged: staged, backup: backup, work: work), 0)
        XCTAssertEqual(marker(target), "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), "never moved into or deleted")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backup.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "the unused update is removed")
    }

    func testHelperRollsBackIfTheNewAppCannotMoveIn() throws {
        let target = try makeBundle("Glance.app", marker: "old")
        // The new app sits in a folder it can't be moved out of, so the
        // second rename fails after the old app has been moved aside.
        let locked = scratch.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let staged = locked.appendingPathComponent(".glance-update-4.app", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let backup = scratch.appendingPathComponent(".glance-old-4.app")
        let work = scratch.appendingPathComponent("glance-update.work")

        XCTAssertNotEqual(try runHelper(target: target, staged: staged, backup: backup, work: work), 0)
        XCTAssertEqual(marker(target), "old", "the old app is back in place")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }
}
