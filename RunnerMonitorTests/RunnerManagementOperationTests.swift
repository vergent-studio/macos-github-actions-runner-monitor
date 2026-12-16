import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Reviewed runner management")
struct RunnerManagementOperationTests {
    @MainActor
    @Test("An unchanged stopped policy completes without changing its service")
    func unchangedPolicy() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let app = fixture.app()
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        let operationID = try #require(app.submitSupervisionChange(
            for: runner.id,
            settings: RunnerSupervisionSettings(runAtLoad: true, keepAlive: true, throttleInterval: 30, shouldBeRunning: false)
        ))
        await waitForOperation(app, operationID)
        guard case .completed(let result) = app.managementOperations[operationID]?.state else {
            Issue.record("The policy operation did not complete")
            return
        }
        #expect(result.succeeded)
        #expect(app.isAutomaticRecoveryPaused(for: runner))
        await app.performAutomaticRecovery()
        #expect(fixture.launchd.mutations.isEmpty)
        #expect(app.serviceActionRunnerIDs.isEmpty)
    }

    @MainActor
    @Test("A reviewed stopped policy preserves unrelated values and writes a backup")
    func editsStoppedPolicy() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: false)))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        let data = try Data(contentsOf: fixture.plist)
        let dictionary = try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        #expect(dictionary["RunAtLoad"] as? Bool == false)
        #expect(dictionary["KeepAlive"] as? Bool == false)
        #expect(dictionary["ThrottleInterval"] as? Int == 60)
        #expect(dictionary["CustomSetting"] as? String == "preserve")
        #expect(fixture.launchd.mutations == ["bootout"])
        #expect(result.completedSteps.contains("Backed up LaunchAgent and service reference"))
        #expect(app.runners.first?.serviceConfig?.throttleInterval == 60)
    }

    @MainActor
    @Test("Pending reviewed changes protect the service and can be cancelled")
    func pendingCancellation() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: true)
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: false), deferUntilIdle: true))
        try await Task.sleep(for: .milliseconds(60))
        #expect(app.managementOperations[id]?.state.isPending == true)
        #expect(app.hasPendingManagementOperations)
        let restart = await app.restartRunner(fixture.runner.path)
        #expect(restart == .skipped("A service action is already in progress."))
        app.cancelPendingManagementOperation(id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(app.managementOperations[id]?.state == .cancelled)
        #expect(app.serviceActionRunnerIDs.isEmpty)
        #expect(fixture.launchd.mutations.isEmpty)
    }

    @MainActor
    @Test("A pending operation runs after fresh idle evidence and rejects a changed plan")
    func deferredExecutionAndStalePlan() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: true)
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: false), deferUntilIdle: true))
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.launchd.mutations.isEmpty)
        try fixture.writeSession(busy: false)
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        #expect(fixture.launchd.mutations == ["bootout"])

        await app.performRefresh()
        let runner = try #require(app.runners.first)
        let plan = RunnerManagementPlan(title: "Change metadata", runner: runner, discoveryRootURL: fixture.root)
        var registration = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.runner.appendingPathComponent(".runner"))) as? [String: Any])
        registration["agentId"] = 999
        try JSONSerialization.data(withJSONObject: registration).write(to: fixture.runner.appendingPathComponent(".runner"))
        let stale = try #require(app.submitManagementOperation(plan) { _ in .init(outcome: .succeeded, message: "Should never execute") })
        await waitForOperation(app, stale)
        guard case .completed(let staleResult) = app.managementOperations[stale]?.state else { Issue.record("Operation unfinished"); return }
        #expect(staleResult.outcome == .skipped)
        #expect(staleResult.message.contains("configuration changed"))
    }

    @MainActor
    @Test("Invalid policy and activation failures report their completed steps")
    func validationAndPartialFailure() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let app = fixture.app()
        await app.performRefresh()
        let invalid = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 0, shouldBeRunning: false)))
        await waitForOperation(app, invalid)
        guard case .completed(let invalidResult) = app.managementOperations[invalid]?.state else { Issue.record("Operation unfinished"); return }
        #expect(invalidResult.outcome == .failed)
        #expect(fixture.launchd.mutations.isEmpty)
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: true)))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .failed)
        #expect(result.completedSteps.contains("Saved the reviewed supervision policy"))
        #expect(result.recoveryInstructions != nil)
    }

    @MainActor
    @Test("Starting with a custom policy requires fresh readiness")
    func startsWithEditedPolicy() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let runnerDirectory = fixture.runner
        let serviceName = fixture.service
        fixture.launchd.bootstrapAction = { controller, _ in
            let now = Date()
            controller.set(.init(serviceName: serviceName, isLoaded: true, pid: 4321, processStartedAt: now))
            let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: runnerDirectory.appendingPathComponent("_diag/Runner_new.log"), atomically: true, encoding: .utf8)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: true)))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        #expect(result.completedSteps.contains("Verified a fresh, ready listener"))
        #expect(fixture.launchd.mutations == ["bootout", "bootstrap", "kickstart"])
    }

    @MainActor
    @Test("A failed start restores an originally stopped service without launching it")
    func failedStartRetainsStoppedState() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        fixture.launchd.bootstrapAction = { _, _ in throw CocoaError(.fileWriteUnknown) }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: true, keepAlive: true, throttleInterval: 60, shouldBeRunning: true)))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .failed)
        #expect(fixture.launchd.mutations == ["bootout", "bootstrap"])
        let restored = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        #expect(restored["ThrottleInterval"] as? Int == 30)
        #expect(result.completedSteps.contains("Restored the original LaunchAgent policy"))
    }

    @MainActor
    @Test("A custom recovery throttle remains recognized by supervision inspection")
    func customPolicyRemainsConfigured() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: true, throttleInterval: 60, shouldBeRunning: false)))
        await waitForOperation(app, id)
        #expect(app.runners.first?.serviceConfig?.hasAutomaticSupervision == true)
        await app.performSetupPlanRefresh()
        #expect(app.setupPlanItems.first?.action == ServiceSetupActionKind.none)
        #expect(app.setupPlanItems.first?.explanation.contains("60") == true)
    }

    @MainActor
    @Test("A root selection or alias change during eligibility inspection prevents an outdated operation", arguments: [false, true])
    func rootChangedDuringInspection(_ retargetAlias: Bool) async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let app = fixture.app()
        let alias = fixture.temp.appendingPathComponent("root-alias")
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        if retargetAlias {
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
            app.discoveryRootPath = alias.path
            await Task.yield()
            while app.isRefreshing { try await Task.sleep(for: .milliseconds(5)) }
        }
        await app.performRefresh()
        let gate = InspectionGate()
        fixture.launchd.statusAction = { gate.inspect() }
        let plan = RunnerManagementPlan(title: "Original root operation", runner: runner, discoveryRootURL: retargetAlias ? alias : fixture.root)
        let id = try #require(app.submitManagementOperation(plan) { _ in .init(outcome: .succeeded, message: "Wrong root executed") })
        while !gate.entered { try await Task.sleep(for: .milliseconds(5)) }
        let other = fixture.temp.appendingPathComponent("different-root")
        if retargetAlias {
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
        } else {
            app.discoveryRootPath = other.path
        }
        gate.release()
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .skipped)
        #expect(result.message.contains("root changed"))
    }

    @MainActor
    @Test("Canonical destination aliases remain exclusive and retargeting aborts execution")
    func destinationAliasRetargetedDuringInspection() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        let alias = fixture.temp.appendingPathComponent("destination-alias")
        let other = fixture.temp.appendingPathComponent("other-root")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
        let app = fixture.app()
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        let gate = InspectionGate()
        fixture.launchd.statusAction = { gate.inspect() }
        let plan = RunnerManagementPlan(title: "Alias operation", runner: runner, discoveryRootURL: fixture.root)
        let id = try #require(app.submitManagementOperation(plan, additionalRunnerIDs: [alias.appendingPathComponent("runner-new").path]) { _ in
            .init(outcome: .succeeded, message: "Unexpected execution")
        })
        while !gate.entered { try await Task.sleep(for: .milliseconds(5)) }
        let conflicting = RunnerManagementPlan(title: "Conflicting destination", directoryURL: fixture.root.appendingPathComponent("runner-new"), discoveryRootURL: fixture.root)
        #expect(app.submitManagementOperation(conflicting) { _ in .init(outcome: .succeeded, message: "Unexpected conflict") } == nil)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: other)
        gate.release()
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .skipped)
        #expect(result.message.contains("path changed"))
        #expect(app.serviceActionRunnerIDs.isEmpty)
        #expect(fixture.launchd.mutations.isEmpty)
    }

    @MainActor
    @Test("Starting a runner clears an on-disk disabled default while preserving the selected policy")
    func startDisabledDefault() async throws {
        let fixture = try ManagementFixture()
        defer { fixture.remove() }
        var policy = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        policy["Disabled"] = true
        try PropertyListSerialization.data(fromPropertyList: policy, format: .xml, options: 0).write(to: fixture.plist)
        let runnerDirectory = fixture.runner
        let serviceName = fixture.service
        fixture.launchd.bootstrapAction = { controller, plist in
            let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil) as? [String: Any]
            guard saved?["Disabled"] as? Bool == false else { throw CocoaError(.executableNotLoadable) }
            let now = Date()
            controller.set(.init(serviceName: serviceName, isLoaded: true, pid: 4321, processStartedAt: now))
            let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: runnerDirectory.appendingPathComponent("_diag/Runner_new.log"), atomically: true, encoding: .utf8)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitSupervisionChange(for: fixture.runner.path, settings: .init(runAtLoad: false, keepAlive: false, throttleInterval: 60, shouldBeRunning: true)))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        #expect(fixture.launchd.mutations == ["bootout", "enable", "bootstrap", "kickstart"])
        #expect(app.runners.first?.serviceConfig?.throttleInterval == 60)
    }

    @MainActor
    private func waitForOperation(_ app: AppState, _ id: UUID) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while app.managementOperations[id]?.state.isFinished != true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class ManagementLaunchd: LaunchdServiceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: LaunchdServiceSnapshot] = [:]
    private var recorded: [String] = []
    var bootstrapAction: (@Sendable (ManagementLaunchd, URL) throws -> Void)?
    var statusAction: (@Sendable () -> Void)?
    var mutations: [String] { lock.withLock { recorded } }
    func set(_ snapshot: LaunchdServiceSnapshot) { lock.withLock { snapshots[snapshot.serviceName] = snapshot } }
    func readStatus(for name: String) -> LaunchdServiceSnapshot {
        statusAction?()
        return lock.withLock { snapshots[name] ?? .init(serviceName: name, isLoaded: false) }
    }
    func enable(serviceName: String) throws { lock.withLock { recorded.append("enable") } }
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws { lock.withLock { recorded.append("kickstart") } }
    func bootout(serviceName: String) throws {
        lock.withLock {
            recorded.append("bootout")
            snapshots[serviceName] = .init(serviceName: serviceName, isLoaded: false)
        }
    }
    func bootstrap(plistURL: URL) throws {
        lock.withLock { recorded.append("bootstrap") }
        try bootstrapAction?(self, plistURL)
    }
}

private struct ManagementFixture {
    let temp: URL
    let root: URL
    let runner: URL
    let agents: URL
    let plist: URL
    let launchd = ManagementLaunchd()
    let service = "actions.runner.example.runner-one"
    let startedAt = Date().addingTimeInterval(-30)

    init() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = temp.appendingPathComponent("runners")
        runner = root.appendingPathComponent("runner-one")
        agents = temp.appendingPathComponent("LaunchAgents")
        plist = agents.appendingPathComponent("actions.runner.example.runner-one.plist")
        try FileManager.default.createDirectory(at: runner.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runner.appendingPathComponent("_diag"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for file in ["bin/Runner.Listener", "bin/Runner.Worker", "config.sh", "run.sh", "svc.sh", "runsvc.sh", ".credentials"] {
            try Data("fixture".utf8).write(to: runner.appendingPathComponent(file))
        }
        let registration: [String: Any] = ["agentId": 42, "agentName": "runner-one", "poolId": 1, "gitHubUrl": "https://github.com/example-org", "workFolder": "_work"]
        try JSONSerialization.data(withJSONObject: registration).write(to: runner.appendingPathComponent(".runner"))
        try (plist.path + "\n").write(to: runner.appendingPathComponent(".service"), atomically: true, encoding: .utf8)
        let policy: [String: Any] = ["Label": service, "ProgramArguments": [runner.appendingPathComponent("runsvc.sh").path], "WorkingDirectory": runner.path, "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 30, "CustomSetting": "preserve"]
        try PropertyListSerialization.data(fromPropertyList: policy, format: .xml, options: 0).write(to: plist)
        launchd.set(.init(serviceName: service, isLoaded: true))
    }

    func writeSession(busy: Bool) throws {
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: startedAt).replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "Z")
        var lines = "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n"
        if busy { lines += "[\(stamp) INFO Terminal] WRITE LINE: Running job: Build\n" }
        try lines.write(to: runner.appendingPathComponent("_diag/Runner_current.log"), atomically: true, encoding: .utf8)
        launchd.set(.init(serviceName: service, isLoaded: true, pid: 1234, processStartedAt: startedAt))
    }

    @MainActor
    func app() -> AppState {
        let defaults = UserDefaults(suiteName: temp.lastPathComponent)!
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        return AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: agents), launchdReader: launchd, autoStartLoop: false, serviceReadinessTimeout: .milliseconds(50), setupBackupRootURL: temp.appendingPathComponent("Backups"))
    }
    func remove() { try? FileManager.default.removeItem(at: temp); UserDefaults().removePersistentDomain(forName: temp.lastPathComponent) }
}

private final class InspectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var didEnter = false
    var entered: Bool { lock.withLock { didEnter } }
    func inspect() {
        let wait = lock.withLock { if didEnter { return false }; didEnter = true; return true }
        if wait { _ = semaphore.wait(timeout: .now() + 2) }
    }
    func release() { semaphore.signal() }
}
