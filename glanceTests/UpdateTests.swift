import XCTest
import Security
@testable import glance

/// The decisions behind self-updating, plus the swap, launch handshake,
/// rollback and helper script run on dummy bundles in a scratch folder.
/// Nothing here downloads, mounts, opens an app or touches /Applications.
final class UpdateTests: XCTestCase {
    private static let settingsKeys = ["installUpdatesAutomatically"]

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
                       bundle: Bool = true, contents: Bool = true, parent: Bool = true,
                       swap: Bool = true) -> InstallLocationFacts {
        InstallLocationFacts(bundlePath: path, isDirectory: directory, isOnReadOnlyVolume: readOnly,
                             bundleWritable: bundle, contentsWritable: contents, parentWritable: parent,
                             supportsSwapRenaming: swap)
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
        XCTAssertEqual(InstallEligibility.evaluate(facts(swap: false)), .noAtomicSwap)
    }

    /// The swap-renaming check must never block updates on an ordinary Mac:
    /// APFS says it can swap, so a writable app there stays eligible.
    func testAnOrdinaryVolumeCanSwapTheAppAtomically() throws {
        let app = try makeBundle("Glance.app", marker: "app")
        XCTAssertEqual(try scratch.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey]).volumeSupportsSwapRenaming, true)
        XCTAssertEqual(UpdateInstaller.installEligibility(of: app), .eligible)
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

    func testAutomaticInstallDefaultsOn() {
        let sandbox = UserDefaultsSandbox()
        sandbox.track(Self.settingsKeys)
        defer { sandbox.restoreAll() }
        UserDefaults.standard.removeObject(forKey: "installUpdatesAutomatically")
        XCTAssertTrue(AppSettings.shared.installUpdatesAutomatically)
        AppSettings.shared.installUpdatesAutomatically = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: "installUpdatesAutomatically") as? Bool, false)
    }

    // MARK: Failed installs

    func testFailedVersionsWaitOrNeedANewerRelease() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        XCTAssertNil(UpdateRetryPolicy.memory(after: .download, of: v("1.3.1"), now: now), "a download just tries again")
        for failure in [UpdateFailure.verification, .install] {
            let memory = try XCTUnwrap(UpdateRetryPolicy.memory(after: failure, of: v("1.3.1"), now: now))
            XCTAssertEqual(memory, FailedUpdate(version: "1.3.1", retryAfter: now + UpdateRetryPolicy.retryDelay))
            XCTAssertFalse(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: memory, now: now + 3600))
            XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: memory, now: now + UpdateRetryPolicy.retryDelay))
            XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.2"), after: memory, now: now), "a newer release")
        }
        XCTAssertGreaterThanOrEqual(UpdateRetryPolicy.retryDelay, 24 * 60 * 60)

        let didNotStart = UpdateRetryPolicy.memoryAfterFailedLaunch(of: v("1.3.1"))
        XCTAssertFalse(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: didNotStart, now: now + 10 * 365 * 86_400))
        XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.4.0"), after: didNotStart, now: now))
        XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: nil, now: now))
    }

    /// A version the helper couldn't even open never ran: it's retried after
    /// the usual wait, not skipped for good like one that ran and failed.
    func testAVersionThatCouldNotBeOpenedIsRetriedLater() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let unopened = UpdateRetryPolicy.memoryAfterRestore(of: v("1.3.1"), opened: false, now: now)
        XCTAssertEqual(unopened, FailedUpdate(version: "1.3.1", retryAfter: now + UpdateRetryPolicy.retryDelay))
        XCTAssertFalse(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: unopened, now: now + 3600))
        XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: unopened, now: now + UpdateRetryPolicy.retryDelay))
        XCTAssertEqual(UpdateRetryPolicy.memoryAfterRestore(of: v("1.3.1"), opened: true, now: now),
                       UpdateRetryPolicy.memoryAfterFailedLaunch(of: v("1.3.1")))

        let handshake = try makeHandshake(["restored"])
        let pending = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                          previousAppPath: "/Applications/.glance-old-1.app", handshakePath: handshake.path)
        XCTAssertTrue(UpdateInstaller.newVersionWasOpened(pending))
        FileManager.default.createFile(atPath: handshake.appendingPathComponent(UpdateInstaller.unopenedMarker).path, contents: nil)
        XCTAssertFalse(UpdateInstaller.newVersionWasOpened(pending))

        // Can't tell (handshake folder gone, or not ours): retried later, not skipped for good.
        func record(handshakePath: String) -> PendingUpdateLaunch {
            PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                previousAppPath: "/Applications/.glance-old-1.app", handshakePath: handshakePath)
        }
        let missing = scratch.appendingPathComponent(UpdateInstaller.workDirectoryPrefix + "gone").path
        XCTAssertFalse(UpdateInstaller.newVersionWasOpened(record(handshakePath: missing)))
        let notOurs = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: notOurs, withIntermediateDirectories: true)
        XCTAssertFalse(UpdateInstaller.newVersionWasOpened(record(handshakePath: notOurs.path)))
    }

    /// A build this Mac can't run is never retried on its own (a newer release
    /// is), shows no failure in the background, and on Update opens the
    /// release page instead.
    func testABuildThisMacCannotRunIsSkippedQuietly() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let memory = try XCTUnwrap(UpdateRetryPolicy.memory(after: .incompatible, of: v("1.3.1"), now: now))
        XCTAssertEqual(memory, FailedUpdate(version: "1.3.1", retryAfter: .distantFuture))
        XCTAssertFalse(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.1"), after: memory, now: now + 10 * 365 * 86_400))
        XCTAssertTrue(UpdateRetryPolicy.mayInstallAutomatically(v("1.3.2"), after: memory, now: now), "a newer release")

        XCTAssertEqual(UpdateRetryPolicy.outcome(of: .incompatible, userInitiated: false), .quiet)
        XCTAssertEqual(UpdateRetryPolicy.outcome(of: .incompatible, userInitiated: true), .openReleasePage)
        XCTAssertEqual(UpdateRetryPolicy.outcome(of: .download, userInitiated: false), .quiet)
        XCTAssertEqual(UpdateRetryPolicy.outcome(of: .download, userInitiated: true), .show)
        for failure in [UpdateFailure.verification, .install] {
            XCTAssertEqual(UpdateRetryPolicy.outcome(of: failure, userInitiated: false), .show)
            XCTAssertEqual(UpdateRetryPolicy.outcome(of: failure, userInitiated: true), .show)
        }
    }

    /// A failure shown this session gives way to a newer release, and to the
    /// same one once its wait is over (without a relaunch), but only for
    /// background installs.
    func testAFailureGivesWayToARetryOnceItsTimeHasCome() {
        func givesWay(_ release: String, failed: String?, automatic: Bool = true, may: Bool) -> Bool {
            UpdateRetryPolicy.failureGivesWay(to: v(release), failed: failed.map(v), installsAutomatically: automatic,
                                              mayInstallAutomatically: may)
        }
        XCTAssertTrue(givesWay("1.3.2", failed: "1.3.1", may: false), "a newer release")
        XCTAssertTrue(givesWay("1.3.1", failed: nil, may: false))
        XCTAssertFalse(givesWay("1.3.1", failed: "1.3.1", may: false), "still waiting")
        XCTAssertTrue(givesWay("1.3.1", failed: "1.3.1", may: true), "the wait is over")
        XCTAssertFalse(givesWay("1.3.1", failed: "1.3.1", automatic: false, may: true), "Update is the user's to click")
    }

    func testRecordsSurviveARelaunch() throws {
        let suite = "glanceTests.updateRecords.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let pending = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                          previousAppPath: "/Applications/.glance-old-1.app", handshakePath: "/tmp/glance-update.1")
        UpdateRecords.setPendingLaunch(pending, in: defaults)
        XCTAssertEqual(UpdateRecords.pendingLaunch(in: defaults), pending)
        let failed = UpdateRetryPolicy.memoryAfterFailedLaunch(of: v("1.3.1"))
        UpdateRecords.setFailedUpdate(failed, in: defaults)
        XCTAssertEqual(UpdateRecords.failedUpdate(in: defaults), failed)

        UpdateRecords.setPendingLaunch(nil, in: defaults)
        UpdateRecords.setFailedUpdate(nil, in: defaults)
        XCTAssertNil(defaults.object(forKey: UpdateRecords.pendingLaunchKey))
        XCTAssertNil(defaults.object(forKey: UpdateRecords.failedUpdateKey))

        defaults.set(Data("garbage".utf8), forKey: UpdateRecords.pendingLaunchKey)
        XCTAssertNil(UpdateRecords.pendingLaunch(in: defaults))

        let staged = StagedUpdateRecord(version: "1.3.1", appPath: "/tmp/glance-update.1/Glance.app",
                                        workDirectoryPath: "/tmp/glance-update.1")
        UpdateRecords.setStagedUpdate(staged, in: defaults)
        XCTAssertEqual(UpdateRecords.stagedUpdate(in: defaults), staged)
        UpdateRecords.setSiblingPaths(["/Applications/.glance-old-1.app"], in: defaults)
        XCTAssertEqual(UpdateRecords.siblingPaths(in: defaults), ["/Applications/.glance-old-1.app"])
        UpdateRecords.setStagedUpdate(nil, in: defaults)
        UpdateRecords.setSiblingPaths([], in: defaults)
        XCTAssertNil(defaults.object(forKey: UpdateRecords.stagedUpdateKey))
        XCTAssertNil(defaults.object(forKey: UpdateRecords.siblingPathsKey))
    }

    /// The launch handshake is a contract between the version that installs
    /// an update and every version after it: the copy being replaced writes
    /// the record and creates the handshake, the new version reads and
    /// renames it. Changing any value here strands copies mid-update — the new
    /// version never confirms and the previous one is put back — and the
    /// version being replaced can't be fixed after it ships. Never change
    /// these; add new names alongside instead.
    func testUpdateHandshakeContractIsPinned() throws {
        XCTAssertEqual(UpdateRecords.pendingLaunchKey, "updatePendingLaunch")
        XCTAssertEqual(UpdateRecords.failedUpdateKey, "updateFailedVersion")
        XCTAssertEqual(UpdateInstaller.HandshakeFile.pending, "pending")
        XCTAssertEqual(UpdateInstaller.HandshakeFile.confirmed, "confirmed")
        XCTAssertEqual(UpdateInstaller.HandshakeFile.rollback, "rollback")
        XCTAssertEqual(UpdateInstaller.HandshakeFile.restoring, "restoring")
        XCTAssertEqual(UpdateInstaller.HandshakeFile.restored, "restored")
        XCTAssertEqual(UpdateInstaller.workDirectoryPrefix, "glance-update.")
        XCTAssertEqual(UpdateInstaller.backupSiblingPrefix, ".glance-old-")
        XCTAssertEqual(UpdateInstaller.stagedSiblingPrefix, ".glance-update-")

        // The record exactly as 1.3.0 writes it.
        let golden = Data(#"{"version":"1.3.1","previousVersion":"1.3.0","appPath":"/Applications/Glance.app","previousAppPath":"/Applications/.glance-old-T.app","handshakePath":"/private/var/folders/ab/T/glance-update.AbCd1234"}"#.utf8)
        let record = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                         previousAppPath: "/Applications/.glance-old-T.app",
                                         handshakePath: "/private/var/folders/ab/T/glance-update.AbCd1234")
        XCTAssertEqual(try JSONDecoder().decode(PendingUpdateLaunch.self, from: golden), record)
        let suite = "glanceTests.updateContract.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        UpdateRecords.setPendingLaunch(record, in: defaults)
        let written = try XCTUnwrap(defaults.data(forKey: "updatePendingLaunch"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: written) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: golden) as? NSDictionary, "same keys, same values")
        defaults.set(golden, forKey: "updatePendingLaunch")
        XCTAssertEqual(UpdateRecords.pendingLaunch(in: defaults), record)

        // A version that didn't start stays skipped by every later version.
        let failedGolden = Data(#"{"version":"1.3.1","retryAfter":63113904000}"#.utf8)
        let failed = UpdateRetryPolicy.memoryAfterFailedLaunch(of: v("1.3.1"))
        XCTAssertEqual(try JSONDecoder().decode(FailedUpdate.self, from: failedGolden), failed)
        UpdateRecords.setFailedUpdate(failed, in: defaults)
        let failedWritten = try XCTUnwrap(defaults.data(forKey: "updateFailedVersion"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: failedWritten) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: failedGolden) as? NSDictionary)
        // …and one that failed otherwise waits, the same for every version.
        let waitingGolden = Data(#"{"version":"1.3.1","retryAfter":800259200}"#.utf8)
        let waiting = UpdateRetryPolicy.memoryAfterRestore(of: v("1.3.1"), opened: false,
                                                           now: Date(timeIntervalSinceReferenceDate: 800_000_000))
        XCTAssertEqual(try JSONDecoder().decode(FailedUpdate.self, from: waitingGolden), waiting)
        UpdateRecords.setFailedUpdate(waiting, in: defaults)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: "updateFailedVersion"))) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: waitingGolden) as? NSDictionary)

        // The hidden copies a swap made, swept by the version after it.
        XCTAssertEqual(UpdateRecords.siblingPathsKey, "updateSiblingPaths")
        let siblingsGolden = Data(#"["/Applications/.glance-update-T.app","/Applications/.glance-old-T.app"]"#.utf8)
        defaults.set(siblingsGolden, forKey: "updateSiblingPaths")
        XCTAssertEqual(UpdateRecords.siblingPaths(in: defaults),
                       ["/Applications/.glance-update-T.app", "/Applications/.glance-old-T.app"])
        UpdateRecords.setSiblingPaths(["/Applications/.glance-old-T.app"], in: defaults)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: "updateSiblingPaths"))) as? [String],
                       ["/Applications/.glance-old-T.app"])

        // How each side reads the record: the new version at the app's path
        // confirms; the previous version back at that path knows it failed;
        // the previous one in its hidden copy, asked to, restores.
        XCTAssertEqual(UpdateLaunchRole.evaluate(record, version: v("1.3.1"), bundlePath: "/Applications/Glance.app",
                                                 restoreRequested: false), .newVersion)
        XCTAssertEqual(UpdateLaunchRole.evaluate(record, version: v("1.3.0"), bundlePath: "/Applications/Glance.app",
                                                 restoreRequested: false), .restoredPrevious)
        XCTAssertEqual(UpdateLaunchRole.evaluate(record, version: v("1.3.0"), bundlePath: "/Applications/.glance-old-T.app",
                                                 restoreRequested: true), .restoringPrevious)

        // The timing every version relies on: confirm after 10 s, well inside
        // the 90 s the version being replaced waits, with 30 s of grace after
        // a rollback claim nobody acted on.
        XCTAssertEqual(UpdateInstaller.launchConfirmationDelay, 10)
        XCTAssertEqual(UpdateInstaller.launchConfirmationWindow, 90)
        XCTAssertEqual(UpdateInstaller.rollbackGrace, 30)
        XCTAssertLessThan(UpdateInstaller.launchConfirmationDelay + UpdateInstaller.rollbackGrace,
                          TimeInterval(UpdateInstaller.launchConfirmationWindow))
    }

    /// Settings migrations wait for a new version's launch to be confirmed:
    /// if the previous version is put back, it finds its settings untouched.
    func testMigrationsWaitForTheLaunchToBeConfirmed() {
        var ran: [String] = []
        let normal = LaunchConfirmationQueue()
        normal.run { ran.append("normal launch") }
        XCTAssertEqual(ran, ["normal launch"], "nothing to confirm: at once")

        ran = []
        let confirming = LaunchConfirmationQueue()
        confirming.hold()
        confirming.run { ran.append("sounds") }
        confirming.run { ran.append("stats") }
        XCTAssertEqual(ran, [])
        confirming.confirmed()
        XCTAssertEqual(ran, ["sounds", "stats"], "in order, once confirmed")
        confirming.run { ran.append("later") }
        XCTAssertEqual(ran, ["sounds", "stats", "later"])
        confirming.confirmed()
        XCTAssertEqual(ran, ["sounds", "stats", "later"], "never twice")

        ran = []
        let rolledBack = LaunchConfirmationQueue()
        rolledBack.hold()
        rolledBack.run { ran.append("sounds") }
        rolledBack.abandon()
        rolledBack.run { ran.append("late") }
        XCTAssertEqual(ran, [], "the previous version is put back: never")
    }

    func testInstallsAStagedUpdateAtLaunchOnlyWhenAllowed() {
        func installs(_ staged: String = "1.3.1", automatic: Bool = true, may: Bool = true, confirming: Bool = false) -> Bool {
            UpdateInstallTiming.installsStagedUpdateAtLaunch(v(staged), currentVersion: v("1.3.0"),
                                                             installsAutomatically: automatic,
                                                             mayInstallAutomatically: may, confirmingLaunch: confirming)
        }
        XCTAssertTrue(installs())
        XCTAssertFalse(installs(automatic: false), "automatic installs off")
        XCTAssertFalse(installs(may: false), "failed recently")
        XCTAssertFalse(installs(confirming: true), "this copy is a new version still confirming")
        XCTAssertFalse(installs("1.3.0"), "not newer than this copy")
        XCTAssertFalse(installs("1.2.9"))
    }

    /// A staged update installs only after a check this session returned
    /// exactly its version: never before the feed answers, and a release the
    /// feed no longer offers (newer one out, or this one withdrawn) goes.
    func testTheFeedDecidesWhetherAStagedUpdateInstalls() {
        func decision(_ feed: String?) -> UpdateInstallTiming.StagedUpdateDecision {
            UpdateInstallTiming.stagedUpdateDecision(staged: v("1.3.1"), feedLatest: feed.map(v))
        }
        XCTAssertEqual(decision(nil), .wait, "feed not reached yet, or unreachable")
        XCTAssertEqual(decision("1.3.1"), .install)
        XCTAssertEqual(decision("v1.3.1"), .install)
        XCTAssertEqual(decision("1.3.2"), .discard, "a newer release replaces it")
        XCTAssertEqual(decision("1.3.0"), .discard, "withdrawn: the feed went back to an older release")
        XCTAssertEqual(decision("1.3.1-beta.1"), .discard)
    }

    /// The feed's answer stands for ten minutes of wall-clock time; no
    /// answer, an older one, or one from the future (clock moved back) is stale.
    func testTheFeedsAnswerExpires() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func fresh(_ age: TimeInterval?) -> Bool {
            UpdateInstallTiming.isFeedAnswerFresh(answeredAt: age.map { now - $0 }, now: now)
        }
        XCTAssertTrue(fresh(0))
        XCTAssertTrue(fresh(UpdateInstallTiming.feedAnswerLifetime))
        XCTAssertFalse(fresh(UpdateInstallTiming.feedAnswerLifetime + 1), "stale")
        XCTAssertFalse(fresh(8 * 60 * 60), "slept overnight")
        XCTAssertFalse(fresh(nil), "no answer yet")
        XCTAssertFalse(fresh(-60), "the clock moved backwards")
        XCTAssertEqual(UpdateInstallTiming.feedAnswerLifetime, 10 * 60)
    }

    /// A staged update installs only from a fresh answer offering exactly its
    /// version; with a stale one it checks first: on Update every time, for an
    /// automatic install at most once per quarter of an hour.
    func testAStagedUpdateInstallsOnlyFromAFreshAnswer() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let interval = UpdateInstallTiming.checkBeforeInstallInterval
        func gate(feed: String? = "1.3.1", age: TimeInterval?, lastCheck: TimeInterval? = nil,
                  user: Bool = false) -> UpdateInstallTiming.InstallGate {
            UpdateInstallTiming.installGate(staged: v("1.3.1"), feedLatest: feed.map(v), answeredAt: age.map { now - $0 },
                                            lastCheckBeforeInstall: lastCheck.map { now - $0 }, userInitiated: user,
                                            now: now)
        }
        XCTAssertEqual(gate(age: 60), .install)
        XCTAssertEqual(gate(age: 60, user: true), .install)
        XCTAssertEqual(gate(feed: "1.3.0", age: 60), .wait, "a fresh answer offers another version")
        XCTAssertEqual(gate(feed: nil, age: nil), .checkFirst, "no answer yet")
        XCTAssertEqual(gate(age: 11 * 60), .checkFirst, "stale: check before installing")
        XCTAssertEqual(gate(age: 11 * 60, lastCheck: 60), .wait, "checked a minute ago: wait")
        XCTAssertEqual(gate(age: 11 * 60, lastCheck: interval - 1), .wait)
        XCTAssertEqual(gate(age: 11 * 60, lastCheck: interval), .checkFirst)
        XCTAssertEqual(gate(age: 11 * 60, lastCheck: -3600), .checkFirst, "the clock moved backwards")
        XCTAssertEqual(gate(age: -60, lastCheck: 60), .wait, "an answer from the future is stale")
        XCTAssertEqual(gate(age: 11 * 60, lastCheck: 60, user: true), .checkFirst, "Update always checks first")
        XCTAssertEqual(interval, 15 * 60)
    }

    func testBackgroundDownloadsStayOffExpensiveAndLowDataNetworks() {
        let background = UpdateInstaller.downloadConfiguration(userInitiated: false)
        XCTAssertFalse(background.allowsExpensiveNetworkAccess)
        XCTAssertFalse(background.allowsConstrainedNetworkAccess)
        let asked = UpdateInstaller.downloadConfiguration(userInitiated: true)
        XCTAssertTrue(asked.allowsExpensiveNetworkAccess)
        XCTAssertTrue(asked.allowsConstrainedNetworkAccess)
    }

    func testOnlyRevocationBlocksAnUpdateNotAnUnreachableRevocationService() {
        for revoked in [errSecCertificateRevoked, errSecCSRevokedNotarization, UpdateSignature.revokedCertificateLegacyStatus] {
            XCTAssertTrue(UpdateSignature.isRevocation(revoked), "\(revoked)")
        }
        for other in [errSecSuccess, errSecIncompleteCertRevocationCheck, errSecCSReqFailed, errSecCSUnsigned, errSecNetworkFailure] {
            XCTAssertFalse(UpdateSignature.isRevocation(other), "\(other)")
        }
    }

    // MARK: Launch roles

    func testWhichCopyIsLaunching() {
        let pending = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                          previousAppPath: "/Applications/.glance-old-1.app", handshakePath: "/tmp/glance-update.1")
        func role(_ version: String, _ path: String, restore: Bool = false, _ record: PendingUpdateLaunch? = pending) -> UpdateLaunchRole {
            UpdateLaunchRole.evaluate(record, version: v(version), bundlePath: path, restoreRequested: restore)
        }
        XCTAssertEqual(role("1.3.1", "/Applications/Glance.app", nil), .none)
        XCTAssertEqual(role("1.3.1", "/Applications/Glance.app"), .newVersion)
        XCTAssertEqual(role("1.3.1", "/Applications/./Glance.app"), .newVersion)
        XCTAssertEqual(role("1.3.0", "/Applications/.glance-old-1.app", restore: true), .restoringPrevious)
        XCTAssertEqual(role("1.3.0", "/Applications/Glance.app"), .restoredPrevious)
        // Without the argument the hidden copy restores nothing; a version or
        // place the record doesn't name is stale.
        XCTAssertEqual(role("1.3.0", "/Applications/.glance-old-1.app"), .stale)
        XCTAssertEqual(role("1.3.1", "/Applications/.glance-old-1.app", restore: true), .stale)
        XCTAssertEqual(role("1.3.2", "/Applications/Glance.app"), .stale)
        XCTAssertEqual(role("1.3.1", "/Users/me/Applications/Glance.app"), .stale)
    }

    // MARK: Dummy bundles in a scratch folder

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

    /// A bundle with a marker file and, given `version`, an Info.plist saying
    /// it's that version of Glance (or of `identifier`).
    @discardableResult
    private func makeBundle(_ name: String, marker: String, version: String? = nil,
                            identifier: String = "com.glance.app", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? scratch).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: url.appendingPathComponent("Contents/marker"))
        if let version {
            let info = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
        }
        return url
    }

    private func marker(_ bundle: URL) -> String? {
        (try? Data(contentsOf: bundle.appendingPathComponent("Contents/marker"))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func setAge(_ url: URL, _ seconds: TimeInterval, now: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: now - seconds], ofItemAtPath: url.path)
    }

    /// An installed 1.3.0 app and a staged 1.3.1 in a work directory.
    private func makeInstall() throws -> (target: URL, staged: StagedUpdate) {
        let target = try makeBundle("Glance $HOME.app", marker: "old", version: "1.3.0")
        let work = scratch.appendingPathComponent(UpdateInstaller.workDirectoryPrefix + "test", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let app = try makeBundle("Glance.app", marker: "new", version: "1.3.1", in: work)
        return (target, StagedUpdate(version: v("1.3.1"), appURL: app, workDirectory: work))
    }

    private var recordedSiblings: [URL] = []

    private func swapIn(_ staged: StagedUpdate, replacing target: URL, canRun: (URL) -> Bool = { _ in true },
                        verify: (URL) -> Bool = { _ in true }) throws -> PendingUpdateLaunch {
        try UpdateInstaller.swapIn(staged, replacing: target, currentVersion: v("1.3.0"), verify: verify, canRun: canRun,
                                   recordSiblings: { self.recordedSiblings += $0 }, token: "T")
    }

    private func path(_ pending: PendingUpdateLaunch, _ file: String) -> String {
        URL(fileURLWithPath: pending.handshakePath).appendingPathComponent(file).path
    }

    private func rename(_ pending: PendingUpdateLaunch, _ from: String, to: String) throws {
        try FileManager.default.moveItem(atPath: path(pending, from), toPath: path(pending, to))
    }

    /// Holds the handshake file's lock the way a running restorer does.
    private func holdLock(_ pending: PendingUpdateLaunch, _ file: String) throws -> Int32 {
        let fd = open(path(pending, file), O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        return fd
    }

    private func restore(_ pending: PendingUpdateLaunch, stopped: inout Int,
                         lockApp: (URL) -> BundleLock? = { url in
                             let lock = BundleLock(bundleURL: url)
                             return lock.lockExclusive() ? lock : nil
                         }) -> UpdateInstaller.RestoreOutcome {
        UpdateInstaller.restorePrevious(pending, stopNewVersion: { stopped += 1 }, lockApp: lockApp)
    }

    // MARK: Swap

    func testSwapPutsTheUpdateInPlaceAndKeepsThePreviousVersionHidden() throws {
        let (target, staged) = try makeInstall()
        var verified: [String] = []
        let pending = try swapIn(staged, replacing: target, verify: { copy in
            XCTAssertEqual(self.marker(copy), "new")
            verified.append(copy.path == staged.appURL.path ? "staged"
                            : copy.deletingLastPathComponent().path == target.deletingLastPathComponent().path
                            ? "beside the app" : copy.path)
            return true
        })

        XCTAssertEqual(verified, ["staged", "beside the app"],
                       "the staged copy is checked first, and the copy beside the app right before the swap")
        XCTAssertEqual(marker(target), "new")
        let previous = scratch.appendingPathComponent(".glance-old-T.app")
        XCTAssertEqual(marker(previous), "old")
        XCTAssertEqual(pending, PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: target.path,
                                                    previousAppPath: previous.path, handshakePath: staged.workDirectory.path))
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("pending")))
        XCTAssertFalse(exists(staged.appURL), "the staged copy is gone once it's in place")
        XCTAssertFalse(exists(scratch.appendingPathComponent(".glance-update-T.app")))
        XCTAssertEqual(recordedSiblings.map(\.lastPathComponent), [".glance-update-T.app", ".glance-old-T.app"],
                       "both hidden paths are recorded for the leftover sweep")
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))
    }

    func testSwapChangesNothingIfTheCopyBesideTheAppFailsVerification() throws {
        let (target, staged) = try makeInstall()
        XCTAssertThrowsError(try swapIn(staged, replacing: target, verify: { $0.path == staged.appURL.path })) { error in
            XCTAssertEqual(error as? UpdateFailure, .verification)
        }
        XCTAssertEqual(marker(target), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted(),
                       ["Glance $HOME.app", staged.workDirectory.lastPathComponent].sorted())
    }

    func testSwapChangesNothingWhenTheAppIsMissing() throws {
        let (_, staged) = try makeInstall()
        let missing = scratch.appendingPathComponent("Missing.app")
        XCTAssertThrowsError(try swapIn(staged, replacing: missing)) { error in
            XCTAssertEqual(error as? UpdateFailure, .install)
        }
        XCTAssertFalse(exists(missing))
        XCTAssertEqual(marker(staged.appURL), "new")
    }

    /// Someone installed another Glance (say a newer one with Homebrew) while
    /// this one ran: the older staged build must not go over it.
    func testSwapLeavesADifferentCopyOfGlanceAlone() throws {
        for (version, identifier) in [("1.4.0", "com.glance.app"), ("1.2.0", "com.glance.app"), ("1.3.0", "com.example.other")] {
            let (target, staged) = try makeInstall()
            try FileManager.default.removeItem(at: target)
            try makeBundle(target.lastPathComponent, marker: "replaced", version: version, identifier: identifier)
            XCTAssertThrowsError(try swapIn(staged, replacing: target)) { error in
                XCTAssertTrue(error is UpdateInstaller.AppReplacedError, "\(version) \(identifier)")
            }
            XCTAssertEqual(marker(target), "replaced")
            XCTAssertFalse(exists(scratch.appendingPathComponent(".glance-update-T.app")))
            XCTAssertFalse(exists(scratch.appendingPathComponent(".glance-old-T.app")))
            try FileManager.default.removeItem(at: target)
            try FileManager.default.removeItem(at: staged.workDirectory)
        }
    }

    /// A staged copy cleared from the caches folder (or damaged) says nothing
    /// about the update: the swap is refused before anything changes, so it's
    /// downloaded again instead of counting as a failure.
    func testAMissingOrDamagedStagedCopyIsDownloadedAgain() throws {
        let intact: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }
        for damage in ["missing", "partial", "damaged"] {
            let (target, staged) = try makeInstall()
            var verify = intact
            switch damage {
            case "missing": try FileManager.default.removeItem(at: staged.appURL)
            case "partial": try FileManager.default.removeItem(at: staged.appURL.appendingPathComponent("Contents/Info.plist"))
            default: verify = { $0.path != staged.appURL.path }
            }
            recordedSiblings = []
            XCTAssertThrowsError(try swapIn(staged, replacing: target, verify: verify)) { error in
                XCTAssertTrue(error is UpdateInstaller.StagedCopyUnusableError, damage)
            }
            XCTAssertEqual(marker(target), "old", damage)
            XCTAssertFalse(exists(staged.workDirectory.appendingPathComponent("pending")), "no handshake: \(damage)")
            XCTAssertEqual(recordedSiblings, [], damage)
            XCTAssertFalse(exists(scratch.appendingPathComponent(".glance-update-T.app")), damage)
            try FileManager.default.removeItem(at: target)
            try FileManager.default.removeItem(at: staged.workDirectory)
        }
    }

    /// A build that needs a newer macOS, or lacks this Mac's architecture, is
    /// refused before the swap with nothing changed.
    func testRefusesABuildThisMacCannotRun() throws {
        let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 1)
        let arm = NSBundleExecutableArchitectureARM64, intel = NSBundleExecutableArchitectureX86_64
        func canRun(_ minimum: String?, _ architectures: [Int] = [arm, intel], machine: Int = arm) -> Bool {
            UpdateCompatibility.canRun(minimumSystemVersion: minimum, architectures: architectures, on: macOS14,
                                       machineArchitecture: machine)
        }
        XCTAssertTrue(canRun("14.0"))
        XCTAssertTrue(canRun("14.2.1"))
        XCTAssertTrue(canRun("13"))
        XCTAssertTrue(canRun(nil), "no minimum")
        XCTAssertFalse(canRun("14.3"))
        XCTAssertFalse(canRun("15.0"))
        XCTAssertFalse(canRun("14.2.2"))
        XCTAssertFalse(canRun("garbage"), "a minimum that can't be read refuses")
        XCTAssertFalse(canRun(""))
        XCTAssertTrue(canRun("14.0", [arm], machine: arm))
        XCTAssertFalse(canRun("14.0", [arm], machine: intel), "Apple silicon only, on an Intel Mac")
        XCTAssertFalse(canRun("14.0", [intel], machine: arm), "Intel only would need Rosetta")
        XCTAssertFalse(canRun("14.0", [], machine: arm))

        // Real bundles: this test host's own executable runs here.
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        func bundle(_ name: String, minimum: String?, withExecutable: Bool = true) throws -> URL {
            let url = try makeBundle(name, marker: "new")
            var info = ["CFBundleIdentifier": "com.glance.app", "CFBundleShortVersionString": "1.3.1",
                        "CFBundleExecutable": "glance", "CFBundlePackageType": "APPL"]
            info["LSMinimumSystemVersion"] = minimum
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
            if withExecutable {
                try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: executable, to: url.appendingPathComponent("Contents/MacOS/glance"))
            }
            return url
        }
        XCTAssertTrue(UpdateInstaller.canRunOnThisMac(Bundle.main.bundleURL))
        XCTAssertTrue(UpdateInstaller.canRunOnThisMac(try bundle("Fits.app", minimum: "14.0")))
        XCTAssertTrue(UpdateInstaller.canRunOnThisMac(try bundle("NoMinimum.app", minimum: nil)))
        XCTAssertFalse(UpdateInstaller.canRunOnThisMac(try bundle("Future.app", minimum: "99.0")))
        XCTAssertFalse(UpdateInstaller.canRunOnThisMac(try bundle("NoExecutable.app", minimum: "14.0", withExecutable: false)))

        let (target, staged) = try makeInstall()
        recordedSiblings = []
        XCTAssertThrowsError(try swapIn(staged, replacing: target, canRun: { _ in false })) { error in
            XCTAssertEqual(error as? UpdateFailure, .incompatible)
        }
        XCTAssertEqual(marker(target), "old")
        XCTAssertEqual(marker(staged.appURL), "new")
        XCTAssertEqual(recordedSiblings, [])
        XCTAssertFalse(exists(staged.workDirectory.appendingPathComponent("pending")))
    }

    func testUndoingASwapPutsThePreviousVersionBack() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        XCTAssertTrue(UpdateInstaller.undoSwap(pending))
        XCTAssertEqual(marker(target), "old")
        XCTAssertFalse(exists(URL(fileURLWithPath: pending.previousAppPath)))
    }

    // MARK: Launch handshake

    func testTheNewVersionConfirmsAndDeletesThePreviousOne() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .confirmed)
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("confirmed")))
        XCTAssertFalse(exists(staged.workDirectory.appendingPathComponent("pending")))
        XCTAssertFalse(exists(URL(fileURLWithPath: pending.previousAppPath)))
        XCTAssertEqual(marker(target), "new")
        // Confirming again (say at quit) changes nothing.
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .confirmed)
    }

    /// The helper claimed a rollback but the restore never happened (the
    /// hidden copy didn't run, logout, helper killed): the new version waits
    /// out the grace period, then keeps itself — it doesn't quit at every launch.
    func testTheNewVersionWaitsOutARollbackClaimThenKeepsItself() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "rollback")

        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .waiting)
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "old", "kept for the restore")
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: true), .confirmed)
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("confirmed")))
        XCTAssertFalse(exists(staged.workDirectory.appendingPathComponent("rollback")))
        XCTAssertFalse(exists(URL(fileURLWithPath: pending.previousAppPath)))

        // A restorer that turns up now finds nothing to claim.
        var stopped = 0
        XCTAssertEqual(restore(pending, stopped: &stopped), .notNeeded)
        XCTAssertEqual(stopped, 0)
        XCTAssertEqual(marker(target), "new")
    }

    func testTheNewVersionWaitsWhileThePreviousOneRestoresItself() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "restoring")
        let restorer = try holdLock(pending, "restoring")

        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: true), .waiting, "however long it has waited")
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "old")

        // The restorer died before swapping: its lock is free and this
        // version is still in place, so it keeps itself.
        close(restorer)
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .confirmed)
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("confirmed")))
        XCTAssertFalse(exists(URL(fileURLWithPath: pending.previousAppPath)))
        XCTAssertEqual(marker(target), "new")
    }

    func testTheNewVersionQuitsOnceThePreviousOneIsBack() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "restored")
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: true), .restored)
        XCTAssertTrue(exists(URL(fileURLWithPath: pending.previousAppPath)), "deleted by the restored version")

        // The restorer swapped, then died before marking it: not in place any more.
        try rename(pending, "restored", to: "restoring")
        XCTAssertTrue(UpdateInstaller.exchange(URL(fileURLWithPath: pending.previousAppPath), target))
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: true), .restored)
        XCTAssertEqual(marker(target), "old")
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "new")
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("restoring")))
    }

    func testAMissingHandshakeStillConfirms() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try FileManager.default.removeItem(at: staged.workDirectory)
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .confirmed)
        XCTAssertFalse(exists(URL(fileURLWithPath: pending.previousAppPath)))
    }

    func testThePreviousVersionPutsItselfBack() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "rollback")
        var stopped = 0
        var lockedWhileSwapping = false
        XCTAssertEqual(restore(pending, stopped: &stopped, lockApp: { url in
            let lock = BundleLock(bundleURL: url)
            lockedWhileSwapping = lock.lockExclusive() && !BundleLock(bundleURL: url).lockShared()
            return lock
        }), .restored)

        XCTAssertEqual(stopped, 1, "a hung new version is stopped first")
        XCTAssertTrue(lockedWhileSwapping, "the restore holds the bundle lock like a swap")
        XCTAssertEqual(marker(target), "old")
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "new", "deleted by the restored version")
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("restored")))
        XCTAssertFalse(exists(staged.workDirectory.appendingPathComponent("restoring")))
        XCTAssertTrue(BundleLock(bundleURL: target).lockShared(), "lock released")
        XCTAssertEqual(UpdateLaunchRole.evaluate(pending, version: v("1.3.0"), bundlePath: target.path, restoreRequested: false),
                       .restoredPrevious)
    }

    func testAFailedRestoreHandsTheHandshakeBackToTheNewVersion() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        let work = staged.workDirectory
        try rename(pending, "pending", to: "rollback")
        try FileManager.default.removeItem(atPath: pending.previousAppPath)
        var stopped = 0
        XCTAssertEqual(restore(pending, stopped: &stopped), .notNeeded)
        XCTAssertEqual(stopped, 0, "nothing to put back, so the new version keeps running")
        XCTAssertEqual(marker(target), "new")
        XCTAssertTrue(exists(work.appendingPathComponent("pending")))
        XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: false), .confirmed)
    }

    func testTheRestoreNeverSwapsUnderAnotherRunningCopy() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "rollback")
        // Another account is running the new version from this bundle.
        let otherAccount = BundleLock(bundleURL: target)
        XCTAssertTrue(otherAccount.lockShared())
        var stopped = 0
        XCTAssertEqual(restore(pending, stopped: &stopped), .handedBack, "reopens the new version it stopped")
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(marker(target), "new")
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "old")
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("pending")))
        otherAccount.release()
    }

    func testTheRestoreLeavesADifferentCopyOfGlanceAlone() throws {
        let (target, staged) = try makeInstall()
        let pending = try swapIn(staged, replacing: target)
        try rename(pending, "pending", to: "rollback")
        try FileManager.default.removeItem(at: target)
        try makeBundle(target.lastPathComponent, marker: "homebrew", version: "1.4.0")
        var stopped = 0
        XCTAssertEqual(restore(pending, stopped: &stopped), .notNeeded)
        XCTAssertEqual(stopped, 0, "the copy installed meanwhile keeps running")
        XCTAssertEqual(marker(target), "homebrew")
        XCTAssertTrue(exists(staged.workDirectory.appendingPathComponent("pending")))
        XCTAssertEqual(marker(URL(fileURLWithPath: pending.previousAppPath)), "old")
    }

    func testADamagedRecordNeverDeletesAnythingElse() throws {
        let precious = try makeBundle("Precious.app", marker: "keep", version: "1.3.0")
        let elsewhere = scratch.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let hiddenElsewhere = try makeBundle(".glance-old-X.app", marker: "keep", in: elsewhere)
        let handshake = scratch.appendingPathComponent(UpdateInstaller.workDirectoryPrefix + "d", isDirectory: true)
        try FileManager.default.createDirectory(at: handshake, withIntermediateDirectories: true)
        for path in [precious.path, hiddenElsewhere.path, scratch.path, scratch.appendingPathComponent(".glance-old-X").path] {
            FileManager.default.createFile(atPath: handshake.appendingPathComponent("rollback").path, contents: nil)
            let pending = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0",
                                              appPath: scratch.appendingPathComponent("Glance.app").path,
                                              previousAppPath: path, handshakePath: handshake.path)
            XCTAssertFalse(UpdateInstaller.isPreviousCopy(pending), path)
            UpdateInstaller.removePreviousCopy(pending)
            var stopped = 0
            XCTAssertEqual(restore(pending, stopped: &stopped), .notNeeded)
            XCTAssertEqual(stopped, 0)
            XCTAssertEqual(UpdateInstaller.confirmLaunch(pending, reclaimRollback: true), .confirmed)
            XCTAssertFalse(UpdateInstaller.undoSwap(pending))
        }
        XCTAssertEqual(marker(precious), "keep")
        XCTAssertEqual(marker(hiddenElsewhere), "keep")
    }

    // MARK: Leftovers and staged updates

    func testTemporaryLeftoverSweepSkipsRecentAndNeededWorkDirectories() throws {
        let now = Date()
        let temporary = scratch.appendingPathComponent("T", isDirectory: true)
        func work(_ name: String) throws -> URL {
            let url = temporary.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let stale = try work("glance-update.x")
        let handshake = try work("glance-update.y")
        let staged = try work("glance-update.s")
        let recent = try work("glance-update.z")
        let other = try work("something-else")
        for url in [stale, handshake, staged, other] { try setAge(url, UpdateInstaller.leftoverAge + 60, now: now) }
        try setAge(recent, 60, now: now)

        UpdateInstaller.removeTemporaryLeftovers(keeping: [handshake.path, staged.path], now: now, in: temporary)

        XCTAssertFalse(exists(stale))
        for kept in [handshake, staged, recent, other] { XCTAssertTrue(exists(kept), kept.lastPathComponent) }
    }

    /// Only hidden copies a swap recorded are removed: the app's folder (maybe
    /// Desktop or Downloads) is never listed.
    func testSiblingSweepRemovesOnlyRecordedCopies() throws {
        let now = Date()
        let apps = scratch.appendingPathComponent("Applications", isDirectory: true)
        let app = try makeBundle("Glance.app", marker: "app", in: apps)
        let staleStaged = try makeBundle(".glance-update-a.app", marker: "", in: apps)
        let pendingPrevious = try makeBundle(".glance-old-b.app", marker: "", in: apps)
        let recent = try makeBundle(".glance-old-c.app", marker: "", in: apps)
        let unrecorded = try makeBundle(".glance-old-d.app", marker: "", in: apps)
        let unrelated = try makeBundle("Other.app", marker: "", in: apps)
        let elsewhere = try makeBundle(".glance-old-e.app", marker: "", in: scratch)
        let missing = apps.appendingPathComponent(".glance-old-f.app")
        for url in [app, staleStaged, pendingPrevious, unrecorded, unrelated, elsewhere] {
            try setAge(url, UpdateInstaller.leftoverAge + 60, now: now)
        }
        try setAge(recent, 60, now: now)
        let recorded = [staleStaged, pendingPrevious, recent, unrelated, elsewhere, missing, app].map(\.path)

        let remaining = UpdateInstaller.removeSiblingLeftovers(recorded, of: app, keeping: [pendingPrevious.path], now: now)

        XCTAssertFalse(exists(staleStaged))
        for kept in [app, pendingPrevious, recent, unrecorded, unrelated, elsewhere] {
            XCTAssertTrue(exists(kept), kept.lastPathComponent)
        }
        XCTAssertEqual(remaining, [pendingPrevious.path, recent.path],
                       "still there and still ours; gone, foreign or the app itself are forgotten")

        // Never the copy that's running, whatever its name.
        XCTAssertEqual(UpdateInstaller.removeSiblingLeftovers([pendingPrevious.path, recent.path], of: pendingPrevious,
                                                              keeping: [], now: now + 3600),
                       [pendingPrevious.path])
        XCTAssertTrue(exists(pendingPrevious))
        XCTAssertFalse(exists(recent))
    }

    func testAStagedUpdateRecordOnlyNamesGlancesOwnWorkDirectory() throws {
        let temporary = scratch.appendingPathComponent("T", isDirectory: true)
        let work = temporary.appendingPathComponent("glance-update.s", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let app = try makeBundle("Glance.app", marker: "new", version: "1.3.1", in: work)
        let record = StagedUpdate(version: v("1.3.1"), appURL: app, workDirectory: work).record
        let found = try XCTUnwrap(UpdateInstaller.stagedUpdate(from: record, in: temporary))
        XCTAssertEqual(found.version, v("1.3.1"))
        XCTAssertEqual(found.appURL.path, app.path)
        XCTAssertEqual(found.workDirectory.path, work.path)
        XCTAssertEqual(found.record, record)

        let elsewhere = scratch.appendingPathComponent("glance-update.e", isDirectory: true)
        try makeBundle("Glance.app", marker: "", in: elsewhere)
        let unprefixed = temporary.appendingPathComponent("other", isDirectory: true)
        try makeBundle("Glance.app", marker: "", in: unprefixed)
        try makeBundle("Other.app", marker: "", in: work)
        let refused = [
            StagedUpdateRecord(version: "garbage", appPath: app.path, workDirectoryPath: work.path),
            StagedUpdateRecord(version: "1.3.1", appPath: elsewhere.appendingPathComponent("Glance.app").path,
                               workDirectoryPath: elsewhere.path),
            StagedUpdateRecord(version: "1.3.1", appPath: unprefixed.appendingPathComponent("Glance.app").path,
                               workDirectoryPath: unprefixed.path),
            StagedUpdateRecord(version: "1.3.1", appPath: work.appendingPathComponent("Other.app").path,
                               workDirectoryPath: work.path),
            StagedUpdateRecord(version: "1.3.1", appPath: scratch.path, workDirectoryPath: work.path),
        ]
        for record in refused {
            XCTAssertNil(UpdateInstaller.stagedUpdate(from: record, in: temporary), record.appPath)
        }
        // Cleared away (say by a restart): fall back to downloading again.
        try FileManager.default.removeItem(at: app)
        XCTAssertNil(UpdateInstaller.stagedUpdate(from: record, in: temporary))
    }

    /// Updates wait in ~/Library/Caches/com.glance.app, which macOS doesn't
    /// sweep after three days like $TMPDIR; leftovers are looked for in both.
    func testUpdatesAreStagedInTheCachesFolder() throws {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let staging = caches.appendingPathComponent("com.glance.app", isDirectory: true)
        XCTAssertEqual(UpdateInstaller.stagingDirectory.standardizedFileURL.path, staging.standardizedFileURL.path)
        XCTAssertEqual(UpdateInstaller.leftoverDirectories.map { $0.standardizedFileURL.path },
                       [staging.standardizedFileURL.path,
                        URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path])

        let work = try UpdateInstaller.makeWorkDirectory()
        defer { UpdateInstaller.removeWorkDirectory(work) }
        XCTAssertEqual(work.deletingLastPathComponent().standardizedFileURL.path, staging.standardizedFileURL.path)
        XCTAssertTrue(work.lastPathComponent.hasPrefix(UpdateInstaller.workDirectoryPrefix))
        let permissions = try FileManager.default.attributesOfItem(atPath: work.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)

        // A staged update is only ever looked for there.
        let app = try makeBundle("Glance.app", marker: "new", version: "1.3.1", in: work)
        let record = StagedUpdate(version: v("1.3.1"), appURL: app, workDirectory: work).record
        XCTAssertEqual(UpdateInstaller.stagedUpdate(from: record)?.appURL.path, app.path)
        let elsewhere = scratch.appendingPathComponent(UpdateInstaller.workDirectoryPrefix + "t", isDirectory: true)
        let moved = try makeBundle("Glance.app", marker: "new", version: "1.3.1", in: elsewhere)
        XCTAssertNil(UpdateInstaller.stagedUpdate(from: StagedUpdate(version: v("1.3.1"), appURL: moved,
                                                                     workDirectory: elsewhere).record))
    }

    // MARK: Bundle lock

    func testNoSwapWhileAnotherCopyRunsFromTheBundle() throws {
        let bundle = try makeBundle("Glance.app", marker: "app")
        let otherAccount = BundleLock(bundleURL: bundle)
        let this = BundleLock(bundleURL: bundle)
        XCTAssertTrue(otherAccount.lockShared())
        XCTAssertTrue(this.lockShared(), "copies run side by side")
        XCTAssertFalse(this.upgradeToExclusive())
        XCTAssertFalse(BundleLock(bundleURL: bundle).lockExclusive(), "nor a restore")

        otherAccount.release()
        XCTAssertTrue(this.upgradeToExclusive())
        XCTAssertFalse(BundleLock(bundleURL: bundle).lockShared(), "nothing starts mid-swap")
        XCTAssertFalse(BundleLock(bundleURL: bundle).lockExclusive())
        this.release()
        XCTAssertTrue(otherAccount.lockShared())
        XCTAssertFalse(BundleLock(bundleURL: scratch.appendingPathComponent("Missing.app")).lockShared())
    }

    // MARK: Helper script

    /// The pid of a process that has already exited and been reaped.
    private func exitedPID() throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    /// Stands in for /usr/bin/open: logs each call's arguments as one line,
    /// and fails its first `failures` calls.
    private func makeOpener(failures: Int = 0) throws -> URL {
        let opener = scratch.appendingPathComponent("open")
        try? FileManager.default.removeItem(at: scratch.appendingPathComponent("open-count"))
        let script = """
            #!/bin/sh
            dir=$(dirname "$0")
            printf '%s\\n' "$*" >> "$dir/opened.log"
            printf x >> "$dir/open-count"
            [ $(( $(/usr/bin/wc -c < "$dir/open-count") )) -gt \(failures) ]

            """
        try Data(script.utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        return opener
    }

    /// A hidden previous copy whose executable logs how it was run.
    private func makePreviousCopy(_ name: String) throws -> (bundle: URL, executable: URL) {
        let bundle = try makeBundle(name, marker: "old")
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let executable = macOS.appendingPathComponent("glance")
        try Data("#!/bin/sh\nprintf 'restorer %s\\n' \"$*\" >> \"$(dirname \"$0\")/../../../opened.log\"\n".utf8)
            .write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (bundle, executable)
    }

    private func opened() -> [String] {
        let log = (try? String(contentsOf: scratch.appendingPathComponent("opened.log"), encoding: .utf8)) ?? ""
        return log.split(separator: "\n").map(String.init)
    }

    private func runHelper(target: URL, restorer: URL?, handshake: URL, watch: Bool, window: Int = 0,
                           pid: pid_t? = nil, openFailures: Int = 0, openRetrySpacing: Int = 0) throws -> Int32 {
        let pid = try pid ?? exitedPID()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.currentDirectoryURL = scratch
        process.arguments = ["-c", UpdateInstaller.helperScript, "glance-update"]
            + UpdateInstaller.helperArguments(pid: pid, opener: try makeOpener(failures: openFailures).path, target: target,
                                              restorer: restorer, handshake: handshake, watch: watch, window: window,
                                              quitTimeout: 0, openRetrySpacing: openRetrySpacing)
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func makeHandshake(_ files: [String], name: String = "h") throws -> URL {
        let handshake = scratch.appendingPathComponent(UpdateInstaller.workDirectoryPrefix + name, isDirectory: true)
        try FileManager.default.createDirectory(at: handshake, withIntermediateDirectories: true)
        for file in files { FileManager.default.createFile(atPath: handshake.appendingPathComponent(file).path, contents: nil) }
        return handshake
    }

    func testTheRestorerIsThePreviousCopysOwnExecutable() {
        let pending = PendingUpdateLaunch(version: "1.3.1", previousVersion: "1.3.0", appPath: "/Applications/Glance.app",
                                          previousAppPath: "/Applications/.glance-old-1.app", handshakePath: "/tmp/glance-update.1")
        XCTAssertEqual(UpdateInstaller.restorer(for: pending, executableName: "glance").path,
                       "/Applications/.glance-old-1.app/Contents/MacOS/glance")
    }

    func testHelperOpensTheNewVersionAndStopsOnceItConfirms() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-1.app")
        let handshake = try makeHandshake(["confirmed"])

        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true), 0)
        XCTAssertEqual(opened(), ["-n -g \(target.path)"], "a new instance, even if the one that quit is still listed")
        XCTAssertFalse(exists(handshake))
        XCTAssertEqual(marker(target), "new")
        XCTAssertEqual(marker(previous.bundle), "old", "the helper never touches a bundle")
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))
    }

    func testHelperRunsThePreviousVersionIfTheNewOneNeverConfirms() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-2.app")
        let handshake = try makeHandshake(["pending"])

        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true), 2)
        XCTAssertEqual(opened(), ["-n -g \(target.path)", "restorer \(UpdateInstaller.restoreArgument)"],
                       "the hidden copy's executable runs directly, not through LaunchServices")
        XCTAssertTrue(exists(handshake.appendingPathComponent("rollback")))
        XCTAssertFalse(exists(handshake.appendingPathComponent("pending")))
        XCTAssertEqual(marker(target), "new", "the previous version swaps itself back, not the helper")
        XCTAssertEqual(marker(previous.bundle), "old")
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))
    }

    func testHelperLosesTheRaceToAConfirmationGracefully() throws {
        let target = try makeBundle("Glance.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-3.app")
        // The new version took `pending` between the helper's last look and its claim.
        let handshake = try makeHandshake([])

        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true), 0)
        XCTAssertEqual(opened(), ["-n -g \(target.path)"])
        XCTAssertFalse(exists(handshake.appendingPathComponent("rollback")))
    }

    /// `open` failed every time and nothing runs from the app: the new version
    /// never ran, so there's nothing to wait 90 seconds for. The previous
    /// version is put back at once and the attempt marked unopened, so it's
    /// retried later rather than skipped.
    func testHelperPutsThePreviousVersionBackAtOnceIfTheNewOneWontOpen() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-4.app")
        let handshake = try makeHandshake(["pending"])
        let started = Date()

        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true,
                                     window: 60, openFailures: 1000), 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 30, "no wait for a confirmation that can't come")
        XCTAssertEqual(opened(), Array(repeating: "-n -g \(target.path)", count: UpdateInstaller.openAttempts)
                       + ["restorer \(UpdateInstaller.restoreArgument)"])
        XCTAssertTrue(exists(handshake.appendingPathComponent("rollback")))
        XCTAssertTrue(exists(handshake.appendingPathComponent(UpdateInstaller.unopenedMarker)))
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))

        // Without watching (reopening a restored copy) there's nothing to restore.
        let restored = try makeHandshake(["restored"], name: "r")
        XCTAssertEqual(try runHelper(target: target, restorer: nil, handshake: restored, watch: false, openFailures: 1000), 1)
        XCTAssertFalse(exists(restored.appendingPathComponent(UpdateInstaller.unopenedMarker)))
        XCTAssertEqual(UpdateInstaller.openAttempts * UpdateInstaller.openRetrySpacing, 30, "about 30 seconds of tries")
    }

    /// A transient `open` failure is retried, not taken as a broken release.
    func testHelperRetriesAnOpenThatFailsOnce() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-5.app")
        let handshake = try makeHandshake(["confirmed"])

        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true,
                                     openFailures: 1), 0)
        XCTAssertEqual(opened(), ["-n -g \(target.path)", "-n -g \(target.path)"])
        XCTAssertFalse(exists(handshake), "confirmed: the helper cleaned up")
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))
    }

    /// `open` reported a failure but the app runs anyway: that counts as
    /// opened (no second instance, no `unopened`), and the usual wait for the
    /// confirmation decides.
    func testHelperCountsTheAppRunningAsOpenedWhateverOpenSays() throws {
        let target = try makeBundle("Glance $HOME.app", marker: "new")
        let previous = try makePreviousCopy(".glance-old-6.app")
        let handshake = try makeHandshake(["pending"])
        // A process whose command line is the app's executable, as LaunchServices starts it.
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/bash")
        app.arguments = ["-c", "exec -a \"$0\" /bin/sleep 600", target.appendingPathComponent("Contents/MacOS/glance").path]
        try app.run()
        defer { if app.isRunning { app.terminate() } }

        // A second's spacing leaves bash ample time to exec.
        XCTAssertEqual(try runHelper(target: target, restorer: previous.executable, handshake: handshake, watch: true,
                                     openFailures: 1000, openRetrySpacing: 1), 2)
        XCTAssertEqual(opened(), ["-n -g \(target.path)", "restorer \(UpdateInstaller.restoreArgument)"],
                       "one open, then the usual wait and rollback")
        XCTAssertTrue(exists(handshake.appendingPathComponent("rollback")))
        XCTAssertFalse(exists(handshake.appendingPathComponent(UpdateInstaller.unopenedMarker)))
        XCTAssertFalse(exists(scratch.appendingPathComponent("PWNED")))
    }

    /// A copy that won't quit is stopped (SIGKILL) instead of stranding the
    /// update: the helper goes on to open the new version.
    func testHelperStopsACopyThatWontQuit() throws {
        let target = try makeBundle("Glance.app", marker: "new")
        let handshake = try makeHandshake(["confirmed"])
        let stuck = Process()
        stuck.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stuck.arguments = ["600"]
        try stuck.run()
        defer { if stuck.isRunning { stuck.terminate() } }

        XCTAssertEqual(try runHelper(target: target, restorer: nil, handshake: handshake, watch: true,
                                     pid: stuck.processIdentifier), 0)
        stuck.waitUntilExit()
        XCTAssertEqual(stuck.terminationReason, .uncaughtSignal)
        XCTAssertEqual(stuck.terminationStatus, SIGKILL)
        XCTAssertEqual(opened(), ["-n -g \(target.path)"])
    }

    func testHelperOnlyOpensWhenNotWatching() throws {
        let target = try makeBundle("Glance.app", marker: "old")
        let handshake = try makeHandshake(["restored"])

        XCTAssertEqual(try runHelper(target: target, restorer: nil, handshake: handshake, watch: false), 0)
        XCTAssertEqual(opened(), ["-n -g \(target.path)"])
        XCTAssertTrue(exists(handshake.appendingPathComponent("restored")))
    }
}
