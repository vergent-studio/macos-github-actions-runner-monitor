import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Registration migration")
struct RunnerRegistrationMigrationTests {
    @MainActor
    @Test("Migration review preserves isolated labels and current local files", arguments: [GitHubRunnerScope.organization, .repository])
    func reviewedMigration(sourceScope: GitHubRunnerScope) async throws {
        let fixture = try MigrationFixture(sourceScope: sourceScope)
        defer { fixture.clean() }
        let app = fixture.app()
        await app.performRefresh()
        let local = try #require(app.runners.first)
        let review = try await app.prepareRegistrationMigration(
            for: local.id, sourceAccount: fixture.sourceAccount,
            destinationAccount: fixture.destinationAccount, destinationTarget: fixture.destination
        )
        #expect(review.destination.target == fixture.destination)
        #expect(review.destination.account == fixture.destinationAccount)
        #expect(review.destination.name == "migrating-runner")
        #expect(review.destination.workDirectory == "_work")
        #expect(review.destination.labels == ["isolated-validation"])
        #expect(!review.destination.includeDefaultLabels)
        #expect(await fixture.provider.mutations == [])
        #expect(FileManager.default.fileExists(atPath: fixture.runner.appendingPathComponent("_work/keep.txt").path))
    }

    @MainActor
    @Test("Migration applies source removal and destination registration with distinct accounts", arguments: [GitHubRunnerScope.organization, .repository])
    func migration(sourceScope: GitHubRunnerScope) async throws {
        let fixture = try MigrationFixture(sourceScope: sourceScope)
        defer { fixture.clean() }
        let app = fixture.app()
        await app.performRefresh()
        let review = try await app.prepareRegistrationMigration(for: fixture.runner.path, sourceAccount: fixture.sourceAccount, destinationAccount: fixture.destinationAccount, destinationTarget: fixture.destination)
        let id = try #require(app.submitRegistrationMigration(for: fixture.runner.path, request: review, installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        let registration = try #require(app.runners.first?.registration)
        #expect(registration.gitHubUrl == fixture.destination.registrationURL.absoluteString)
        #expect(registration.agentName == "migrating-runner")
        #expect(FileManager.default.fileExists(atPath: fixture.runner.appendingPathComponent("_work/keep.txt").path))
        let changes = await fixture.provider.mutations
        #expect(changes.contains("removed-11"))
        #expect(changes.contains("configured-\(fixture.destination.id)"))
        let credentials = await fixture.provider.credentialAccounts
        #expect(credentials.contains("remove:\(fixture.source.id):\(fixture.sourceAccount.id)"))
        #expect(credentials.contains("register:\(fixture.destination.id):\(fixture.destinationAccount.id)"))
    }

    @MainActor
    @Test("Denied migration destination leaves the source registration and files available")
    func deniedDestination() async throws {
        let fixture = try MigrationFixture(sourceScope: .organization)
        defer { fixture.clean() }
        let app = fixture.app()
        await app.performRefresh()
        let request = try await app.prepareRegistrationMigration(for: fixture.runner.path, sourceAccount: fixture.sourceAccount, destinationAccount: fixture.destinationAccount, destinationTarget: fixture.destination)
        await fixture.provider.denyDestinationAccess()
        let id = try #require(app.submitRegistrationMigration(for: fixture.runner.path, request: request, installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await fixture.provider.mutations == [])
        #expect(app.runners.first?.registration?.agentId == 11)
        #expect(FileManager.default.fileExists(atPath: fixture.runner.appendingPathComponent(".service").path))
    }
}

private struct MigrationFixture {
    let root: URL
    let runner: URL
    let agents: URL
    let source: GitHubRunnerTarget
    let destination: GitHubRunnerTarget
    let sourceAccount = GitHubAccount(login: "source-operator")
    let destinationAccount = GitHubAccount(login: "destination-operator")
    let provider: MigrationGitHub
    let installer: MigrationInstaller
    let launchd = MigrationLaunchd()

    init(sourceScope: GitHubRunnerScope) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Migration-\(UUID())").resolvingSymlinksInPath()
        runner = root.appendingPathComponent("runner-migration")
        agents = root.appendingPathComponent("LaunchAgents")
        source = .init(scope: sourceScope, owner: "source-org", repository: sourceScope == .repository ? "source-repo" : nil)
        destination = .init(scope: sourceScope == .organization ? .repository : .organization, owner: "destination-org", repository: sourceScope == .organization ? "destination-repo" : nil)
        provider = MigrationGitHub(source: source, destination: destination)
        installer = MigrationInstaller(provider: provider)
        for path in ["bin", "_diag", "_work"] { try FileManager.default.createDirectory(at: runner.appendingPathComponent(path), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for name in ["bin/Runner.Listener", "bin/Runner.Worker", "config.sh", "run.sh", "bin/runsvc.sh", "runsvc.sh", ".credentials", "_work/keep.txt"] {
            try Data("fixture".utf8).write(to: runner.appendingPathComponent(name))
        }
        try JSONEncoder().encode(RunnerRegistration(agentId: 11, agentName: "migrating-runner", gitHubUrl: source.registrationURL.absoluteString, workFolder: "_work")).write(to: runner.appendingPathComponent(".runner"))
        try "SVC_NAME=\"actions.runner.source.migrating\"\n".write(to: runner.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
        let plist = agents.appendingPathComponent("actions.runner.source.migrating.plist")
        try PropertyListSerialization.data(fromPropertyList: ["Label": "actions.runner.source.migrating", "ProgramArguments": [runner.appendingPathComponent("runsvc.sh").path], "WorkingDirectory": runner.path, "RunAtLoad": false, "KeepAlive": false, "ThrottleInterval": 60], format: .xml, options: 0).write(to: plist)
        try (plist.path + "\n").write(to: runner.appendingPathComponent(".service"), atomically: true, encoding: .utf8)
    }
    @MainActor func app() -> AppState {
        let defaults = UserDefaults(suiteName: root.lastPathComponent)!
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        return AppState(userDefaults: defaults, discovery: .init(launchAgentsDirectoryURL: agents), launchdReader: launchd, autoStartLoop: false, serviceReadinessTimeout: .milliseconds(50), githubProvider: provider, setupBackupRootURL: root.appendingPathComponent("Backups"))
    }
    @MainActor func result(_ app: AppState, _ id: UUID) async throws -> RunnerManagementResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if case .completed(let result) = app.managementOperations[id]?.state { return result }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.userCancelled)
    }
    func clean() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: root.lastPathComponent)
    }
}

private final class MigrationLaunchd: LaunchdServiceControlling, Sendable {
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot { .init(serviceName: serviceName, isLoaded: false) }
    func enable(serviceName: String) throws {}
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws {}
    func bootstrap(plistURL: URL) throws {}
    func bootout(serviceName: String) throws {}
}

private actor MigrationGitHub: GitHubManaging {
    let source: GitHubRunnerTarget
    let destination: GitHubRunnerTarget
    private var sourcePresent = true
    private var registered: [String: GitHubRemoteRunner] = [:]
    var mutations: [String] = []
    var denyDestination = false
    func denyDestinationAccess() { denyDestination = true }
    var credentialAccounts: [String] = []
    init(source: GitHubRunnerTarget, destination: GitHubRunnerTarget) { self.source = source; self.destination = destination }
    func configured(_ config: RunnerRegistrationConfiguration) -> Int {
        let id = config.target == source ? 33 : 22
        registered[config.target.id] = .init(id: id, name: config.name, status: "offline", busy: false, labels: config.labels.map { .init(id: 1, name: $0, type: "custom") })
        mutations.append("configured-\(config.target.id)")
        return id
    }
    func removed() { sourcePresent = false; mutations.append("removed-11") }
    func accounts() async throws -> [GitHubAccount] { [.init(login: "source-operator"), .init(login: "destination-operator")] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { try await accounts() }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [source, destination] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory {
        if denyDestination && target == destination { throw GitHubManagementError.permission("Destination access denied") }
        var runners: [GitHubRemoteRunner] = []
        if target == source && sourcePresent { runners.append(.init(id: 11, name: "migrating-runner", status: "offline", busy: false, labels: [.init(id: 1, name: "isolated-validation", type: "custom")])) }
        if let current = registered[target.id] { runners.append(current) }
        return .init(runners: runners, groups: [])
    }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? { try await inventory(for: target, account: account).runners.first { $0.id == id } }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken {
        credentialAccounts.append("register:\(target.id):\(account.id)")
        return .init(value: "fixture-registration", expiresAt: Date().addingTimeInterval(300))
    }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken {
        credentialAccounts.append("remove:\(target.id):\(account.id)")
        return .init(value: "fixture-removal", expiresAt: Date().addingTimeInterval(300))
    }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { [] }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws { removed() }
}

private actor MigrationInstaller: RunnerInstalling {
    let provider: MigrationGitHub
    init(provider: MigrationGitHub) { self.provider = provider }
    func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws {}
    func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration {
        let id = await provider.configured(configuration)
        let registration = RunnerRegistration(agentId: id, agentName: configuration.name, gitHubUrl: configuration.target.registrationURL.absoluteString, workFolder: configuration.workDirectory)
        try JSONEncoder().encode(registration).write(to: directory.appendingPathComponent(".runner"))
        try Data("fixture".utf8).write(to: directory.appendingPathComponent(".credentials"))
        try "SVC_NAME=\"actions.runner.destination.migrating\"\n".write(to: directory.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
        return registration
    }
    func removeConfiguration(at directory: URL, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws {
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".runner"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".credentials"))
        await provider.removed()
    }
}
