import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Runner registration changes")
struct RunnerRegistrationTransitionTests {
    @MainActor
    @Test("An existing runner name and work directory are changed through official configuration")
    func changesNameAndWorkDirectory() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "renamed-runner", work: "_new-work"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        #expect(app.runners.first?.registration?.agentName == "renamed-runner")
        #expect(app.runners.first?.registration?.workFolder == "_new-work")
        #expect(app.runners.first?.serviceConfig?.throttleInterval == 60)
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("_work/retain.txt"), encoding: .utf8) == "retained")
        #expect(await fixture.installer.calls == ["remove", "configure"])
    }
    @MainActor
    @Test("Registration replacement during the final GitHub check is never removed")
    func refusesReplacementAfterGitHubCheck() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let replacement = RunnerRegistrationConfiguration(account: fixture.account, target: fixture.target, name: "external-replacement", workDirectory: "_work")
        await fixture.provider.setRunnerReadHook {
            try RegistrationTransitionFixture.writeRegistration(replacement, id: 999, directory: fixture.directory)
        }
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "requested-name"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await fixture.installer.calls.isEmpty)
        #expect(app.runners.first?.registration?.agentId == 999)
    }

    @MainActor
    @Test("Failed removal recovery never overwrites an external service replacement")
    func recoveryPreservesExternalReplacement() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let plist = fixture.agents.appendingPathComponent("actions.runner.example-org.original-runner.plist")
        let external = Data("external replacement must remain".utf8)
        await fixture.installer.setRemovalHook {
            try external.write(to: plist, options: .atomic)
            throw RunnerInstallationError.invalid("Removal failed after service uninstall.")
        }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "requested-name"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(try Data(contentsOf: plist) == external)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner-monitor-registration-transition.json").path))
        #expect(fixture.launchd.mutations.isEmpty)
    }

    @MainActor
    @Test("A retained source registration can resume after failed service recovery")
    func resumesRetainedSourceRegistration() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let plist = fixture.agents.appendingPathComponent("actions.runner.example-org.original-runner.plist")
        await fixture.installer.setRemovalHook {
            try Data("external replacement".utf8).write(to: plist, options: .atomic)
            throw RunnerInstallationError.invalid("Source removal rejected.")
        }
        let app = try fixture.app()
        await app.performRefresh()
        let request = fixture.request(name: "requested-name")
        let first = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: request, installer: fixture.installer))
        #expect(!(try await fixture.result(app, first)).succeeded)
        try FileManager.default.removeItem(at: plist) // Operator resolved the external conflict.
        await app.performRefresh()
        let retry = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: request, installer: fixture.installer))
        let result = try await fixture.result(app, retry)
        #expect(result.succeeded)
        #expect(app.runners.first?.registration?.agentName == "requested-name")
        #expect(await fixture.installer.calls == ["remove", "remove", "configure"])
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner-monitor-registration-transition.json").path))
    }

    @MainActor
    @Test("An unchanged registration edit preserves the service and remote registration")
    func unchangedRegistration() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        #expect(result.message == "No changes required.")
        #expect(await fixture.installer.calls.isEmpty)
        #expect(fixture.launchd.mutations.isEmpty)
    }

    @MainActor
    @Test("Rejected destination configuration restores the original source registration and policy")
    func restoresSourceAfterDestinationFailure() async throws {
        let fixture = try RegistrationTransitionFixture(rejectDestination: true)
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "rejected-name"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(result.completedSteps.contains("Restored and verified a fresh source registration"))
        #expect(app.runners.first?.registration?.agentName == "original-runner")
        #expect(app.runners.first?.registration?.agentId != 41)
        #expect(app.runners.first?.serviceConfig?.throttleInterval == 60)
        #expect(await fixture.installer.calls == ["remove", "configure", "configure"])
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner-monitor-registration-transition.json").path))
    }

}

struct RegistrationTransitionFixture {
    let root: URL
    let directory: URL
    let agents: URL
    let provider: RegistrationTransitionGitHub
    let installer: RegistrationTransitionInstaller
    let launchd = RegistrationTransitionLaunchd()
    let account = GitHubAccount(login: "operator")
    let target = GitHubRunnerTarget(scope: .organization, owner: "example-org")
    init(rejectDestination: Bool = false, failService: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        directory = root.appendingPathComponent("runners/runner-original")
        agents = root.appendingPathComponent("LaunchAgents")
        provider = RegistrationTransitionGitHub()
        installer = RegistrationTransitionInstaller(provider: provider, rejectDestination: rejectDestination)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("_diag"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("_work"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for file in ["config.sh", "run.sh", "runsvc.sh", "bin/runsvc.sh"] {
            try "#!/bin/bash\nexit 0\n".write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.appendingPathComponent(file).path)
        }
        let config = RunnerRegistrationConfiguration(account: account, target: target, name: "original-runner", workDirectory: "_work", labels: ["dedicated"], includeDefaultLabels: false)
        try Self.writeRegistration(config, id: 41, directory: directory)
        try "retained".write(to: directory.appendingPathComponent("_work/retain.txt"), atomically: true, encoding: .utf8)
        let service = "actions.runner.example-org.original-runner"
        let plist = agents.appendingPathComponent(service + ".plist")
        let dictionary: [String: Any] = ["Label": service, "ProgramArguments": [directory.appendingPathComponent("runsvc.sh").path], "WorkingDirectory": directory.path, "RunAtLoad": false, "KeepAlive": false, "ThrottleInterval": 60, "CustomValue": "preserve"]
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0).write(to: plist)
        try (plist.path + "\n").write(to: directory.appendingPathComponent(".service"), atomically: true, encoding: .utf8)
    }
    static func writeRegistration(_ config: RunnerRegistrationConfiguration, id: Int, directory: URL) throws {
        try JSONEncoder().encode(RunnerRegistration(agentId: id, agentName: config.name, gitHubUrl: config.target.registrationURL.absoluteString, workFolder: config.workDirectory)).write(to: directory.appendingPathComponent(".runner"))
        try "{}".write(to: directory.appendingPathComponent(".credentials"), atomically: true, encoding: .utf8)
        try "#!/bin/bash\nSVC_NAME=\"actions.runner.example-org.\(config.name)\"\n".write(to: directory.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
    }
    @MainActor
    func app() throws -> AppState {
        let defaults = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defaults.set(directory.deletingLastPathComponent().path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        return AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: agents), launchdReader: launchd, autoStartLoop: false, serviceReadinessTimeout: .milliseconds(50), githubProvider: provider, setupBackupRootURL: root.appendingPathComponent("Backups"))
    }
    func request(name: String = "original-runner", work: String = "_work") -> RunnerRegistrationTransitionRequest {
        .init(sourceAccount: account, destination: .init(account: account, target: target, name: name, workDirectory: work, labels: ["dedicated"], includeDefaultLabels: false), supervision: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: false))
    }
    @MainActor
    func result(_ app: AppState, _ id: UUID) async throws -> RunnerManagementResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if case .completed(let result) = app.managementOperations[id]?.state { return result }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.userCancelled)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

actor RegistrationTransitionInstaller: RunnerInstalling {
    let provider: RegistrationTransitionGitHub
    var rejectDestination: Bool
    private(set) var calls: [String] = []
    var removalHook: (@Sendable () throws -> Void)?
    func setRemovalHook(_ hook: @escaping @Sendable () throws -> Void) { removalHook = hook }
    init(provider: RegistrationTransitionGitHub, rejectDestination: Bool) { self.provider = provider; self.rejectDestination = rejectDestination }
    func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws {}
    func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration {
        calls.append("configure")
        if rejectDestination, configuration.name != "original-runner" { rejectDestination = false; throw RunnerInstallationError.invalid("Destination rejected configuration.") }
        let registration = await provider.add(configuration)
        try RegistrationTransitionFixture.writeRegistration(configuration, id: registration.agentId, directory: directory)
        return registration
    }
    func removeConfiguration(at directory: URL, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws {
        calls.append("remove")
        if let hook = removalHook { removalHook = nil; try hook() }
        let registration = try JSONDecoder().decode(RunnerRegistration.self, from: Data(contentsOf: directory.appendingPathComponent(".runner")))
        await provider.clear(registration.agentId)
        for name in [".runner", ".credentials"] { try FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
    }
}

actor RegistrationTransitionGitHub: GitHubManaging {
    var registrations: [Int: (GitHubRunnerTarget, GitHubRemoteRunner)] = [41: (.init(scope: .organization, owner: "example-org"), .init(id: 41, name: "original-runner", status: "offline", busy: false, labels: [.init(id: 1, name: "dedicated", type: "custom")]))]
    var nextID = 50
    var runnerReadHook: (@Sendable () throws -> Void)?
    func setRunnerReadHook(_ hook: @escaping @Sendable () throws -> Void) { runnerReadHook = hook }
    func add(_ config: RunnerRegistrationConfiguration) -> RunnerRegistration {
        nextID += 1
        registrations[nextID] = (config.target, .init(id: nextID, name: config.name, status: "offline", busy: false, labels: config.labels.enumerated().map { .init(id: $0.offset, name: $0.element, type: "custom") }))
        return .init(agentId: nextID, agentName: config.name, gitHubUrl: config.target.registrationURL.absoluteString, workFolder: config.workDirectory)
    }
    func clear(_ id: Int) { registrations.removeValue(forKey: id) }
    func accounts() async throws -> [GitHubAccount] { [.init(login: "operator")] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { try await accounts() }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [.init(scope: .organization, owner: "example-org")] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory { .init(runners: registrations.values.filter { $0.0.id == target.id }.map { $0.1 }, groups: []) }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? {
        if let hook = runnerReadHook { runnerReadHook = nil; try hook() }
        return registrations[id].flatMap { $0.0.id == target.id ? $0.1 : nil } }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { .init(value: "transient-fixture-token", expiresAt: Date().addingTimeInterval(3600)) }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { try await registrationToken(target: target, account: account) }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { [] }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws { clear(runnerID) }
}

final class RegistrationTransitionLaunchd: LaunchdServiceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var operations: [String] = []
    var mutations: [String] { lock.withLock { operations } }
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot { .init(serviceName: serviceName, isLoaded: false) }
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws { lock.withLock { operations.append("kickstart") } }
    func enable(serviceName: String) throws { lock.withLock { operations.append("enable") } }
    func bootout(serviceName: String) throws { lock.withLock { operations.append("bootout") } }
    func bootstrap(plistURL: URL) throws { lock.withLock { operations.append("bootstrap") } }
}
