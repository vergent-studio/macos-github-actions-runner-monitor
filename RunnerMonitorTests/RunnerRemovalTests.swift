import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Reviewed runner removal")
struct RunnerRemovalTests {
    @MainActor
    @Test("Service removal retains registration and work files by default")
    func serviceOnly() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let app = fixture.app()
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        let id = try #require(app.submitRunnerRemoval(for: runner.id, request: RunnerRemovalRequest(
            account: fixture.account, removeRegistration: false, uninstallService: true
        )))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(result.succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.plist.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".service").path))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner").path))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_work/keep.txt").path))
        #expect(await fixture.github.removedIDs == [])
    }

    @MainActor
    @Test("Removal waits for a verified unload and retains resources on unknown or replacement state", arguments: ["delayed", "unknown", "replacement", "missing-start"])
    func waitsForUnload(mode: String) async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        fixture.launchd.stopMode = mode
        if mode == "missing-start" {
            let stamp = ISO8601DateFormatter().string(from: fixture.launchd.exitStart).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: fixture.directory.appendingPathComponent("_diag/Runner_exiting.log"), atomically: true, encoding: .utf8)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(account: fixture.account, removeRegistration: true, uninstallService: true, deleteInstallation: true, deleteWorkFiles: true)))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(result.succeeded == (mode == "delayed" || mode == "missing-start"))
        #expect(FileManager.default.fileExists(atPath: fixture.plist.path) == (mode != "delayed" && mode != "missing-start"))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path) == (mode != "delayed" && mode != "missing-start"))
        #expect(await fixture.github.removedIDs == (mode == "delayed" || mode == "missing-start" ? [42] : []))
    }

    @MainActor
    @Test("Deleting an installation retains unselected work files at the reviewed destination")
    func retainWork() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let app = fixture.app()
        await app.performRefresh()
        let retained = fixture.root.appendingPathComponent(".runner-monitor-retained-work/saved-work")
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(
            account: fixture.account, removeRegistration: true, uninstallService: true,
            deleteInstallation: true, retainedWorkDestination: retained
        )))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(result.succeeded)
        #expect(await fixture.github.removedIDs == [42])
        #expect(FileManager.default.fileExists(atPath: retained.appendingPathComponent("keep.txt").path))
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(app.runners.isEmpty)
    }

    @MainActor
    @Test("Denied remote access leaves the local service and files intact")
    func deniedRemote() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let app = fixture.app()
        await app.performRefresh()
        await fixture.github.setDenied()
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(
            account: fixture.account, removeRegistration: true, uninstallService: true
        )))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(!result.succeeded)
        #expect(result.completedSteps.isEmpty)
        #expect(fixture.launchd.readStatus(for: "actions.runner.example.one").isLoaded)
        #expect(FileManager.default.fileExists(atPath: fixture.plist.path))
    }

    @MainActor
    @Test("Removing reviewed work files never deletes an external directory")
    func externalWork() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let external = fixture.root.appendingPathComponent("shared-work")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("retain".utf8).write(to: external.appendingPathComponent("keep.txt"))
        let file = fixture.directory.appendingPathComponent(".runner")
        var registration = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        registration["workFolder"] = external.path
        try JSONSerialization.data(withJSONObject: registration).write(to: file)
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(
            uninstallService: true, deleteWorkFiles: true
        )))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(!result.succeeded)
        #expect(FileManager.default.fileExists(atPath: external.appendingPathComponent("keep.txt").path))
        #expect(fixture.launchd.readStatus(for: "actions.runner.example.one").isLoaded)
    }

    @MainActor
    @Test("An already absent GitHub registration can finish local cleanup on retry")
    func absentRegistrationRetry() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        try await fixture.github.removeRunner(42, target: .init(scope: .organization, owner: "example"), account: fixture.account)
        let app = fixture.app()
        await app.performRefresh()
        let request = RunnerRemovalRequest(account: fixture.account, removeRegistration: true, uninstallService: true)
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: request))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(result.succeeded)
        #expect(await fixture.github.removedIDs == [42])
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner").path))
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_work/keep.txt").path))
    }

    @MainActor
    @Test("Work deletion is rejected if its directory is the whole installation")
    func workContainsInstallation() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let file = fixture.directory.appendingPathComponent(".runner")
        var registration = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        registration["workFolder"] = "."
        try JSONSerialization.data(withJSONObject: registration).write(to: file)
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(
            account: fixture.account, removeRegistration: true, uninstallService: true, deleteInstallation: true
        )))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(!result.succeeded)
        #expect(result.completedSteps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(await fixture.github.removedIDs == [])
    }

    @MainActor
    @Test("A remote failure after service removal retains files and permits a safe retry")
    func partialRemovalRetry() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let app = fixture.app()
        await app.performRefresh()
        await fixture.github.failNextRemoval()
        let request = RunnerRemovalRequest(account: fixture.account, removeRegistration: true, uninstallService: true)
        let first = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: request))
        await wait(app, first)
        guard case .completed(let failed) = app.managementOperations[first]?.state else { Issue.record("No result"); return }
        #expect(!failed.succeeded)
        #expect(!failed.completedSteps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner").path))
        let second = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: request))
        await wait(app, second)
        guard case .completed(let recovered) = app.managementOperations[second]?.state else { Issue.record("No retry result"); return }
        #expect(recovered.succeeded)
        #expect(await fixture.github.removedIDs == [42])
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_work/keep.txt").path))
    }

    @MainActor
    @Test("Work shared with another runner is retained before any removal mutation")
    func sharedWorkRetained() async throws {
        let fixture = try RemovalFixture()
        defer { fixture.cleanup() }
        let second = fixture.root.appendingPathComponent("runner-other")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["agentId": 43, "agentName": "other", "gitHubUrl": "https://github.com/example", "workFolder": fixture.directory.appendingPathComponent("_work").path]).write(to: second.appendingPathComponent(".runner"))
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRemoval(for: fixture.directory.path, request: .init(uninstallService: true, deleteWorkFiles: true)))
        await wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(!result.succeeded)
        #expect(result.completedSteps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("_work/keep.txt").path))
        #expect(FileManager.default.fileExists(atPath: fixture.plist.path))
    }

    @MainActor
    private func wait(_ app: AppState, _ id: UUID) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while app.managementOperations[id]?.state.isFinished != true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class RemovalLaunchd: LaunchdServiceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var loaded = true
    let exitStart = Date().addingTimeInterval(-30)
    var stopMode = "immediate"
    private var stoppingReads = 0
    private var stopRequested = false
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        lock.withLock {
            if stopRequested {
                if stopMode == "unknown" { return .init(serviceName: serviceName, isLoaded: false, querySucceeded: false) }
                if stopMode == "replacement" { return .init(serviceName: serviceName, isLoaded: true, pid: 9991) }
                if stopMode == "missing-start", stoppingReads < 2 { stoppingReads += 1; return .init(serviceName: serviceName, isLoaded: true, pid: 1234, processStartedAt: nil) }
                if stopMode == "delayed", stoppingReads < 2 { stoppingReads += 1; return .init(serviceName: serviceName, isLoaded: true) }
            }
            if !stopRequested, stopMode == "missing-start" { return .init(serviceName: serviceName, isLoaded: true, pid: 1234, processStartedAt: exitStart) }
            return .init(serviceName: serviceName, isLoaded: loaded)
        }
    }
    func enable(serviceName: String) throws {}
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws {}
    func bootstrap(plistURL: URL) throws {}
    func bootout(serviceName: String) throws { lock.withLock { loaded = false; stopRequested = true } }
}

private actor RemovalGitHub: GitHubManaging {
    var removedIDs: [Int] = []
    var deny = false
    private var failRemoval = false
    func failNextRemoval() { failRemoval = true }
    func setDenied() { deny = true }
    func accounts() async throws -> [GitHubAccount] { [] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { [] }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory { .init(runners: [], groups: []) }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? {
        if deny { throw GitHubManagementError.permission("Test access denied") }
        return removedIDs.contains(id) ? nil : .init(id: id, name: "runner-one", status: "offline", busy: false)
    }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { [] }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {
        if failRemoval { failRemoval = false; throw GitHubManagementError.unavailable("Fixture removal failed") }
        removedIDs.append(runnerID)
    }
}

private struct RemovalFixture {
    let root: URL
    let directory: URL
    let agents: URL
    let plist: URL
    let account = GitHubAccount(login: "operator")
    let github = RemovalGitHub()
    let launchd = RemovalLaunchd()
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Removal-\(UUID())")
        directory = root.appendingPathComponent("runner-one")
        agents = root.appendingPathComponent("agents")
        plist = agents.appendingPathComponent("actions.runner.example.one.plist")
        for path in ["bin", "_diag", "_work"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for path in ["bin/Runner.Listener", "bin/Runner.Worker", "config.sh", "run.sh", "runsvc.sh", ".credentials", "_work/keep.txt"] {
            try Data("fixture".utf8).write(to: directory.appendingPathComponent(path))
        }
        try "SVC_NAME=\"actions.runner.example.one\"\n".write(to: directory.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: ["agentId": 42, "agentName": "runner-one", "gitHubUrl": "https://github.com/example", "workFolder": "_work"]).write(to: directory.appendingPathComponent(".runner"))
        try (plist.path + "\n").write(to: directory.appendingPathComponent(".service"), atomically: true, encoding: .utf8)
        try PropertyListSerialization.data(fromPropertyList: ["Label": "actions.runner.example.one", "ProgramArguments": [directory.appendingPathComponent("runsvc.sh").path], "WorkingDirectory": directory.path, "RunAtLoad": true], format: .xml, options: 0).write(to: plist)
    }
    @MainActor func app() -> AppState {
        let defaults = UserDefaults(suiteName: root.lastPathComponent)!
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        return AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: agents), launchdReader: launchd, autoStartLoop: false, githubProvider: github, setupBackupRootURL: root.appendingPathComponent("backups"))
    }
    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: root.lastPathComponent)
    }
}
