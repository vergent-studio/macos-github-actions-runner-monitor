import Foundation
import CryptoKit
import Testing
@testable import RunnerMonitor

@Suite("Runner installation")
struct RunnerInstallationTests {
    @MainActor
    @Test("Registration with mismatched routing metadata never reports success", arguments: ["custom", "unexpected-default", "missing-default", "group"])
    func refusesUnverifiedMetadata(mismatch: String) async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let labels: [GitHubRunnerLabel] = mismatch == "custom" ? [.init(id: 1, name: "wrong", type: "custom")] : [.init(id: 1, name: "isolated-installation", type: "custom")] + (mismatch == "unexpected-default" ? [.init(id: 2, name: "self-hosted", type: "read-only")] : [])
        let github = InstallationGitHubFixture(remoteLabels: labels, selectedGroup: mismatch == "group")
        let app = try fixture.app(github: github)
        let original = fixture.request()
        let config = RunnerRegistrationConfiguration(account: original.configuration.account, target: original.configuration.target, name: original.configuration.name, workDirectory: "_work", labels: ["isolated-installation"], groupName: mismatch == "group" ? "Selected" : nil, includeDefaultLabels: mismatch == "missing-default")
        let request = RunnerInstallationRequest(directoryURL: original.directoryURL, configuration: config, supervision: original.supervision)
        let id = try #require(app.submitRunnerInstallation(request, installer: InstallationAdapterFixture()))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(app.runners.first?.registration?.agentId == 401)
        #expect(fixture.launchd.mutations.isEmpty)
    }

    @MainActor
    @Test("Reviewed standard labels and explicit group membership are verified")
    func verifiesStandardLabelsAndGroup() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let labels: [GitHubRunnerLabel] = [.init(id: 1, name: "isolated-installation", type: "custom"), .init(id: 2, name: "self-hosted", type: "read-only"), .init(id: 3, name: "macOS", type: "read-only"), .init(id: 4, name: "ARM64", type: "read-only")]
        let github = InstallationGitHubFixture(remoteLabels: labels, selectedGroup: true, groupMember: true)
        let app = try fixture.app(github: github)
        let original = fixture.request()
        let config = RunnerRegistrationConfiguration(account: original.configuration.account, target: original.configuration.target, name: original.configuration.name, workDirectory: "_work", labels: ["isolated-installation"], groupName: "Selected", includeDefaultLabels: true)
        let id = try #require(app.submitRunnerInstallation(.init(directoryURL: original.directoryURL, configuration: config, supervision: original.supervision, architecture: "arm64"), installer: InstallationAdapterFixture()))
        #expect((try await fixture.result(app, id)).succeeded)
    }

    @MainActor
    @Test("Adding a stopped runner uses the selected target package and preserves the reviewed policy")
    func addsStoppedRunner() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let github = InstallationGitHubFixture()
        let installer = InstallationAdapterFixture()
        let app = try fixture.app(github: github)
        let request = fixture.request()
        let id = try #require(app.submitRunnerInstallation(request, installer: installer))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        #expect(app.runners.count == 1)
        #expect(app.runners.first?.registration?.agentId == 401)
        #expect(app.runners.first?.serviceConfig?.runAtLoad == false)
        #expect(app.runners.first?.serviceConfig?.keepAlive == false)
        #expect(app.runners.first?.serviceConfig?.throttleInterval == 60)
        #expect(await installer.packageURL == URL(string: "https://github.com/actions/runner/releases/download/v2.338.2/actions-runner-osx-arm64-2.338.2.tar.gz"))
        #expect(await installer.configuration?.includeDefaultLabels == false)
        #expect(app.isAutomaticRecoveryPaused(for: try #require(app.runners.first)))
        await app.performAutomaticRecovery()
        #expect(fixture.launchd.mutations.isEmpty)
    }
    @MainActor
    @Test("A canonical installation path does not collide with its own downloaded directory")
    func canonicalInstallationDoesNotCollideWithItself() async throws {
        let fixture = try InstallationFixture(canonicalRoot: true)
        defer { fixture.remove() }
        let app = try fixture.app(github: InstallationGitHubFixture())
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: InstallationAdapterFixture()))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded, "\(result.message)")
    }

    @MainActor
    @Test("An organization or repository runner can become busy immediately after fresh readiness", arguments: [GitHubRunnerScope.organization, .repository])
    func installsRunningRunner(scope: GitHubRunnerScope) async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let app = try fixture.app(github: InstallationGitHubFixture())
        let id = try #require(app.submitRunnerInstallation(fixture.request(scope: scope, running: true), installer: InstallationAdapterFixture()))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        #expect(result.completedSteps.contains("Verified a fresh, ready listener"))
        #expect(app.runners.first?.status == .busy)
        #expect(app.runners.first?.registration?.gitHubUrl == fixture.request(scope: scope).configuration.target.registrationURL.absoluteString)
    }

    @MainActor
    @Test("A configure failure after registration resumes the same local registration")
    func resumesRegisteredRunner() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let app = try fixture.app(github: InstallationGitHubFixture())
        let installer = InstallationAdapterFixture(rejectAfterRegistration: true)
        let first = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let failed = try await fixture.result(app, first)
        #expect(!failed.succeeded)
        try await Task.sleep(for: .milliseconds(20))
        let retry = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let recovered = try await fixture.result(app, retry)
        #expect(recovered.succeeded)
        #expect(await installer.prepareCount == 1)
        #expect(await installer.configureCount == 1)
        #expect(app.runners.first?.registration?.agentId == 401)
    }

    @MainActor
    @Test("Permission failure and a colliding remote name leave local files untouched", arguments: [true, false])
    func rejectsBeforeInstallation(denied: Bool) async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let app = try fixture.app(github: InstallationGitHubFixture(denied: denied, preexisting: !denied))
        let installer = InstallationAdapterFixture()
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await installer.prepareCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
    }

    @MainActor
    @Test("Expired registration credentials retain a resumable installation without configuring")
    func expiredToken() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let app = try fixture.app(github: InstallationGitHubFixture(expired: true))
        let installer = InstallationAdapterFixture()
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(result.message.contains("expired"))
        #expect(await installer.prepareCount == 1)
        #expect(await installer.configureCount == 0)
        #expect(FileManager.default.fileExists(atPath: fixture.runner.appendingPathComponent(RunnerInstallationReceipt.filename).path))
    }

    @MainActor
    @Test("A destination collision cannot be adopted as an installation")
    func rejectsExistingDirectory() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.runner, withIntermediateDirectories: true)
        let keep = fixture.runner.appendingPathComponent("keep.txt")
        try "preserve".write(to: keep, atomically: true, encoding: .utf8)
        let app = try fixture.app(github: InstallationGitHubFixture())
        let installer = InstallationAdapterFixture()
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        #expect(try await fixture.result(app, id).succeeded == false)
        #expect(try String(contentsOf: keep, encoding: .utf8) == "preserve")
        #expect(await installer.prepareCount == 0)
    }

    @MainActor
    @Test("A new installation refuses another runner's installation or work data", arguments: ["installation", "nested-installation", "work", "nested-work"])
    func refusesSharedWork(choice: String) async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let other = fixture.root.appendingPathComponent("runner-existing")
        let shared = fixture.root.appendingPathComponent("dedicated-work")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try JSONEncoder().encode(RunnerRegistration(agentId: 902, agentName: "existing", gitHubUrl: "https://github.com/example-org", workFolder: shared.path)).write(to: other.appendingPathComponent(".runner"))
        let work = switch choice {
        case "installation": other
        case "nested-installation": other.appendingPathComponent("new-subdirectory")
        case "work": shared
        default: shared.appendingPathComponent("new-subdirectory")
        }
        let original = fixture.request()
        let configuration = RunnerRegistrationConfiguration(account: original.configuration.account, target: original.configuration.target, name: original.configuration.name, workDirectory: work.path, labels: original.configuration.labels, includeDefaultLabels: false)
        let app = try fixture.app(github: InstallationGitHubFixture())
        let installer = InstallationAdapterFixture()
        let id = try #require(app.submitRunnerInstallation(.init(directoryURL: fixture.runner, configuration: configuration, supervision: original.supervision), installer: installer))
        #expect(try await fixture.result(app, id).succeeded == false)
        #expect(await installer.configureCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
    }

    @MainActor
    @Test("The production installer rejects a corrupt download before extraction")
    func verifiesDownloadedChecksum() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let downloaded = fixture.root.appendingPathComponent("corrupt.tar.gz")
        try Data("not the expected archive".utf8).write(to: downloaded)
        let installer = RunnerInstaller(download: { url in
            (downloaded, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let app = try fixture.app(github: InstallationGitHubFixture())
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(result.message.contains("checksum"))
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).allSatisfy { !$0.hasPrefix(".runner-monitor-stage") })
    }

    @MainActor
    @Test("The production installer rejects archive links outside its staging directory")
    func rejectsOutboundArchiveLink() async throws {
        let fixture = try InstallationFixture()
        defer { fixture.remove() }
        let archiveRoot = fixture.root.appendingPathComponent("archive-root")
        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: archiveRoot.appendingPathComponent("escape").path, withDestinationPath: fixture.root.path)
        let archive = fixture.root.appendingPathComponent("unsafe.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", archiveRoot.path, "escape"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let checksum = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        let installer = RunnerInstaller(download: { url in (archive, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!) })
        let app = try fixture.app(github: InstallationGitHubFixture(checksum: checksum))
        let id = try #require(app.submitRunnerInstallation(fixture.request(), installer: installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(result.message.contains("link outside"))
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
    }

}

private struct InstallationFixture {
    let root: URL
    let agents: URL
    let runner: URL
    let launchd = InstallationLaunchdFixture()
    init(canonicalRoot: Bool = false) throws {
        let base = canonicalRoot ? URL(fileURLWithPath: "/private/tmp", isDirectory: true) : FileManager.default.temporaryDirectory
        root = base.appendingPathComponent(UUID().uuidString)
        agents = root.appendingPathComponent("LaunchAgents")
        runner = root.appendingPathComponent("runner-new")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    @MainActor
    func app(github: any GitHubManaging) throws -> AppState {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        return AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: agents), launchdReader: launchd, autoStartLoop: false, serviceReadinessTimeout: .milliseconds(50), githubProvider: github, setupBackupRootURL: root.appendingPathComponent("Backups"))
    }
    func request(scope: GitHubRunnerScope = .organization, running: Bool = false) -> RunnerInstallationRequest {
        .init(directoryURL: runner, configuration: .init(account: .init(login: "operator"), target: .init(scope: scope, owner: "example-org", repository: scope == .repository ? "example-repo" : nil), name: "test-runner", workDirectory: "_work", labels: ["isolated-installation"], includeDefaultLabels: false), supervision: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: running), architecture: "arm64")
    }
    @MainActor
    func result(_ app: AppState, _ id: UUID) async throws -> RunnerManagementResult {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while clock.now < deadline {
            if case .completed(let result) = app.managementOperations[id]?.state { return result }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.userCancelled)
    }
}

private actor InstallationAdapterFixture: RunnerInstalling {
    var packageURL: URL?
    var configuration: RunnerRegistrationConfiguration?
    var prepareCount = 0
    var configureCount = 0
    var rejectAfterRegistration: Bool
    init(rejectAfterRegistration: Bool = false) { self.rejectAfterRegistration = rejectAfterRegistration }
    func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws {
        prepareCount += 1
        packageURL = package.downloadURL
        let fm = FileManager.default
        try fm.createDirectory(at: directory.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory.appendingPathComponent("_diag"), withIntermediateDirectories: true)
        for file in ["config.sh", "run.sh", "bin/runsvc.sh"] {
            try "#!/bin/bash\nexit 0\n".write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.appendingPathComponent(file).path)
        }
    }
    func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration {
        configureCount += 1
        self.configuration = configuration
        let registration = RunnerRegistration(agentId: 401, agentName: configuration.name, gitHubUrl: configuration.target.registrationURL.absoluteString, workFolder: configuration.workDirectory)
        try JSONEncoder().encode(registration).write(to: directory.appendingPathComponent(".runner"))
        try "{}".write(to: directory.appendingPathComponent(".credentials"), atomically: true, encoding: .utf8)
        try "#!/bin/bash\nSVC_NAME=\"actions.runner.example-org.test-runner\"\n".write(to: directory.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
        if rejectAfterRegistration {
            rejectAfterRegistration = false
            throw RunnerInstallationError.invalid("Connection failed after local registration was saved.")
        }
        return registration
    }
    func removeConfiguration(at directory: URL, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws {}
}

private final class InstallationLaunchdFixture: LaunchdServiceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var state: [String: LaunchdServiceSnapshot] = [:]
    private var recorded: [String] = []
    var mutations: [String] { lock.withLock { recorded } }
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        lock.withLock { state[serviceName] ?? .init(serviceName: serviceName, isLoaded: false) }
    }
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws {
        lock.withLock { recorded.append("kickstart") }
    }
    func enable(serviceName: String) throws { lock.withLock { recorded.append("enable") } }
    func bootout(serviceName: String) throws {
        lock.withLock { recorded.append("bootout"); state[serviceName] = .init(serviceName: serviceName, isLoaded: false) }
    }
    func bootstrap(plistURL: URL) throws {
        let plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), options: [], format: nil) as? [String: Any])
        let name = try #require(plist["Label"] as? String)
        let directory = URL(fileURLWithPath: try #require(plist["WorkingDirectory"] as? String))
        let now = Date()
        lock.withLock { recorded.append("bootstrap"); state[name] = .init(serviceName: name, isLoaded: true, pid: 1451, processStartedAt: now) }
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
        let log = "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n[\(stamp) INFO Terminal] WRITE LINE: Running job: immediate-job\n"
        try log.write(to: directory.appendingPathComponent("_diag/Runner_new.log"), atomically: true, encoding: .utf8)
    }
}

private actor InstallationGitHubFixture: GitHubManaging {
    let denied: Bool
    let missingRemote: Bool
    let expired: Bool
    let preexisting: Bool
    let checksum: String
    let remoteLabels: [GitHubRunnerLabel]
    let selectedGroup: Bool
    let groupMember: Bool
    init(remoteLabels: [GitHubRunnerLabel] = [.init(id: 1, name: "isolated-installation", type: "custom")], selectedGroup: Bool = false, groupMember: Bool = false, denied: Bool = false, missingRemote: Bool = false, expired: Bool = false, preexisting: Bool = false, checksum: String = String(repeating: "a", count: 64)) {
        self.remoteLabels = remoteLabels
        self.selectedGroup = selectedGroup
        self.groupMember = groupMember
        self.denied = denied
        self.missingRemote = missingRemote
        self.expired = expired
        self.preexisting = preexisting
        self.checksum = checksum
    }
    func accounts() async throws -> [GitHubAccount] { [.init(login: "operator")] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { try await accounts() }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [.init(scope: .organization, owner: "example-org")] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory {
        if denied { throw GitHubManagementError.permission("Runner management permission required.") }
        return .init(runners: preexisting ? [.init(id: 919, name: "test-runner", status: "offline", busy: false)] : [], groups: selectedGroup ? [.init(id: 7, name: "Selected", runnerIDs: groupMember ? [401] : [])] : [])
    }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? { missingRemote ? nil : .init(id: id, name: "test-runner", status: "offline", busy: false, labels: remoteLabels) }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] {
        [.init(os: "osx", architecture: "arm64", downloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.338.2/actions-runner-osx-arm64-2.338.2.tar.gz")!, sha256Checksum: checksum)]
    }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { .init(value: "fixture-secret", expiresAt: Date().addingTimeInterval(expired ? -60 : 3600)) }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { try await registrationToken(target: target, account: account) }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { [] }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
}
