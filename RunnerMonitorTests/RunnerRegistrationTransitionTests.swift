import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Runner registration changes")
struct RunnerRegistrationTransitionTests {
    @MainActor
    @Test("A replacement registration with wrong labels is retained without service activation")
    func rejectsWrongReplacementLabels() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        await fixture.provider.useIncorrectNewLabels()
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "renamed-runner"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(result.message.contains("custom labels"))
        #expect(app.runners.first?.registration?.agentName == "renamed-runner")
        #expect(fixture.launchd.mutations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner-monitor-registration-transition.json").path))
    }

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
    @Test("Registration waits for asynchronous bootout and refuses unknown or replacement state", arguments: ["stopping", "unknown", "replacement", "missing-start"])
    func waitsForVerifiedServiceAbsence(_ mode: String) async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        fixture.launchd.simulateUnload(mode: mode)
        if mode == "missing-start" {
            let stamp = ISO8601DateFormatter().string(from: fixture.launchd.exitStart).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: fixture.directory.appendingPathComponent("_diag/Runner_exiting.log"), atomically: true, encoding: .utf8)
        }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "renamed-after-unload"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        if mode == "stopping" || mode == "missing-start" {
            #expect(result.succeeded)
            #expect(await fixture.installer.calls == ["remove", "configure"])
            #expect(fixture.launchd.unloadQueries >= 3)
        } else {
            #expect(!result.succeeded)
            #expect(await fixture.installer.calls.isEmpty)
            #expect(app.runners.first?.registration?.agentId == 41)
            #expect(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".service").path))
        }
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

    @MainActor
    @Test("Review captures current registration metadata before editing name or work directory")
    func preparesReviewedChange() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let request = try await app.prepareRegistrationChange(for: fixture.directory.path, account: fixture.account, name: " reviewed-name ", workDirectory: "_reviewed-work")
        #expect(request.destination.name == "reviewed-name")
        #expect(request.destination.workDirectory == "_reviewed-work")
        #expect(request.destination.target == fixture.target)
        #expect(request.destination.labels == ["dedicated"])
        #expect(!request.destination.includeDefaultLabels)
        #expect(request.expectedSourceRegistration?.agentId == 41)
        #expect(await fixture.installer.calls.isEmpty)
    }

    @MainActor
    @Test("An unsafe work path cannot be presented as an applicable review")
    func validatesBeforeReview() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        do {
            _ = try await app.prepareRegistrationChange(for: fixture.directory.path, account: fixture.account, name: "valid-name", workDirectory: "../shared")
            Issue.record("Unsafe work path was accepted for review")
        } catch {
            #expect(error.localizedDescription.contains("work directory"))
        }
        #expect(await fixture.installer.calls.isEmpty)
    }

    @MainActor
    @Test("Name-only and work-only changes preserve the other field", arguments: [("renamed-only", "_work"), ("original-runner", "_changed-work")])
    func changesOneField(_ values: (String, String)) async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        app.selectedManagementRunnerID = fixture.directory.path
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: values.0, work: values.1), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(result.succeeded)
        #expect(app.runners.first?.registration?.agentName == values.0)
        #expect(app.runners.first?.registration?.workFolder == values.1)
        #expect(app.runners.first?.registration?.agentId != 41)
        #expect(app.selectedManagementRunnerID == fixture.directory.path)
    }

    @MainActor
    @Test("Remote name collisions and active jobs cannot remove the source", arguments: [false, true])
    func refusesRemoteCollisionOrJob(_ busy: Bool) async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        if busy {
            await fixture.provider.setBusy(true)
        } else {
            _ = await fixture.provider.add(fixture.request(name: "taken-name").destination)
        }
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(name: "taken-name"), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await fixture.installer.calls.isEmpty)
        #expect(fixture.launchd.mutations.isEmpty)
        #expect(app.runners.first?.registration?.agentId == 41)
    }

    @MainActor
    @Test("Existing work files and unsafe work paths are refused before interruption", arguments: ["occupied", "../shared"])
    func refusesUnsafeWork(_ path: String) async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.directory.appendingPathComponent("occupied"), withIntermediateDirectories: true)
        try "unrelated".write(to: fixture.directory.appendingPathComponent("occupied/data"), atomically: true, encoding: .utf8)
        let app = try fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: fixture.request(work: path), installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await fixture.installer.calls.isEmpty)
        #expect(try String(contentsOf: fixture.directory.appendingPathComponent("occupied/data"), encoding: .utf8) == "unrelated")
    }

    @MainActor
    @Test("A partial destination configuration resumes without duplicate registration")
    func retriesRetainedDestination() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        await fixture.installer.failAfterNextConfiguration()
        let app = try fixture.app()
        await app.performRefresh()
        let request = fixture.request(name: "retained-destination")
        let firstID = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: request, installer: fixture.installer))
        let first = try await fixture.result(app, firstID)
        #expect(!first.succeeded)
        #expect(first.recoveryInstructions?.contains("retained") == true)
        let retainedID = try #require(app.runners.first?.registration?.agentId)
        let recoveredReview = try #require(await app.retainedRegistrationChange(for: fixture.directory.path))
        #expect(recoveredReview.destination == request.destination)
        #expect(recoveredReview.supervision == request.supervision)
        let retryID = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: request, installer: fixture.installer))
        let retry = try await fixture.result(app, retryID)
        #expect(retry.succeeded)
        #expect(app.runners.first?.registration?.agentId == retainedID)
        #expect(await fixture.installer.calls == ["remove", "configure"])
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(".runner-monitor-registration-transition.json").path))
    }

    @MainActor
    @Test("A review cannot overwrite a replacement local registration")
    func rejectsStaleReview() async throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        await app.performRefresh()
        let request = try await app.prepareRegistrationChange(for: fixture.directory.path, account: fixture.account, name: "reviewed-name", workDirectory: "_work")
        try RegistrationTransitionFixture.writeRegistration(fixture.request().destination, id: 99, directory: fixture.directory)
        await app.performRefresh()
        let id = try #require(app.submitRegistrationChange(for: fixture.directory.path, request: request, installer: fixture.installer))
        let result = try await fixture.result(app, id)
        #expect(!result.succeeded)
        #expect(await fixture.installer.calls.isEmpty)
        #expect(app.runners.first?.registration?.agentId == 99)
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
    private var failAfterConfiguration = false
    func failAfterNextConfiguration() { failAfterConfiguration = true }
    var removalHook: (@Sendable () throws -> Void)?
    func setRemovalHook(_ hook: @escaping @Sendable () throws -> Void) { removalHook = hook }
    init(provider: RegistrationTransitionGitHub, rejectDestination: Bool) { self.provider = provider; self.rejectDestination = rejectDestination }
    func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws {}
    func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration {
        calls.append("configure")
        if rejectDestination, configuration.name != "original-runner" { rejectDestination = false; throw RunnerInstallationError.invalid("Destination rejected configuration.") }
        let registration = await provider.add(configuration)
        try RegistrationTransitionFixture.writeRegistration(configuration, id: registration.agentId, directory: directory)
        if failAfterConfiguration { failAfterConfiguration = false; throw RunnerInstallationError.invalid("Configuration completed but command feedback was interrupted.") }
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
    var incorrectNewLabels = false
    func useIncorrectNewLabels() { incorrectNewLabels = true }
    var runnerReadHook: (@Sendable () throws -> Void)?
    func setRunnerReadHook(_ hook: @escaping @Sendable () throws -> Void) { runnerReadHook = hook }
    func add(_ config: RunnerRegistrationConfiguration) -> RunnerRegistration {
        nextID += 1
        registrations[nextID] = (config.target, .init(id: nextID, name: config.name, status: "offline", busy: false, labels: (incorrectNewLabels ? ["wrong-routing"] : config.labels).enumerated().map { .init(id: $0.offset, name: $0.element, type: "custom") }))
        return .init(agentId: nextID, agentName: config.name, gitHubUrl: config.target.registrationURL.absoluteString, workFolder: config.workDirectory)
    }
    func setBusy(_ busy: Bool) {
        guard let (target, runner) = registrations[41] else { return }
        registrations[41] = (target, .init(id: runner.id, name: runner.name, status: runner.status, busy: busy, labels: runner.labels))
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
    let exitStart = Date().addingTimeInterval(-30)
    private var unloadMode: String?
    private var didBootout = false
    private var queryCount = 0
    var unloadQueries: Int { lock.withLock { queryCount } }
    func simulateUnload(mode: String) { lock.withLock { unloadMode = mode } }
    var mutations: [String] { lock.withLock { operations } }
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        lock.withLock {
            guard let unloadMode, serviceName.hasSuffix("original-runner") else { return .init(serviceName: serviceName, isLoaded: false) }
            guard didBootout else { return .init(serviceName: serviceName, isLoaded: true, pid: unloadMode == "missing-start" ? 1234 : nil, processStartedAt: unloadMode == "missing-start" ? exitStart : nil) }
            queryCount += 1
            if unloadMode == "missing-start", queryCount <= 2 { return .init(serviceName: serviceName, isLoaded: true, pid: 1234, processStartedAt: nil) }
            if unloadMode == "unknown" { return .init(serviceName: serviceName, isLoaded: false, querySucceeded: false, errorMessage: "Inspection unavailable") }
            if unloadMode == "replacement" { return .init(serviceName: serviceName, isLoaded: true, pid: 999, processStartedAt: Date()) }
            return .init(serviceName: serviceName, isLoaded: queryCount <= 2, stateDescription: queryCount <= 2 ? "stopping" : nil)
        }
    }
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws { lock.withLock { operations.append("kickstart") } }
    func enable(serviceName: String) throws { lock.withLock { operations.append("enable") } }
    func bootout(serviceName: String) throws { lock.withLock { operations.append("bootout"); didBootout = true } }
    func bootstrap(plistURL: URL) throws { lock.withLock { operations.append("bootstrap") } }
}
