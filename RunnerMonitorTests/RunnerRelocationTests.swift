import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Runner relocation")
struct RunnerRelocationTests {
    @MainActor
    @Test("Relocation waits for verified unload before moving files", arguments: ["delayed", "unknown", "replacement", "missing-pid-running", "missing-start"])
    func verifiesUnloadBeforeMovement(mode: String) async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        if mode == "missing-start" { try fixture.writeSession(busy: false) }
        fixture.launchd.unloadMode = mode
        fixture.launchd.originalDirectory = fixture.runner
        if mode == "missing-start" {
            fixture.launchd.bootstrapAction = { controller, plist in
                let policy = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil) as! [String: Any]
                let directory = URL(fileURLWithPath: policy["WorkingDirectory"] as! String)
                let now = Date()
                let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
                try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: directory.appendingPathComponent("_diag/Runner_relocated.log"), atomically: true, encoding: .utf8)
                controller.set(.init(serviceName: fixture.service, isLoaded: true, pid: 8888, processStartedAt: now))
            }
        }
        let app = fixture.app()
        await app.performRefresh()
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        if mode == "delayed" || mode == "missing-start" {
            #expect(result.succeeded)
            #expect(fixture.launchd.unloadReadCount >= 3)
            #expect(!fixture.launchd.movedBeforeUnload)
        } else {
            #expect(!result.succeeded)
            #expect(FileManager.default.fileExists(atPath: fixture.runner.path))
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(!fixture.launchd.mutations.contains("bootstrap"))
            if mode == "missing-pid-running" { #expect(result.message.contains("changed while unloading")) }
        }
    }

    @MainActor
    @Test("Relocation preserves registration, custom policy and work files while updating selection")
    func relocatesStoppedRunner() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        let work = fixture.runner.appendingPathComponent("_work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: work.appendingPathComponent("artifact.txt"))
        let app = fixture.app()
        await app.performRefresh()
        app.selectedManagementRunnerID = fixture.runner.path
        app.selectedRunnerId = fixture.runner.path
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        #expect(result.resultingRunnerID == destination.path)
        #expect(app.selectedManagementRunnerID == destination.path)
        #expect(app.selectedRunnerId == destination.path)
        #expect(app.runners.first?.registration?.agentId == 42)
        #expect(app.runners.first?.directoryURL.path == destination.path)
        #expect(app.isAutomaticRecoveryPaused(for: try #require(app.runners.first)))
        await app.performAutomaticRecovery()
        #expect(!fixture.launchd.mutations.contains("bootstrap"))
        #expect(try String(contentsOf: destination.appendingPathComponent("_work/artifact.txt"), encoding: .utf8) == "keep me")
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
        let policy = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        #expect(policy["WorkingDirectory"] as? String == destination.path)
        #expect((policy["ProgramArguments"] as? [String])?.first == destination.appendingPathComponent("runsvc.sh").path)
        #expect(policy["CustomSetting"] as? String == "preserve")
    }

    @MainActor
    @Test("Relocation rejects occupied, external and symlink destinations")
    func unsafeDestinations() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        let occupied = fixture.root.appendingPathComponent("runner-occupied")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        let external = fixture.temp.appendingPathComponent("runner-external")
        let link = fixture.root.appendingPathComponent("runner-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.temp)
        let app = fixture.app()
        await app.performRefresh()
        for destination in [occupied, external, link] {
            let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
            await waitForOperation(app, id)
            guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
            #expect(result.outcome == .failed)
        }
        #expect(fixture.launchd.mutations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.runner.path))
        #expect(FileManager.default.fileExists(atPath: occupied.path))
    }

    @MainActor
    @Test("Absolute contained work paths follow relocation and external work paths remain unchanged")
    func workPaths() async throws {
        for contained in [true, false] {
            let fixture = try RelocationFixture()
            defer { fixture.remove() }
            let work = contained ? fixture.runner.appendingPathComponent("jobs") : fixture.temp.appendingPathComponent("shared-work")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            var registration = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.runner.appendingPathComponent(".runner"))) as? [String: Any])
            registration["workFolder"] = work.path
            try JSONSerialization.data(withJSONObject: registration).write(to: fixture.runner.appendingPathComponent(".runner"))
            let app = fixture.app()
            await app.performRefresh()
            let destination = fixture.root.appendingPathComponent("runner-moved")
            let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
            await waitForOperation(app, id)
            #expect(app.runners.first?.registration?.workFolder == (contained ? destination.appendingPathComponent("jobs").path : work.path))
            #expect(FileManager.default.fileExists(atPath: contained ? destination.appendingPathComponent("jobs").path : work.path))
        }
    }

    @MainActor
    @Test("Pending relocation reserves its destination and cancellation leaves all files in place")
    func pendingAndDestinationExclusion() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: true)
        let app = fixture.app()
        await app.performRefresh()
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination, deferUntilIdle: true))
        try await Task.sleep(for: .milliseconds(30))
        let addPlan = RunnerManagementPlan(title: "Install another runner", directoryURL: destination, discoveryRootURL: fixture.root)
        #expect(app.submitManagementOperation(addPlan) { _ in .init(outcome: .succeeded, message: "Unexpected") } == nil)
        app.cancelPendingManagementOperation(id)
        try await Task.sleep(for: .milliseconds(30))
        #expect(app.managementOperations[id]?.state == .cancelled)
        #expect(app.serviceActionRunnerIDs.isEmpty)
        #expect(fixture.launchd.mutations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.runner.path))
    }

    @MainActor
    @Test("A relocation start failure retains a discoverable destination and supports recovery there")
    func activationFailureKeepsDestination() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let app = fixture.app()
        await app.performRefresh()
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .failed)
        #expect(result.resultingRunnerID == destination.path)
        #expect(app.runners.first?.directoryURL.path == destination.path)
        #expect(result.recoveryInstructions?.contains(destination.path) == true)
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
    }

    @MainActor
    @Test("The running relocated service requires a fresh listener")
    func relocationFreshReadiness() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let service = fixture.service
        fixture.launchd.bootstrapAction = { controller, _ in
            let now = Date()
            controller.set(.init(serviceName: service, isLoaded: true, pid: 4321, processStartedAt: now))
            let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: destination.appendingPathComponent("_diag/Runner_new.log"), atomically: true, encoding: .utf8)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
        #expect(result.completedSteps.contains("Verified a fresh listener at the relocated installation"))
    }

    @MainActor
    @Test("Bootstrap errors restore the original installation and permit a fresh retry")
    func rollbackAndRetry() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        fixture.launchd.bootstrapAction = { _, _ in throw CocoaError(.fileWriteUnknown) }
        let app = fixture.app()
        await app.performRefresh()
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.outcome == .failed)
        #expect(result.resultingRunnerID == nil)
        #expect(FileManager.default.fileExists(atPath: fixture.runner.path))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(app.runners.first?.directoryURL.path == fixture.runner.path)
        let restored = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        #expect(restored["WorkingDirectory"] as? String == fixture.runner.path)
        fixture.launchd.bootstrapAction = nil
        fixture.launchd.set(.init(serviceName: fixture.service, isLoaded: false))
        // The old listener log has an idle session but no active job. A fresh reviewed retry is eligible.
        let retry = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, retry)
        guard case .completed(let retried) = app.managementOperations[retry]?.state else { Issue.record("Operation unfinished"); return }
        #expect(retried.succeeded)
        #expect(app.runners.count == 1)
        #expect(app.runners.first?.directoryURL.path == destination.path)
    }

    @MainActor
    @Test("Rollback preserves a newly occupied source and a valid destination")
    func rollbackOccupiedSource() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let source = fixture.runner
        let destination = fixture.root.appendingPathComponent("runner-moved")
        fixture.launchd.bootstrapAction = { _, _ in
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("external".utf8).write(to: source.appendingPathComponent("sentinel"))
            throw CocoaError(.fileWriteUnknown)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRelocation(for: source.path, destinationURL: destination))
        await waitForOperation(app, id)
        let policy = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        #expect(policy["WorkingDirectory"] as? String == destination.path)
        #expect(try String(contentsOf: source.appendingPathComponent("sentinel"), encoding: .utf8) == "external")
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".runner").path))
    }

    @MainActor
    @Test("Rollback leaves a live replacement installation in place")
    func rollbackLiveDestination() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let service = fixture.service
        fixture.launchd.bootstrapAction = { mock, _ in
            mock.set(.init(serviceName: service, isLoaded: true, pid: 5555, processStartedAt: Date()))
            throw CocoaError(.fileWriteUnknown)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        #expect(!FileManager.default.fileExists(atPath: fixture.runner.path))
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent(".runner").path))
        let policy = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        #expect(policy["WorkingDirectory"] as? String == destination.path)
        #expect(fixture.launchd.mutations == ["bootout", "bootstrap"])
    }

    @MainActor
    @Test("Rollback does not write configuration into a replaced destination")
    func rollbackReplacedDestination() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let preserved = fixture.root.appendingPathComponent("runner-preserved")
        fixture.launchd.bootstrapAction = { _, _ in
            try FileManager.default.moveItem(at: destination, to: preserved)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("external".utf8).write(to: destination.appendingPathComponent("sentinel"))
            throw CocoaError(.fileWriteUnknown)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        #expect(try String(contentsOf: destination.appendingPathComponent("sentinel"), encoding: .utf8) == "external")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent(".runner").path))
        #expect(FileManager.default.fileExists(atPath: preserved.appendingPathComponent(".runner").path))
    }

    @MainActor
    @Test("Moved service log paths retain historical failure baselines")
    func movedOutputBaselines() async throws {
        let fixture = try RelocationFixture()
        defer { fixture.remove() }
        try fixture.writeSession(busy: false)
        let stdout = fixture.runner.appendingPathComponent("stdout.log")
        let stderr = fixture.runner.appendingPathComponent("stderr.log")
        try Data().write(to: stdout)
        try Data("Stopping the runner after 10 consecutive re-tryable failures\n".utf8).write(to: stderr)
        try FileManager.default.setAttributes([.modificationDate: fixture.startedAt.addingTimeInterval(-10)], ofItemAtPath: stderr.path)
        var policy = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.plist), options: [], format: nil) as? [String: Any])
        policy["StandardOutPath"] = stdout.path
        policy["StandardErrorPath"] = stderr.path
        try PropertyListSerialization.data(fromPropertyList: policy, format: .xml, options: 0).write(to: fixture.plist)
        let destination = fixture.root.appendingPathComponent("runner-moved")
        let service = fixture.service
        fixture.launchd.bootstrapAction = { mock, _ in
            let now = Date()
            mock.set(.init(serviceName: service, isLoaded: true, pid: 9876, processStartedAt: now))
            let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: "T", with: " ")
            try "[\(stamp) INFO CommandLineParser] Adding Command: run\n[\(stamp) INFO Terminal] WRITE LINE: Listening for Jobs\n".write(to: destination.appendingPathComponent("_diag/Runner_new.log"), atomically: true, encoding: .utf8)
        }
        let app = fixture.app()
        await app.performRefresh()
        let id = try #require(app.submitRunnerRelocation(for: fixture.runner.path, destinationURL: destination))
        await waitForOperation(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("Operation unfinished"); return }
        #expect(result.succeeded)
    }

    @MainActor
    private func waitForOperation(_ app: AppState, _ id: UUID) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while app.managementOperations[id]?.state.isFinished != true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class RelocationLaunchd: LaunchdServiceControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: LaunchdServiceSnapshot] = [:]
    private var recorded: [String] = []
    var unloadMode: String?
    var originalDirectory: URL?
    private var waitingForUnload = false
    private var unloadReads = 0
    private var prematureMovement = false
    var unloadReadCount: Int { lock.withLock { unloadReads } }
    var movedBeforeUnload: Bool { lock.withLock { prematureMovement } }
    var bootstrapAction: (@Sendable (RelocationLaunchd, URL) throws -> Void)?
    var mutations: [String] { lock.withLock { recorded } }
    func set(_ snapshot: LaunchdServiceSnapshot) { lock.withLock { snapshots[snapshot.serviceName] = snapshot } }
    func readStatus(for name: String) -> LaunchdServiceSnapshot {
        lock.withLock {
            if waitingForUnload {
                unloadReads += 1
                if let originalDirectory, !FileManager.default.fileExists(atPath: originalDirectory.path) { prematureMovement = true }
                if unloadMode == "unknown" { return .init(serviceName: name, isLoaded: false, querySucceeded: false) }
                if unloadMode == "missing-pid-running" { return .init(serviceName: name, isLoaded: true, stateDescription: "running") }
                if unloadMode == "replacement" { return .init(serviceName: name, isLoaded: true, pid: 999, processStartedAt: Date()) }
                if unloadMode == "missing-start", unloadReads < 3, let old = snapshots[name] {
                    return .init(serviceName: name, isLoaded: true, pid: old.pid, runsCount: old.runsCount, stateDescription: "active", processStartedAt: nil, plistPath: old.plistPath, programPath: old.programPath, workingDirectoryPath: old.workingDirectoryPath)
                }
                if unloadReads >= 3 { waitingForUnload = false; snapshots[name] = .init(serviceName: name, isLoaded: false) }
            }
            return snapshots[name] ?? .init(serviceName: name, isLoaded: false)
        }
    }
    func enable(serviceName: String) throws { lock.withLock { recorded.append("enable") } }
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws { lock.withLock { recorded.append("kickstart") } }
    func bootout(serviceName: String) throws {
        lock.withLock {
            recorded.append("bootout")
            if unloadMode != nil { waitingForUnload = true } else { snapshots[serviceName] = .init(serviceName: serviceName, isLoaded: false) }
        }
    }
    func bootstrap(plistURL: URL) throws {
        lock.withLock { recorded.append("bootstrap") }
        try bootstrapAction?(self, plistURL)
    }
}

private struct RelocationFixture {
    let temp: URL
    let root: URL
    let runner: URL
    let agents: URL
    let plist: URL
    let launchd = RelocationLaunchd()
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
