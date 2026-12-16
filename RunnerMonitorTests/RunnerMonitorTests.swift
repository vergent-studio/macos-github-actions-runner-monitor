import Foundation
import Testing
@testable import RunnerMonitor

struct MockLaunchdStatusReader: LaunchdStatusReading {
    let snapshotsByService: [String: LaunchdServiceSnapshot]
    let defaultSnapshot: LaunchdServiceSnapshot?

    init(
        snapshotsByService: [String: LaunchdServiceSnapshot] = [:],
        defaultSnapshot: LaunchdServiceSnapshot? = nil
    ) {
        self.snapshotsByService = snapshotsByService
        self.defaultSnapshot = defaultSnapshot
    }

    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        if let snap = snapshotsByService[serviceName] {
            return snap
        }
        if let defaultSnapshot {
            return defaultSnapshot
        }
        return LaunchdServiceSnapshot(
            serviceName: serviceName,
            isLoaded: false,
            pid: nil,
            lastExitStatus: nil,
            runsCount: nil,
            stateDescription: "not loaded",
            querySucceeded: true
        )
    }
}

final class LifecycleLaunchdMock: LaunchdServiceControlling, @unchecked Sendable {
    struct Kickstart: Equatable {
        let serviceName: String
        let replacesRunningProcess: Bool
    }

    private let lock = NSLock()
    private var snapshots: [String: LaunchdServiceSnapshot]
    private var nextSnapshots: [String: [LaunchdServiceSnapshot]] = [:]
    private var operations: [Kickstart] = []
    private var unloadedServices: [String] = []
    private var loadedPlists: [URL] = []
    let didKickstart: @Sendable (LifecycleLaunchdMock, Kickstart) throws -> Void
    let didBootstrap: @Sendable (LifecycleLaunchdMock, URL) throws -> Void

    convenience init(
        snapshots: [String: LaunchdServiceSnapshot],
        didKickstart: @escaping @Sendable (LifecycleLaunchdMock, Kickstart) throws -> Void = { _, _ in }
    ) {
        self.init(snapshots: snapshots, didBootstrap: { _, _ in }, didKickstart: didKickstart)
    }

    init(
        snapshots: [String: LaunchdServiceSnapshot],
        didBootstrap: @escaping @Sendable (LifecycleLaunchdMock, URL) throws -> Void,
        didKickstart: @escaping @Sendable (LifecycleLaunchdMock, Kickstart) throws -> Void = { _, _ in }
    ) {
        self.snapshots = snapshots
        self.didBootstrap = didBootstrap
        self.didKickstart = didKickstart
    }

    var kickstarts: [Kickstart] { lock.withLock { operations } }
    var bootouts: [String] { lock.withLock { unloadedServices } }
    var bootstraps: [URL] { lock.withLock { loadedPlists } }

    func enable(serviceName: String) throws {}

    func bootout(serviceName: String) throws {
        lock.withLock {
            unloadedServices.append(serviceName)
            snapshots[serviceName] = LaunchdServiceSnapshot(serviceName: serviceName, isLoaded: false)
        }
    }

    func bootstrap(plistURL: URL) throws {
        lock.withLock { loadedPlists.append(plistURL) }
        try didBootstrap(self, plistURL)
    }

    func setStatus(_ snapshot: LaunchdServiceSnapshot) {
        lock.withLock { snapshots[snapshot.serviceName] = snapshot }
    }

    func setNextSnapshots(_ values: [LaunchdServiceSnapshot], for serviceName: String) {
        lock.withLock { nextSnapshots[serviceName] = values }
    }

    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        lock.withLock {
            if var scheduled = nextSnapshots[serviceName], !scheduled.isEmpty {
                let next = scheduled.removeFirst()
                nextSnapshots[serviceName] = scheduled
                snapshots[serviceName] = next
            }
            return snapshots[serviceName] ?? LaunchdServiceSnapshot(serviceName: serviceName, isLoaded: false)
        }
    }

    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws {
        let operation = Kickstart(serviceName: serviceName, replacesRunningProcess: replacingRunningProcess)
        lock.withLock { operations.append(operation) }
        try didKickstart(self, operation)
    }
}

@Suite("Runner Monitor Specification Tests")
struct RunnerMonitorTests {
    // MARK: - Test Fixture Helpers

    private func makeTempDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunnerMonitorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    @discardableResult
    private func createRunnerFixture(
        in rootURL: URL,
        dirName: String = "runner-1",
        agentName: String = "mac-runner-1",
        agentId: Int = 21,
        gitHubUrl: String = "https://github.com/example-org/example-repo",
        includeBOM: Bool = true,
        includeScripts: Bool = true,
        includeCredentials: Bool = true,
        includeServiceFile: Bool = true,
        includePlist: Bool = true,
        launchAgentsURL: URL,
        logsRootURL: URL,
        diagLogs: [(filename: String, content: String)] = [],
        stdoutContent: String? = nil
    ) throws -> (runnerDir: URL, serviceName: String, plistURL: URL) {
        let fm = FileManager.default
        let runnerDir = rootURL.appendingPathComponent(dirName, isDirectory: true)
        let binDir = runnerDir.appendingPathComponent("bin", isDirectory: true)
        let diagDir = runnerDir.appendingPathComponent("_diag", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: diagDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: launchAgentsURL, withIntermediateDirectories: true)

        let serviceName = "actions.runner.example-org-example-repo.\(agentName)"
        let plistURL = launchAgentsURL.appendingPathComponent("\(serviceName).plist")
        let svcLogDir = logsRootURL.appendingPathComponent(serviceName, isDirectory: true)
        try fm.createDirectory(at: svcLogDir, withIntermediateDirectories: true)

        if includeScripts {
            let scriptText = "#!/bin/bash\nexit 0\n"
            for name in ["config.sh", "run.sh", "runsvc.sh"] {
                let url = runnerDir.appendingPathComponent(name)
                try scriptText.write(to: url, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
            let binRunsvc = binDir.appendingPathComponent("runsvc.sh")
            try scriptText.write(to: binRunsvc, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binRunsvc.path)

            let svcSh = """
            #!/bin/bash
            SVC_NAME="\(serviceName)"
            """
            try svcSh.write(to: runnerDir.appendingPathComponent("svc.sh"), atomically: true, encoding: .utf8)
        }

        if includeCredentials {
            try "{}".write(to: runnerDir.appendingPathComponent(".credentials"), atomically: true, encoding: .utf8)
        }

        let runnerJSON = """
        {
          "agentId": \(agentId),
          "agentName": "\(agentName)",
          "poolId": 1,
          "poolName": "Default",
          "serverUrl": "https://pipelines.actions.githubusercontent.com/secretToken123",
          "gitHubUrl": "\(gitHubUrl)",
          "workFolder": "_work"
        }
        """
        var runnerData = Data()
        if includeBOM {
            runnerData.append(contentsOf: [0xEF, 0xBB, 0xBF])
        }
        runnerData.append(Data(runnerJSON.utf8))
        try runnerData.write(to: runnerDir.appendingPathComponent(".runner"))

        if includeServiceFile {
            try (plistURL.path + "\n").write(to: runnerDir.appendingPathComponent(".service"), atomically: true, encoding: .utf8)
        }

        let stdoutURL = svcLogDir.appendingPathComponent("stdout.log")
        let stderrURL = svcLogDir.appendingPathComponent("stderr.log")
        if let stdoutContent {
            try stdoutContent.write(to: stdoutURL, atomically: true, encoding: .utf8)
        }

        if includePlist {
            let plistDict: [String: Any] = [
                "Label": serviceName,
                "ProgramArguments": [runnerDir.appendingPathComponent("runsvc.sh").path],
                "UserName": "testuser",
                "WorkingDirectory": runnerDir.path,
                "RunAtLoad": true,
                "KeepAlive": true,
                "ThrottleInterval": 30,
                "StandardOutPath": stdoutURL.path,
                "StandardErrorPath": stderrURL.path,
                "EnvironmentVariables": ["ACTIONS_RUNNER_SVC": "1"],
                "ProcessType": "Interactive",
                "SessionCreate": true
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
            try data.write(to: plistURL)
        }

        for (index, diag) in diagLogs.enumerated() {
            let url = diagDir.appendingPathComponent(diag.filename)
            try diag.content.write(to: url, atomically: true, encoding: .utf8)
            let modDate = Date(timeIntervalSince1970: 1_760_000_000 + TimeInterval(index * 60))
            try fm.setAttributes([.modificationDate: modDate], ofItemAtPath: url.path)
        }

        return (runnerDir.resolvingSymlinksInPath(), serviceName, plistURL)
    }

    @Test("Setup inspection completes visibly even when the plan is unchanged")
    @MainActor
    func setupPlanRefreshReportsCompletion() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let preferences = try #require(UserDefaults(suiteName: UUID().uuidString))
        preferences.set(temp.path, forKey: "RunnerMonitor.discoveryRootPath")
        preferences.set(10.0, forKey: "RunnerMonitor.refreshIntervalSeconds")
        preferences.set(500, forKey: "RunnerMonitor.maxDisplayedLogLines")
        preferences.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        preferences.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        preferences.set(false, forKey: "RunnerMonitor.notifyOnJobs")
        let app = AppState(userDefaults: preferences, autoStartLoop: false)
        await app.performSetupPlanRefresh()
        #expect(app.setupPlanItems.isEmpty)
        #expect(app.setupPlanScanState == .completed)
        let firstCompletion = try #require(app.lastSetupPlanRefreshAt)
        await app.performSetupPlanRefresh()
        #expect(app.setupPlanScanState == .completed)
        #expect(try #require(app.lastSetupPlanRefreshAt) >= firstCompletion)
        app.showManagement(.settings)
        #expect(app.managementDestination == .settings)
        #expect(app.discoveryRootPath == temp.path)
        #expect(app.refreshIntervalSeconds == 10)
        #expect(app.maxDisplayedLogLines == 500)
        #expect(!app.notifyOnFailures && !app.notifyOnRestarts && !app.notifyOnJobs)
    }

    @Test("Management navigation preserves preferences and selects a warning's runner")
    @MainActor
    func managementNavigationSelectsAffectedRunner() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [:])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        app.showManagement(.runners, runnerID: fixture.runnerDir.path)
        #expect(app.managementDestination == .runners)
        #expect(app.selectedManagementRunnerID == fixture.runnerDir.path)
        app.showManagement(.settings)
        #expect(app.managementDestination == .settings)
        app.showManagement(.runners)
        #expect(app.selectedManagementRunnerID == fixture.runnerDir.path)
        #expect(app.discoveryRootPath == temp.path)
        #expect(launchd.kickstarts.isEmpty)
    }

    @Test("Setup inspection distinguishes a missing root from an empty plan")
    @MainActor
    func setupPlanRefreshReportsAccessFailure() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let preferences = try #require(UserDefaults(suiteName: UUID().uuidString))
        preferences.set(temp.appendingPathComponent("missing").path, forKey: "RunnerMonitor.discoveryRootPath")
        let app = AppState(userDefaults: preferences, autoStartLoop: false)
        await app.performSetupPlanRefresh()
        guard case .failed(let reason) = app.setupPlanScanState else {
            Issue.record("A missing discovery directory should report an inspection failure.")
            return
        }
        #expect(!reason.isEmpty)
        #expect(app.lastSetupPlanRefreshAt == nil)
        #expect(app.setupPlanItems.isEmpty)
    }

    @Test("A superseded setup scan cannot replace the latest completion")
    @MainActor
    func setupPlanRefreshDiscardsSupersededResult() async throws {
        let preferences = try #require(UserDefaults(suiteName: UUID().uuidString))
        let gate = SetupPlanInspectionGate()
        let app = AppState(userDefaults: preferences, autoStartLoop: false, setupPlanLoader: { _ in
            try await gate.read()
        })
        let first = Task { await app.performSetupPlanRefresh() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await gate.callCount == 0 && clock.now < deadline { await Task.yield() }
        try #require(await gate.callCount == 1)
        #expect(app.setupPlanScanState == .scanning)
        await app.performSetupPlanRefresh()
        #expect(app.setupPlanScanState == .completed)
        let newestCompletion = try #require(app.lastSetupPlanRefreshAt)
        await gate.finishFirst()
        await first.value
        #expect(app.setupPlanScanState == .completed)
        #expect(app.lastSetupPlanRefreshAt == newestCompletion)
    }

    @Test("Setup completion inspects the current discovery root and retains action results")
    @MainActor
    func setupCompletionInspectsCurrentDiscoveryRoot() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let stopped = LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true)
        let resumeKickstart = DispatchSemaphore(value: 0)
        let launchd = LifecycleLaunchdMock(snapshots: [fixture.serviceName: stopped]) { mock, operation in
            guard resumeKickstart.wait(timeout: .now() + 5) == .success else {
                throw CocoaError(.fileReadUnknown)
            }
            let startedAt = Date()
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: operation.serviceName, isLoaded: true, pid: 1001, processStartedAt: startedAt
            ))
            try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_recovered.log", at: startedAt, messages: [
                "INFO MessageListener] Session created."
            ])
        }
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        let setup = Task { await app.applyServiceSupervisionSetup() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while launchd.kickstarts.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        defer { resumeKickstart.signal() }
        try #require(launchd.kickstarts.count == 1)
        app.discoveryRootPath = temp.appendingPathComponent("missing").path
        resumeKickstart.signal()
        await setup.value

        #expect(app.setupActionResults[fixture.runnerDir.path] == .activation(.recovered))
        #expect(app.setupPlanItems.isEmpty)
        guard case .failed = app.setupPlanScanState else {
            Issue.record("Setup completion should report the current root's inspection failure.")
            return
        }
        #expect(app.lastSetupPlanRefreshAt == nil)
    }

    @Test("Dashboard starts only the selected loaded, stopped runner and Refresh is read-only")
    @MainActor
    func dashboardStartsLoadedStoppedRunner() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("actions-runners")
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let runner = try createRunnerFixture(in: root, launchAgentsURL: launchAgents, logsRootURL: logs)
        let other = try createRunnerFixture(
            in: root, dirName: "runner-2", agentName: "mac-runner-2",
            launchAgentsURL: launchAgents, logsRootURL: logs
        )
        let launchd = LifecycleLaunchdMock(snapshots: [
            runner.serviceName: LaunchdServiceSnapshot(serviceName: runner.serviceName, isLoaded: true, runsCount: 1),
            other.serviceName: LaunchdServiceSnapshot(serviceName: other.serviceName, isLoaded: true)
        ]) { mock, operation in
            let startedAt = Date()
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: operation.serviceName, isLoaded: true, pid: 1001, runsCount: 2, processStartedAt: startedAt
            ))
            try Self.writeListenerLog(
                in: runner.runnerDir, file: "Runner_new.log", at: startedAt, messages: [
                    "INFO Listener] Version: 2.329.0",
                    "INFO Terminal] WRITE LINE: Listening for Jobs",
                    "INFO Terminal] WRITE LINE: Running job: build"
                ]
            )
        }
        let app = try serviceActionApp(in: root, launchAgents: launchAgents, launchd: launchd)

        await app.performRefresh()
        #expect(launchd.kickstarts.isEmpty)
        #expect(app.runners.first(where: { $0.id == runner.runnerDir.path })?.status == .stopped)

        let outcome = await app.restartRunner(runner.runnerDir.path)

        #expect(outcome == .recovered)
        #expect(app.serviceActionResults[runner.runnerDir.path] == .recovered)
        #expect(app.runners.first(where: { $0.id == runner.runnerDir.path })?.status == .busy)
        #expect(launchd.kickstarts == [
            LifecycleLaunchdMock.Kickstart(serviceName: runner.serviceName, replacesRunningProcess: false)
        ])
    }

    @Test("Restart waits for fresh readiness and excludes an overlapping request")
    @MainActor
    func dashboardRestartsIdleRunnerWithFreshReadiness() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let previousStart = Date().addingTimeInterval(-10)
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_previous.log", at: previousStart, messages: [
            "INFO MessageListener] Session created.",
            "INFO Terminal] WRITE LINE: Listening for Jobs"
        ])
        let launchd = LifecycleLaunchdMock(snapshots: [
            fixture.serviceName: LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, pid: 1001, runsCount: 1,
                processStartedAt: previousStart
            )
        ]) { mock, operation in
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: operation.serviceName, isLoaded: true, pid: 1002, runsCount: 2,
                processStartedAt: Date()
            ))
        }
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        #expect(app.runners.first?.status == .idle)

        let action = Task { await app.restartRunner(fixture.runnerDir.path) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while launchd.kickstarts.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(launchd.kickstarts == [
            LifecycleLaunchdMock.Kickstart(serviceName: fixture.serviceName, replacesRunningProcess: true)
        ])
        try await Task.sleep(for: .milliseconds(300))
        #expect(app.serviceActionRunnerIDs.contains(fixture.runnerDir.path))
        #expect(app.serviceActionResults[fixture.runnerDir.path] == nil)
        #expect(await app.restartRunner(fixture.runnerDir.path) == .skipped("A service action is already in progress."))

        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_replacement.log", at: Date(), messages: [
            "INFO MessageListener] Session created."
        ])
        #expect(await action.value == .recovered)
        #expect(launchd.kickstarts.count == 1)
        #expect(app.serviceActionRunnerIDs.isEmpty)
    }

    @Test("Restart rechecks activity and skips busy or indeterminate listeners")
    @MainActor
    func dashboardRestartSkipsUnsafeActivity() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let processStart = Date().addingTimeInterval(-10)
        let launchd = LifecycleLaunchdMock(snapshots: [
            fixture.serviceName: LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, pid: 1001, processStartedAt: processStart
            )
        ])
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_current.log", at: processStart, messages: [
            "INFO Terminal] WRITE LINE: Listening for Jobs"
        ])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        #expect(app.runners.first?.status == .idle)

        let planID = UUID().uuidString
        let jobID = UUID().uuidString
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_current.log", at: processStart, messages: [
            "INFO Terminal] WRITE LINE: Listening for Jobs",
            "INFO JobDispatcher] Job request 1 for plan \(planID) job \(jobID) received."
        ])
        let pending = await app.restartRunner(fixture.runnerDir.path)
        #expect(pending == .skipped("Runner is executing a CI job."))

        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_current.log", at: processStart, messages: [
            "INFO Terminal] WRITE LINE: Listening for Jobs",
            "INFO Terminal] WRITE LINE: Running job: deploy"
        ])
        let busy = await app.restartRunner(fixture.runnerDir.path)
        #expect(busy == .skipped("Runner is executing a CI job."))

        launchd.setStatus(LaunchdServiceSnapshot(
            serviceName: fixture.serviceName, isLoaded: true, pid: 1002, processStartedAt: Date()
        ))
        let unknown = await app.restartRunner(fixture.runnerDir.path)
        #expect(unknown == .skipped("Unable to determine whether the current listener is running a job."))
        #expect(launchd.kickstarts.isEmpty)
    }

    @Test("A rejected registration requires a fresh attempt; a stale log times out")
    @MainActor
    func dashboardRestartDistinguishesRegistrationRejectionAndTimeout() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let rejection = "ERR Terminal] WRITE ERROR: Failed to create a session. The runner registration has been deleted from the server, please re-configure."
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_previous.log",
                                  at: Date().addingTimeInterval(-10), messages: [rejection])
        let stopped = LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true)
        let launchd = LifecycleLaunchdMock(snapshots: [fixture.serviceName: stopped]) { mock, operation in
            let processStart = Date()
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: operation.serviceName, isLoaded: true, pid: 1002, processStartedAt: processStart
            ))
            if mock.kickstarts.count > 1 {
                try Self.writeListenerLog(
                    in: fixture.runnerDir, file: "Runner_new.log", at: processStart, messages: [rejection]
                )
                mock.setStatus(stopped)
            }
        }
        let app = try serviceActionApp(
            in: temp, launchAgents: fixture.launchAgents, launchd: launchd, timeout: .milliseconds(150)
        )
        await app.performRefresh()

        let timedOut = await app.restartRunner(fixture.runnerDir.path)
        #expect(timedOut == .timedOut("The replacement service did not report a ready listener. Check the runner diagnostics."))

        launchd.setStatus(stopped)
        let rejected = await app.restartRunner(fixture.runnerDir.path)
        #expect(rejected == .failed("GitHub rejected the runner registration. Reconfigure this runner with GitHub."))
        #expect(launchd.kickstarts.count == 2)
    }

    @Test("Restart sends an unloaded LaunchAgent to supervision setup")
    @MainActor
    func dashboardRestartRoutesUnloadedServiceToSetup() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [:])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()

        let result = await app.restartRunner(fixture.runnerDir.path)
        #expect(result.requiresSetup)
        #expect(launchd.kickstarts.isEmpty)
    }

    @Test("Restart validates the effective executable on disk and in launchd")
    @MainActor
    func dashboardRestartValidatesEffectiveExecutable() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let wrapper = fixture.runnerDir.appendingPathComponent("runsvc.sh").path
        let stopped = LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true)
        let launchd = LifecycleLaunchdMock(snapshots: [
            fixture.serviceName: LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, programPath: wrapper,
                workingDirectoryPath: fixture.launchAgents.path
            )
        ], didBootstrap: { mock, _ in
            let now = Date()
            mock.setStatus(.init(serviceName: fixture.serviceName, isLoaded: true, pid: 501, processStartedAt: now))
            try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_repair.log", at: now, messages: [
                "INFO Terminal] WRITE LINE: Listening for Jobs"
            ])
        })
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()

        #expect(await app.restartRunner(fixture.runnerDir.path).requiresSetup)
        #expect(launchd.kickstarts.isEmpty)

        launchd.setStatus(.init(serviceName: fixture.serviceName, isLoaded: true, programPath: "/bin/false"))
        #expect(await app.restartRunner(fixture.runnerDir.path).requiresSetup)
        #expect(launchd.kickstarts.isEmpty)

        launchd.setStatus(stopped)
        var plist = try Self.readPlist(fixture.plistURL)
        plist["Program"] = "/bin/false"
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: fixture.plistURL)
        #expect(await app.restartRunner(fixture.runnerDir.path).requiresSetup)
        #expect(launchd.kickstarts.isEmpty)

        await app.applyServiceSupervisionSetup()
        #expect(app.setupActionResults[fixture.runnerDir.path] == .activation(.recovered))
        let repaired = try Self.readPlist(fixture.plistURL)
        #expect(repaired["Program"] == nil)
        #expect((repaired["ProgramArguments"] as? [String])?.first == wrapper)
    }

    @Test("Restart skips a replacement process that appeared after the activity check")
    @MainActor
    func dashboardRestartSkipsProcessReplacementDuringCheck() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let previousStart = Date().addingTimeInterval(-30)
        let idle = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName, isLoaded: true, pid: 1001, runsCount: 1, processStartedAt: previousStart
        )
        let launchd = LifecycleLaunchdMock(snapshots: [fixture.serviceName: idle])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_idle.log", at: previousStart, messages: [
            "INFO Terminal] WRITE LINE: Listening for Jobs"
        ])
        await app.performRefresh()

        launchd.setNextSnapshots([idle, .init(
            serviceName: fixture.serviceName, isLoaded: true, pid: 1002, runsCount: 2, processStartedAt: Date()
        )], for: fixture.serviceName)
        #expect(await app.restartRunner(fixture.runnerDir.path) ==
            .skipped("The LaunchAgent changed while checking runner activity. Try again."))
        #expect(launchd.kickstarts.isEmpty)
    }

    private func restartFixture(in root: URL) throws -> (runnerDir: URL, serviceName: String, launchAgents: URL, plistURL: URL) {
        let launchAgents = root.appendingPathComponent("LaunchAgents")
        let fixture = try createRunnerFixture(
            in: root, launchAgentsURL: launchAgents, logsRootURL: root.appendingPathComponent("Logs")
        )
        return (fixture.runnerDir, fixture.serviceName, launchAgents, fixture.plistURL)
    }

    @MainActor
    private func serviceActionApp(
        in root: URL, launchAgents: URL, launchd: any LaunchdStatusReading,
        timeout: Duration = .seconds(2)
    ) throws -> AppState {
        let defaults = try #require(UserDefaults(suiteName: "RunnerMonitorTests.\(UUID())"))
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        return AppState(
            userDefaults: defaults,
            discovery: RunnerDiscovery(launchAgentsDirectoryURL: launchAgents),
            launchdReader: launchd,
            autoStartLoop: false,
            serviceReadinessTimeout: timeout,
            setupBackupRootURL: root.appendingPathComponent("Backups")
        )
    }

    private static func writeListenerLog(in runnerDir: URL, file: String, at time: Date, messages: [String]) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
        let timestamp = formatter.string(from: time)
        let text = messages.map { "[\(timestamp) \($0)" }.joined(separator: "\n") + "\n"
        try text.write(to: runnerDir.appendingPathComponent("_diag/\(file)"), atomically: true, encoding: .utf8)
    }

    // MARK: - 1. Single runner discovery

    @Test("1. Single runner discovery")
    func singleRunnerDiscovery() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        _ = try createRunnerFixture(
            in: root,
            dirName: "runner-1",
            agentName: "alpha-runner-1",
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidates = discovery.discoverRunners(in: root)

        #expect(candidates.count == 1)
        #expect(candidates[0].registration?.agentName == "alpha-runner-1")
        #expect(candidates[0].registration?.repositoryDisplayName == "example-org/example-repo")
        #expect(candidates[0].hasValidBinaries == true)
        #expect(candidates[0].hasCredentials == true)
        #expect(candidates[0].serviceConfig?.isInstalled == true)
    }

    // MARK: - 2. Multiple runner discovery

    @Test("2. Multiple runner discovery")
    func multipleRunnerDiscovery() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        for i in 1...3 {
            _ = try createRunnerFixture(
                in: root,
                dirName: "runner-\(i)",
                agentName: "mac-runner-\(i)",
                agentId: 20 + i,
                launchAgentsURL: launchAgents,
                logsRootURL: logs
            )
        }

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidates = discovery.discoverRunners(in: root)

        #expect(candidates.count == 3)
        #expect(candidates.map { $0.registration?.agentName } == ["mac-runner-1", "mac-runner-2", "mac-runner-3"])
    }

    // MARK: - 3. Missing root directory

    @Test("3. Missing root directory")
    func missingRootDirectory() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let nonExistentRoot = temp.appendingPathComponent("does-not-exist")

        let discovery = RunnerDiscovery()
        let candidates = discovery.discoverRunners(in: nonExistentRoot)
        #expect(candidates.isEmpty)
        #expect(AggregateRunnerStatus.resolve(from: []) == .unknown)
    }

    // MARK: - 4. Empty root directory

    @Test("4. Empty root directory")
    func emptyRootDirectory() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let root = temp.appendingPathComponent("actions-runners")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let discovery = RunnerDiscovery()
        let candidates = discovery.discoverRunners(in: root)
        #expect(candidates.isEmpty)
    }

    // MARK: - 5. Malformed .runner file

    @Test("5. Malformed .runner file resolves to Not configured")
    func malformedRunnerFile() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )
        // Corrupt .runner with invalid JSON
        try "{ invalid json".write(to: fixture.runnerDir.appendingPathComponent(".runner"), atomically: true, encoding: .utf8)

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidates = discovery.discoverRunners(in: root)
        #expect(candidates.count == 1)

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidates[0],
            launchdSnapshot: nil,
            logSnapshot: RunnerLogSnapshot()
        ).runner

        #expect(resolved.status == .notConfigured)
        #expect(resolved.statusExplanation.contains("Malformed .runner"))
    }

    // MARK: - 6. Missing .service file

    @Test("6. Missing .service file resolves to Not installed")
    func missingServiceFile() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        _ = try createRunnerFixture(
            in: root,
            includeServiceFile: false,
            includePlist: false,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidates = discovery.discoverRunners(in: root)
        #expect(candidates.count == 1)

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidates[0],
            launchdSnapshot: nil,
            logSnapshot: RunnerLogSnapshot()
        ).runner

        #expect(resolved.status == .notInstalled)
    }

    // MARK: - 7. Missing LaunchAgent property list

    @Test("7. Missing LaunchAgent property list referenced by .service resolves to Failed")
    func missingLaunchAgentPlist() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        _ = try createRunnerFixture(
            in: root,
            includeServiceFile: true,
            includePlist: false,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidates = discovery.discoverRunners(in: root)
        #expect(candidates.count == 1)

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidates[0],
            launchdSnapshot: nil,
            logSnapshot: RunnerLogSnapshot()
        ).runner

        #expect(resolved.status == .failed)
        #expect(resolved.statusExplanation.contains("missing"))
    }

    // MARK: - 8. Running and idle runner

    @Test("8. Running and idle runner resolves to Idle")
    func runningAndIdleRunner() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let diagLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:40Z INFO Listener] Version: 2.337.0
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-171740-utc.log", diagLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logReader = RunnerLogReader()
        let logSnap = logReader.readSnapshot(for: candidate)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 4821,
            lastExitStatus: 0,
            runsCount: 1,
            stateDescription: "running"
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(candidate: candidate, launchdSnapshot: launchdSnap, logSnapshot: logSnap).runner

        #expect(resolved.status == .idle)
        #expect(resolved.servicePID == 4821)
        #expect(resolved.runnerVersion == "2.337.0")
        #expect(AggregateRunnerStatus.resolve(from: [resolved]) == .allIdle)
    }

    // MARK: - 9. Running and busy runner

    @Test("9. Running and busy runner resolves to Busy with job details")
    func runningAndBusyRunner() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let diagLog = """
        [2026-10-15 22:30:00Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 22:30:02Z INFO Terminal] WRITE LINE: 2026-10-15 22:30:02Z: Listening for Jobs
        [2026-10-15 22:32:36Z INFO Terminal] WRITE LINE: 2026-10-15 22:32:36Z: Running job: build-and-test
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-223000-utc.log", diagLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logReader = RunnerLogReader()
        let logSnap = logReader.readSnapshot(for: candidate)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 4821,
            lastExitStatus: 0,
            runsCount: 1,
            stateDescription: "running"
        )

        let resolver = RunnerStatusResolver()
        let output = resolver.resolve(candidate: candidate, launchdSnapshot: launchdSnap, logSnapshot: logSnap)

        #expect(output.runner.status == .busy)
        #expect(output.runner.currentJob?.jobName == "build-and-test")
        #expect(output.runner.currentJob?.startedAt != nil)
        #expect(AggregateRunnerStatus.resolve(from: [output.runner]) == .busy)
    }

    // MARK: - 10. Job completion transition

    @Test("10. Job completion transitions from Busy back to Idle and emits jobCompleted event")
    func jobCompletionTransition() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let busyLog = """
        [2026-10-15 22:30:00Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 22:30:02Z INFO Terminal] WRITE LINE: 2026-10-15 22:30:02Z: Listening for Jobs
        [2026-10-15 22:32:36Z INFO Terminal] WRITE LINE: 2026-10-15 22:32:36Z: Running job: macOS Build
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-223000-utc.log", busyLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let logReader = RunnerLogReader()
        let resolver = RunnerStatusResolver()
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 4821,
            lastExitStatus: 0,
            runsCount: 1,
            stateDescription: "running"
        )

        let candidate1 = try #require(discovery.discoverRunners(in: root).first)
        let busyRunner = resolver.resolve(
            candidate: candidate1,
            launchdSnapshot: launchdSnap,
            logSnapshot: logReader.readSnapshot(for: candidate1)
        ).runner
        #expect(busyRunner.status == .busy)

        // Append job completion line
        let completedLog = busyLog + "\n[2026-10-15 22:32:54Z INFO Terminal] WRITE LINE: 2026-10-15 22:32:54Z: Job macOS Build completed with result: Succeeded\n"
        let logFileURL = fixture.runnerDir.appendingPathComponent("_diag/Runner_20261015-223000-utc.log")
        try completedLog.write(to: logFileURL, atomically: true, encoding: .utf8)

        let candidate2 = try #require(discovery.discoverRunners(in: root).first)
        let afterOutput = resolver.resolve(
            candidate: candidate2,
            launchdSnapshot: launchdSnap,
            logSnapshot: logReader.readSnapshot(for: candidate2),
            previousRunner: busyRunner
        )

        #expect(afterOutput.runner.status == .idle)
        #expect(afterOutput.runner.currentJob == nil)
        #expect(afterOutput.runner.lastCompletedJob?.jobName == "macOS Build")
        #expect(afterOutput.runner.lastCompletedJob?.result == "Succeeded")
        #expect(afterOutput.emittedEvents.contains(where: { $0.kind == .jobCompleted }))
    }

    // MARK: - 11. Service stopped state

    @Test("11. Service stopped state resolves to Stopped")
    func serviceStoppedState() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: false,
            pid: nil,
            lastExitStatus: 0,
            stateDescription: "not loaded"
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: launchdSnap,
            logSnapshot: RunnerLogSnapshot()
        ).runner

        #expect(resolved.status == .stopped)
    }

    // MARK: - 12. Crash and automatic restart

    @Test("12. Crash and automatic restart increments restart count and transitions back to Idle")
    func crashAndAutomaticRestart() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let diagLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-171740-utc.log", diagLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logReader = RunnerLogReader()
        let resolver = RunnerStatusResolver()

        // Initial running state (PID 1001)
        let initialRunner = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true, pid: 1001, runsCount: 1, stateDescription: "running"),
            logSnapshot: logReader.readSnapshot(for: candidate)
        ).runner
        #expect(initialRunner.status == .idle)
        #expect(initialRunner.restartCount == 0)

        // Crash while launchd is waiting to respawn
        let crashingOutput = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true, pid: nil, lastExitStatus: 1, runsCount: 1, stateDescription: "waiting"),
            logSnapshot: logReader.readSnapshot(for: candidate),
            previousRunner: initialRunner
        )
        #expect(crashingOutput.runner.status == .restarting)
        #expect(crashingOutput.runner.restartCount == 1)
        #expect(crashingOutput.emittedEvents.contains(where: { $0.kind == .serviceRestarted }))

        // Replacement process starts (PID 1002) and writes new ready log
        let newDiagLog = """
        [2026-10-15 17:18:15Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:18:17Z INFO Terminal] WRITE LINE: 2026-10-15 17:18:17Z: Listening for Jobs
        """
        let newLogURL = fixture.runnerDir.appendingPathComponent("_diag/Runner_20261015-171815-utc.log")
        try newDiagLog.write(to: newLogURL, atomically: true, encoding: .utf8)

        let refreshedCandidate = try #require(discovery.discoverRunners(in: root).first)
        let recoveredOutput = resolver.resolve(
            candidate: refreshedCandidate,
            launchdSnapshot: LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true, pid: 1002, runsCount: 2, stateDescription: "running"),
            logSnapshot: logReader.readSnapshot(for: refreshedCandidate),
            previousRunner: crashingOutput.runner
        )
        #expect(recoveredOutput.runner.status == .idle)
        #expect(recoveredOutput.runner.servicePID == 1002)
        #expect(recoveredOutput.runner.restartCount == 1)
    }

    // MARK: - 13. Repeated crash / failed startup

    @Test("13. Repeated crash or fatal startup failure resolves to Failed with failure reason")
    func repeatedCrashFailedStartup() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let stdoutFatal = """
        Starting Runner listener with startup type: service
        Started listener process, pid: 5011
        Runner listener exited with error code 2
        Runner listener exit with retryable error, re-launch runner in 5 seconds.
        Stopping the runner after 10 consecutive re-tryable failures
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            stdoutContent: stdoutFatal
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logReader = RunnerLogReader()
        let logSnap = logReader.readSnapshot(for: candidate)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: nil,
            lastExitStatus: 1,
            runsCount: 10,
            stateDescription: "exited"
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(candidate: candidate, launchdSnapshot: launchdSnap, logSnapshot: logSnap).runner

        #expect(resolved.status == .failed)
        #expect(resolved.lastFailureMessage?.contains("10 consecutive") == true)
    }

    // MARK: - 14. Stale log handling

    @Test("14. Stale log handling: new service process does not inherit Busy or Idle from an exited or older session log")
    func staleLogHandling() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        // Old session log that was Busy when the process died 1 hour ago
        let staleLog = """
        [2026-10-15 10:00:00Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 10:00:02Z INFO Terminal] WRITE LINE: 2026-10-15 10:00:02Z: Listening for Jobs
        [2026-10-15 10:05:00Z INFO Terminal] WRITE LINE: 2026-10-15 10:05:00Z: Running job: stale-job-from-earlier
        [2026-10-15 11:05:00Z INFO MessageListener] Late log line from the previous session
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-100000-utc.log", staleLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logReader = RunnerLogReader()
        let logSnap = logReader.readSnapshot(for: candidate)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 9999,
            runsCount: 1,
            stateDescription: "running"
        )

        // New process started at 11:00:00Z (after 10:05:00Z stale log)
        let newProcessStart = RunnerLogReader.parseUTCTimestamp("2026-10-15 11:00:00Z")!
        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: launchdSnap,
            logSnapshot: logSnap,
            processStartedAt: newProcessStart
        ).runner

        #expect(resolved.status == .starting)
        #expect(resolved.currentJob == nil)
    }

    // MARK: - 15. Inaccessible files

    @Test("15. Inaccessible log files produce Unknown status with explanation without crashing")
    func inaccessibleFiles() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let candidate = try #require(RunnerDiscovery(launchAgentsDirectoryURL: launchAgents).discoverRunners(in: root).first)
        let inaccessibleLogSnap = RunnerLogSnapshot(
            hasRunSessionLog: false,
            logAccessError: "Permission denied reading Runner_20261015-171740-utc.log"
        )
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 4111,
            runsCount: 1,
            stateDescription: "running"
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: launchdSnap,
            logSnapshot: inaccessibleLogSnap
        ).runner

        #expect(resolved.status == .unknown)
        #expect(resolved.statusExplanation.contains("Permission denied"))
    }

    // MARK: - 16. Contradictory status evidence

    @Test("16. Contradictory status evidence resolves to Unknown with explanation")
    func contradictoryStatusEvidence() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let candidate = try #require(RunnerDiscovery(launchAgentsDirectoryURL: launchAgents).discoverRunners(in: root).first)
        // Contradictory launchd output: state claims "running" but pid is nil
        let contradictoryLaunchd = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: nil,
            stateDescription: "running",
            querySucceeded: true
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: contradictoryLaunchd,
            logSnapshot: RunnerLogSnapshot()
        ).runner

        #expect(resolved.status == .unknown)
        #expect(resolved.statusExplanation.contains("Contradictory"))
    }

    // MARK: - 17. Log rotation / truncation

    @Test("17. Log rotation and truncation are handled safely without stale cursor errors")
    func logRotationAndTruncation() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let initialLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        [2026-10-15 17:20:00Z INFO Terminal] WRITE LINE: 2026-10-15 17:20:00Z: Running job: long-job-with-lots-of-padding
        """ + "\n" + String(repeating: "# padding line\n", count: 50)

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-171740-utc.log", initialLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let logReader = RunnerLogReader()

        let candidate1 = try #require(discovery.discoverRunners(in: root).first)
        let snap1 = logReader.readSnapshot(for: candidate1)
        #expect(snap1.currentJob?.jobName == "long-job-with-lots-of-padding")

        // Truncate the existing log file to a much shorter file (idle only)
        let truncatedLog = """
        [2026-10-15 18:00:00Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 18:00:02Z INFO Terminal] WRITE LINE: 2026-10-15 18:00:02Z: Listening for Jobs
        """
        let logURL = fixture.runnerDir.appendingPathComponent("_diag/Runner_20261015-171740-utc.log")
        try truncatedLog.write(to: logURL, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: logURL.path)

        let candidate2 = try #require(discovery.discoverRunners(in: root).first)
        let snap2 = logReader.readSnapshot(for: candidate2)
        #expect(snap2.isReady == true)
        #expect(snap2.currentJob == nil)
    }

    @Test("Selected-runner maintenance changes only that runner; fleet maintenance includes both")
    @MainActor
    func maintenanceScopesMutations() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let first = try restartFixture(in: temp)
        let second = try createRunnerFixture(in: temp, dirName: "runner-2", agentName: "second",
            launchAgentsURL: first.launchAgents, logsRootURL: temp.appendingPathComponent("Logs"))
        try Self.removeSupervisionPolicy(from: first.plistURL)
        let secondBefore = try Self.removeSupervisionPolicy(from: second.plistURL)
        let launchd = LifecycleLaunchdMock(snapshots: [:])
        let app = try serviceActionApp(in: temp, launchAgents: first.launchAgents, launchd: launchd)
        await app.performRefresh()
        app.isFleetMaintenanceSelected = true
        app.showManagement(.runners, runnerID: first.runnerDir.path)
        #expect(app.managementSection == .maintenance)
        #expect(!app.isFleetMaintenanceSelected)
        await app.applyServiceSupervisionSetup(for: first.runnerDir.path, startServices: false)
        #expect(app.setupActionResults.keys.sorted() == [first.runnerDir.path])
        #expect(try Data(contentsOf: second.plistURL) == secondBefore)
        #expect(app.runners.first { $0.id == first.runnerDir.path }?.serviceConfig?.hasAutomaticSupervision == true)
        #expect(app.runners.first { $0.id == second.runnerDir.path }?.serviceConfig?.hasAutomaticSupervision == false)
        await app.applyServiceSupervisionSetup(startServices: false)
        #expect(app.setupActionResults.count == 2)
        #expect(app.runners.allSatisfy { $0.serviceConfig?.hasAutomaticSupervision == true })
        #expect(launchd.bootstraps.isEmpty && launchd.bootouts.isEmpty && launchd.kickstarts.isEmpty)
    }

    @Test("Automatic recovery enables missing supervision and verifies fresh listener readiness", arguments: ["policy", "service"])
    @MainActor
    func automaticRecoveryRepairsMissingPolicy(mode: String) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let fixture = try createRunnerFixture(in: temp,
            includeServiceFile: mode != "service", includePlist: mode != "service",
            launchAgentsURL: launchAgents, logsRootURL: temp.appendingPathComponent("Logs"))
        if mode == "policy" { try Self.removeSupervisionPolicy(from: fixture.plistURL) }
        let launchd = LifecycleLaunchdMock(snapshots: [:], didBootstrap: { mock, _ in
            let started = Date()
            mock.setStatus(.init(serviceName: fixture.serviceName, isLoaded: true, pid: 509, processStartedAt: started))
            try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_recovered.log", at: started,
                messages: ["INFO MessageListener] Session created."])
        })
        let app = try serviceActionApp(in: temp, launchAgents: launchAgents, launchd: launchd)
        await app.performRefresh()
        #expect(app.runners.first?.servicePID == nil)
        #expect(await app.restartRunner(fixture.runnerDir.path).requiresSetup)
        await app.performAutomaticRecovery()
        #expect(app.serviceActionResults[fixture.runnerDir.path] == .recovered)
        #expect(app.runners.first?.status == .idle)
        #expect(app.runners.first?.serviceConfig?.hasAutomaticSupervision == true)
        #expect(app.setupActionResults[fixture.runnerDir.path] == .activation(.recovered))
        #expect(launchd.bootstraps.count == 1)
        await app.performAutomaticRecovery()
        #expect(launchd.bootstraps.count == 1)
    }

    @Test("Automatic recovery backs off and stops after three failures")
    @MainActor
    func automaticRecoveryBoundsRetries() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [:], didBootstrap: { _, _ in
            throw CocoaError(.executableNotLoadable)
        })
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        let now = Date()
        await app.performAutomaticRecovery(now: now)
        #expect(launchd.bootstraps.count == 1)
        await app.performAutomaticRecovery(now: now.addingTimeInterval(59))
        #expect(launchd.bootstraps.count == 1)
        await app.performAutomaticRecovery(now: now.addingTimeInterval(60))
        await app.performAutomaticRecovery(now: now.addingTimeInterval(180))
        await app.performAutomaticRecovery(now: now.addingTimeInterval(900))
        #expect(launchd.bootstraps.count == 3)
        #expect(app.automaticRecoveryMessages[fixture.runnerDir.path]?.contains("stopped after 3 attempts") == true)
    }

    @Test("Automatic recovery respects persisted pauses, global pause, and disabled plist")
    @MainActor
    func automaticRecoveryRespectsPauses() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [:])
        let defaults = try #require(UserDefaults(suiteName: "RunnerMonitorTests.Pauses.\(UUID())"))
        defaults.set(temp.path, forKey: "RunnerMonitor.discoveryRootPath")
        func makeApp() -> AppState {
            AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: fixture.launchAgents),
                launchdReader: launchd, autoStartLoop: false)
        }
        let app = makeApp()
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        app.setAutomaticRecoveryPaused(true, for: runner)
        let relaunched = makeApp()
        await relaunched.performRefresh()
        #expect(relaunched.isAutomaticRecoveryPaused(for: runner))
        await relaunched.performAutomaticRecovery()
        relaunched.setAutomaticRecoveryPaused(false, for: runner)
        relaunched.automaticRecoveryEnabled = false
        await relaunched.performAutomaticRecovery()
        relaunched.automaticRecoveryEnabled = true
        var plist = try Self.readPlist(fixture.plistURL)
        plist["Disabled"] = true
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: fixture.plistURL)
        await relaunched.performAutomaticRecovery()
        #expect(launchd.bootstraps.isEmpty && launchd.kickstarts.isEmpty && launchd.bootouts.isEmpty)
        #expect(relaunched.automaticRecoveryMessages[runner.id]?.contains("Disabled") == true)
    }

    @Test("Automatic recovery rechecks running service state after an observed stop")
    @MainActor
    func automaticRecoverySkipsServiceThatStarted() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [:])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        launchd.setStatus(.init(serviceName: fixture.serviceName, isLoaded: true, pid: 99))
        let original = try Data(contentsOf: fixture.plistURL)
        await app.performAutomaticRecovery()
        #expect(try Data(contentsOf: fixture.plistURL) == original)
        #expect(launchd.bootstraps.isEmpty && launchd.kickstarts.isEmpty && launchd.bootouts.isEmpty)
    }

    @Test("Automatic recovery never replaces a process that starts immediately before kickstart")
    @MainActor
    func automaticRecoverySkipsLateStart() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let stopped = LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true)
        let launchd = LifecycleLaunchdMock(snapshots: [fixture.serviceName: stopped])
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        let running = LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true, pid: 777)
        // Plan, automatic inspection, apply precheck, and prepared inspection all see stopped.
        // The lifecycle's final inspection observes that launchd has already started a process.
        launchd.setNextSnapshots([stopped, stopped, stopped, stopped, running], for: fixture.serviceName)
        await app.performAutomaticRecovery()
        #expect(launchd.kickstarts.isEmpty && launchd.bootstraps.isEmpty && launchd.bootouts.isEmpty)
        #expect(app.setupActionResults[fixture.runnerDir.path] == .activation(.skipped("Service started before automatic recovery. No restart performed.")))
    }

    @Test("A configured policy never claims runtime health or that no action is needed")
    func configuredPolicyDoesNotClaimRuntimeHealth() {
        #expect(ServiceSetupActionKind.none.rawValue == "Supervision policy configured")
    }

    @Test("Supervision setup recovers a loaded, stopped LaunchAgent and preserves unrelated plist settings")
    @MainActor
    func setupRecoversLoadedStoppedRunner() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let original = try Self.removeSupervisionPolicy(from: fixture.plistURL)
        let stderr = temp.appendingPathComponent("Logs/\(fixture.serviceName)/stderr.log")
        try "Failed: previous listener crashed\n".write(to: stderr, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: stderr.path)
        let launchd = LifecycleLaunchdMock(snapshots: [
            fixture.serviceName: LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, lastExitStatus: 0, runsCount: 1
            )
        ], didBootstrap: { mock, url in
            let plist = try Self.readPlist(url)
            guard plist["KeepAlive"] as? Bool == true,
                  plist["RunAtLoad"] as? Bool == true,
                  plist["ThrottleInterval"] as? Int == 30 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let processStart = Date()
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, pid: 702,
                processStartedAt: processStart
            ))
            try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_recovery.log", at: processStart, messages: [
                "INFO MessageListener] Session created."
            ])
        })
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)

        await app.performRefresh()
        #expect(app.runners.first?.serviceConfig?.hasAutomaticSupervision == false)

        await app.applyServiceSupervisionSetup()

        #expect(app.setupActionResults[fixture.runnerDir.path] == .activation(.recovered))
        #expect(app.runners.first?.serviceConfig?.hasAutomaticSupervision == true)
        #expect(app.runners.first?.status == .idle)
        #expect(launchd.bootouts == [fixture.serviceName])
        #expect(launchd.bootstraps.map(\.path) == [fixture.plistURL.path])
        let updated = try Self.readPlist(fixture.plistURL)
        #expect(updated["ProgramArguments"] as? [String] == [fixture.runnerDir.appendingPathComponent("runsvc.sh").path, "--fixture"])
        #expect(updated["Nice"] as? Int == 12)
        let backup = temp.appendingPathComponent("Backups/\(fixture.serviceName)/\(fixture.plistURL.lastPathComponent)")
        #expect(try Data(contentsOf: backup) == original)
        let updatedBytes = try Data(contentsOf: fixture.plistURL)

        await app.applyServiceSupervisionSetup()

        #expect(app.setupActionResults[fixture.runnerDir.path] == .alreadyConfigured)
        #expect(try Data(contentsOf: fixture.plistURL) == updatedBytes)
        #expect(try Data(contentsOf: backup) == original)
        #expect(launchd.bootouts == [fixture.serviceName])
        #expect(launchd.bootstraps.count == 1)
        #expect(launchd.kickstarts.isEmpty)
    }

    @Test("Setup reports a fresh fatal listener failure even when its wrapper exits zero and continues with the remaining runners")
    @MainActor
    func setupReportsWrapperExitAndContinues() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let failure = try createRunnerFixture(
            in: temp, dirName: "runner-1", agentName: "example-first",
            launchAgentsURL: launchAgents, logsRootURL: logs
        )
        let busy = try createRunnerFixture(
            in: temp, dirName: "runner-2", agentName: "example-second",
            launchAgentsURL: launchAgents, logsRootURL: logs
        )
        let healthy = try createRunnerFixture(
            in: temp, dirName: "runner-3", agentName: "example-third",
            launchAgentsURL: launchAgents, logsRootURL: logs
        )
        let stdout = logs.appendingPathComponent("\(failure.serviceName)/stdout.log")
        try "Runner listener exit with terminated error\n".write(to: stdout, atomically: true, encoding: .utf8)
        try Self.removeSupervisionPolicy(from: failure.plistURL)
        let busyPlist = try Self.removeSupervisionPolicy(from: busy.plistURL)
        let previousStart = Date().addingTimeInterval(-10)
        try Self.writeListenerLog(in: busy.runnerDir, file: "Runner_current.log", at: previousStart, messages: [
            "INFO MessageListener] Session created."
        ])
        let launchd = LifecycleLaunchdMock(snapshots: [
            failure.serviceName: LaunchdServiceSnapshot(serviceName: failure.serviceName, isLoaded: true, lastExitStatus: 0, runsCount: 1),
            busy.serviceName: LaunchdServiceSnapshot(serviceName: busy.serviceName, isLoaded: true, pid: 801, processStartedAt: previousStart),
            healthy.serviceName: LaunchdServiceSnapshot(serviceName: healthy.serviceName, isLoaded: true, lastExitStatus: 0, runsCount: 1)
        ], didBootstrap: { mock, url in
            guard url.lastPathComponent == failure.plistURL.lastPathComponent else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let output = try FileHandle(forWritingTo: stdout)
            defer { try? output.close() }
            try output.seekToEnd()
            try output.write(contentsOf: Data("Runner listener fail to start: fixture listener rejected startup\n".utf8))
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: failure.serviceName, isLoaded: true, lastExitStatus: 0, runsCount: 2
            ))
            try Self.writeListenerLog(in: busy.runnerDir, file: "Runner_current.log", at: previousStart, messages: [
                "INFO MessageListener] Session created.",
                "INFO Terminal] WRITE LINE: Running job: integration-tests"
            ])
        }, didKickstart: { mock, operation in
            guard operation.serviceName == healthy.serviceName else { throw CocoaError(.fileReadCorruptFile) }
            let processStart = Date()
            mock.setStatus(LaunchdServiceSnapshot(
                serviceName: healthy.serviceName, isLoaded: true, pid: 802, processStartedAt: processStart
            ))
            try Self.writeListenerLog(in: healthy.runnerDir, file: "Runner_recovery.log", at: processStart, messages: [
                "INFO MessageListener] Session created."
            ])
        })
        let app = try serviceActionApp(in: temp, launchAgents: launchAgents, launchd: launchd)

        await app.performRefresh()
        #expect(app.runners.first(where: { $0.id == busy.runnerDir.path })?.status == .idle)
        await app.applyServiceSupervisionSetup()

        #expect(app.setupActionResults[failure.runnerDir.path] == .activation(.failed(
            "The listener failed to start. Runner listener fail to start: fixture listener rejected startup"
        )))
        #expect(app.setupActionResults[busy.runnerDir.path] == .activation(.skipped("Runner is executing a CI job.")))
        #expect(try Data(contentsOf: busy.plistURL) == busyPlist)
        #expect(app.setupActionResults[healthy.runnerDir.path] == .activation(.recovered))
        #expect(app.runners.first(where: { $0.id == failure.runnerDir.path })?.serviceConfig?.hasAutomaticSupervision == true)
        #expect(launchd.bootouts == [failure.serviceName])
        #expect(launchd.kickstarts == [
            LifecycleLaunchdMock.Kickstart(serviceName: healthy.serviceName, replacesRunningProcess: false)
        ])
    }

    private static func readPlist(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
    }

    @discardableResult
    private static func removeSupervisionPolicy(from plistURL: URL) throws -> Data {
        var plist = try readPlist(plistURL)
        plist["RunAtLoad"] = false
        plist.removeValue(forKey: "KeepAlive")
        plist["ThrottleInterval"] = 10
        let arguments = try #require(plist["ProgramArguments"] as? [String])
        plist["ProgramArguments"] = arguments + ["--fixture"]
        plist["Nice"] = 12
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL)
        return data
    }

    // MARK: - 18. Idempotent service setup

    @Test("18. Idempotent service setup generates valid plist and detects no changes needed on second run")
    func idempotentServiceSetup() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let backups = temp.appendingPathComponent("Backups")
        let root = temp.appendingPathComponent("actions-runners")

        _ = try createRunnerFixture(
            in: root,
            includeServiceFile: false,
            includePlist: false,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        let setupManager = ServiceSetupManager(
            discovery: RunnerDiscovery(launchAgentsDirectoryURL: launchAgents),
            launchdReader: MockLaunchdStatusReader(),
            launchAgentsDirectoryURL: launchAgents,
            logsRootDirectoryURL: logs,
            userName: "testuser",
            homeDirectoryURL: temp
        )

        // First run: should propose installAndConfigure
        let plan1 = setupManager.buildSetupPlan(in: root)
        #expect(plan1.count == 1)
        #expect(plan1[0].action == .installAndConfigure)

        try setupManager.applyConfiguration(for: plan1[0], backupRootURL: backups)

        // Second run: should propose .none (already configured idempotently)
        let plan2 = setupManager.buildSetupPlan(in: root)
        #expect(plan2.count == 1)
        #expect(plan2[0].action == .none)
    }

    // MARK: - 19. Invalid service configuration recovery

    @Test("19. Invalid service configuration is detected and repaired")
    func invalidServiceConfigRecovery() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let backups = temp.appendingPathComponent("Backups")
        let root = temp.appendingPathComponent("actions-runners")

        let fixture = try createRunnerFixture(
            in: root,
            includeServiceFile: true,
            includePlist: true,
            launchAgentsURL: launchAgents,
            logsRootURL: logs
        )

        // Break the plist WorkingDirectory
        let brokenPlist: [String: Any] = [
            "Label": fixture.serviceName,
            "ProgramArguments": ["/nonexistent/runsvc.sh"],
            "WorkingDirectory": "/wrong/directory"
        ]
        let brokenData = try PropertyListSerialization.data(fromPropertyList: brokenPlist, format: .xml, options: 0)
        try brokenData.write(to: fixture.plistURL)

        let setupManager = ServiceSetupManager(
            discovery: RunnerDiscovery(launchAgentsDirectoryURL: launchAgents),
            launchdReader: MockLaunchdStatusReader(),
            launchAgentsDirectoryURL: launchAgents,
            logsRootDirectoryURL: logs,
            userName: "testuser",
            homeDirectoryURL: temp
        )

        let plan = setupManager.buildSetupPlan(in: root)
        #expect(plan.count == 1)
        #expect(plan[0].action == .repairInvalidConfiguration)

        let backup = try setupManager.applyConfiguration(for: plan[0], backupRootURL: backups)
        #expect(backup?.backedUpPlistURL != nil)

        // After repair, discovery should report zero validation issues
        let afterCandidate = try #require(RunnerDiscovery(launchAgentsDirectoryURL: launchAgents).discoverRunners(in: root).first)
        #expect(afterCandidate.serviceConfig?.validationIssues.isEmpty == true)
        #expect(afterCandidate.serviceConfig?.isInstalled == true)
    }

    // MARK: - 20. Intentional service shutdown behavior

    @Test("20. Intentional service shutdown resolves to Stopped rather than Failed")
    func intentionalServiceShutdown() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let cleanExitLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        [2026-10-15 23:14:07Z INFO Listener] Runner execution been cancelled.
        [2026-10-15 23:14:07Z INFO Terminal] WRITE LINE: Exiting...
        """
        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [("Runner_20261015-171740-utc.log", cleanExitLog)]
        )

        let discovery = RunnerDiscovery(launchAgentsDirectoryURL: launchAgents)
        let candidate = try #require(discovery.discoverRunners(in: root).first)
        let logSnap = RunnerLogReader().readSnapshot(for: candidate)

        // Service was intentionally unloaded (`isLoaded == false`, exit status nil or 0)
        let unloadedLaunchd = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: false,
            pid: nil,
            lastExitStatus: nil,
            stateDescription: "not loaded"
        )

        let resolver = RunnerStatusResolver()
        let resolved = resolver.resolve(
            candidate: candidate,
            launchdSnapshot: unloadedLaunchd,
            logSnapshot: logSnap
        ).runner

        #expect(resolved.status == .stopped)
    }

    // MARK: - Additional Security & Format Tests

    @Test("SecretRedactor redacts GitHub tokens, Bearer headers, and pipeline URL tokens")
    func secretRedaction() {
        let raw = """
        Authorization: Bearer ghp_1234567890abcdefghijklmnopqrstuv
        Token is github_pat_11AABBCCDDEEFF00112233445566778899
        ServerUrl: https://pipelinesghubeus13.actions.githubusercontent.com/AbCdEfGhIjKlMnOpQrStUvWxYz0123456789/
        Adding option 'token': 'secret_reg_token_value'
        """
        let redacted = SecretRedactor.redact(raw)

        #expect(!redacted.contains("ghp_1234567890"))
        #expect(!redacted.contains("github_pat_11AABB"))
        #expect(!redacted.contains("AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"))
        #expect(!redacted.contains("secret_reg_token_value"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("Configure-only diagnostic log is skipped in favor of latest run session log")
    func skipsConfigureOnlyLog() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let runLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        [2026-10-15 22:32:36Z INFO Terminal] WRITE LINE: 2026-10-15 22:32:36Z: Running job: Build and Test
        [2026-10-15 22:32:54Z INFO Terminal] WRITE LINE: 2026-10-15 22:32:54Z: Job Build and Test completed with result: Succeeded
        """
        let configureLog = """
        [2026-10-15 23:14:26Z INFO CommandLineParser] Adding Command: configure
        [2026-10-15 23:14:26Z INFO ConfigurationManager] ConfigureAsync
        """

        _ = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [
                ("Runner_20261015-171740-utc.log", runLog),
                ("Runner_20261015-231426-utc.log", configureLog)
            ]
        )

        let candidate = try #require(RunnerDiscovery(launchAgentsDirectoryURL: launchAgents).discoverRunners(in: root).first)
        let logSnap = RunnerLogReader().readSnapshot(for: candidate)

        #expect(logSnap.hasRunSessionLog == true)
        #expect(logSnap.sessionLogURL?.lastPathComponent == "Runner_20261015-171740-utc.log")
        #expect(logSnap.lastCompletedJob?.jobName == "Build and Test")
    }

    @Test("Selects newest active run session log when older exited run logs exist")
    func selectsNewestRunSessionLogWhenOlderExitedLogExists() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        let root = temp.appendingPathComponent("actions-runners")

        let olderExitedRunLog = """
        [2026-10-15 17:17:40Z INFO CommandLineParser] Adding Command: run
        [2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: 2026-10-15 17:17:42Z: Listening for Jobs
        [2026-10-15 22:48:27Z INFO Listener] Runner execution been cancelled.
        [2026-10-15 22:48:27Z INFO Terminal] WRITE LINE: Exiting...
        """
        let removeLog = """
        [2026-10-15 23:14:24Z INFO CommandLineParser] Adding Command: remove
        [2026-10-15 23:14:24Z INFO ConfigurationManager] UnconfigureAsync
        """
        let newerActiveRunLog = """
        [2026-10-16 06:12:59Z INFO CommandLineParser] Adding Command: run
        [2026-10-16 06:13:02Z INFO Terminal] WRITE LINE: 2026-10-16 06:13:02Z: Listening for Jobs
        """

        let fixture = try createRunnerFixture(
            in: root,
            launchAgentsURL: launchAgents,
            logsRootURL: logs,
            diagLogs: [
                ("Runner_20261015-171740-utc.log", olderExitedRunLog),
                ("Runner_20261015-231424-utc.log", removeLog),
                ("Runner_20261016-061259-utc.log", newerActiveRunLog)
            ]
        )

        let candidate = try #require(RunnerDiscovery(launchAgentsDirectoryURL: launchAgents).discoverRunners(in: root).first)
        let logSnap = RunnerLogReader().readSnapshot(for: candidate)
        let launchdSnap = LaunchdServiceSnapshot(
            serviceName: fixture.serviceName,
            isLoaded: true,
            pid: 3840,
            runsCount: 1,
            stateDescription: "active"
        )
        let resolved = RunnerStatusResolver().resolve(
            candidate: candidate,
            launchdSnapshot: launchdSnap,
            logSnapshot: logSnap
        ).runner

        #expect(logSnap.sessionLogURL?.lastPathComponent == "Runner_20261016-061259-utc.log")
        #expect(logSnap.sessionExited == false)
        #expect(resolved.status == .idle)
    }

    @Test("Restart All reports each runner's outcome and continues after failures")
    @MainActor
    func dashboardRestartAllReportsMixedOutcomes() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let logs = temp.appendingPathComponent("Logs")
        func makeRunner(_ number: Int) throws -> (runnerDir: URL, serviceName: String, plistURL: URL) {
            try createRunnerFixture(
                in: temp, dirName: "runner-\(number)", agentName: "mac-runner-\(number)",
                launchAgentsURL: launchAgents, logsRootURL: logs
            )
        }

        let failed = try makeRunner(1)
        let stopped = try makeRunner(2)
        let timedOut = try makeRunner(3)
        let idle = try makeRunner(4)
        let busy = try makeRunner(5)
        let unknown = try makeRunner(6)
        let needsSetup = try makeRunner(7)
        let previousStart = Date().addingTimeInterval(-10)
        let ready = "INFO Terminal] WRITE LINE: Listening for Jobs"
        try Self.writeListenerLog(
            in: idle.runnerDir, file: "Runner_previous.log", at: previousStart, messages: [ready]
        )
        try Self.writeListenerLog(
            in: busy.runnerDir, file: "Runner_previous.log", at: previousStart,
            messages: [ready, "INFO Terminal] WRITE LINE: Running job: build"]
        )
        let launchd = LifecycleLaunchdMock(snapshots: [
            failed.serviceName: .init(serviceName: failed.serviceName, isLoaded: true),
            stopped.serviceName: .init(serviceName: stopped.serviceName, isLoaded: true),
            timedOut.serviceName: .init(serviceName: timedOut.serviceName, isLoaded: true),
            idle.serviceName: .init(
                serviceName: idle.serviceName, isLoaded: true, pid: 1004, processStartedAt: previousStart
            ),
            busy.serviceName: .init(
                serviceName: busy.serviceName, isLoaded: true, pid: 1005, processStartedAt: previousStart
            ),
            unknown.serviceName: .init(
                serviceName: unknown.serviceName, isLoaded: true, pid: 1006, processStartedAt: previousStart
            )
        ]) { mock, operation in
            if operation.serviceName == failed.serviceName {
                throw CocoaError(.fileWriteNoPermission)
            }
            let startedAt = Date()
            mock.setStatus(.init(
                serviceName: operation.serviceName, isLoaded: true, pid: 2001, processStartedAt: startedAt
            ))
            if operation.serviceName != timedOut.serviceName {
                let runnerDir = operation.serviceName == stopped.serviceName ? stopped.runnerDir : idle.runnerDir
                try Self.writeListenerLog(
                    in: runnerDir, file: "Runner_replacement.log", at: startedAt, messages: [ready]
                )
            }
        }
        let app = try serviceActionApp(
            in: temp, launchAgents: launchAgents, launchd: launchd, timeout: .milliseconds(150)
        )
        await app.performRefresh()

        let outcomes = await app.restartAllRunners()

        #expect(outcomes.count == 7)
        #expect(outcomes == app.serviceActionResults)
        #expect(outcomes[stopped.runnerDir.path] == .recovered)
        #expect(outcomes[idle.runnerDir.path] == .recovered)
        #expect(outcomes[failed.runnerDir.path]?.message.contains("Could not start the LaunchAgent") == true)
        #expect(outcomes[timedOut.runnerDir.path]?.message.hasPrefix("Timed out.") == true)
        #expect(outcomes[busy.runnerDir.path] == .skipped("Runner is executing a CI job."))
        #expect(outcomes[unknown.runnerDir.path]?.message.contains("Unable to determine") == true)
        #expect(outcomes[needsSetup.runnerDir.path]?.requiresSetup == true)
        #expect(launchd.kickstarts == [
            .init(serviceName: failed.serviceName, replacesRunningProcess: false),
            .init(serviceName: stopped.serviceName, replacesRunningProcess: false),
            .init(serviceName: timedOut.serviceName, replacesRunningProcess: false),
            .init(serviceName: idle.serviceName, replacesRunningProcess: true)
        ])
    }

    @Test("Restart All reserves queued and completed runners for the entire batch")
    @MainActor
    func dashboardRestartAllExcludesOverlappingRestarts() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let first = try restartFixture(in: temp)
        let second = try createRunnerFixture(
            in: temp, dirName: "runner-2", agentName: "mac-runner-2",
            launchAgentsURL: first.launchAgents, logsRootURL: temp.appendingPathComponent("Logs")
        )
        let launchd = LifecycleLaunchdMock(snapshots: [
            first.serviceName: .init(serviceName: first.serviceName, isLoaded: true),
            second.serviceName: .init(serviceName: second.serviceName, isLoaded: true)
        ]) { mock, operation in
            mock.setStatus(.init(
                serviceName: operation.serviceName, isLoaded: true, pid: 2001, processStartedAt: Date()
            ))
        }
        let app = try serviceActionApp(
            in: temp, launchAgents: first.launchAgents, launchd: launchd, timeout: .seconds(2)
        )
        await app.performRefresh()

        let batch = Task { await app.restartAllRunners() }
        func waitForKickstart(of serviceName: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(1))
            while !launchd.kickstarts.contains(where: { $0.serviceName == serviceName }) && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(launchd.kickstarts.contains { $0.serviceName == serviceName })
        }
        let overlap = RunnerServiceActionResult.skipped("A service action is already in progress.")
        try await waitForKickstart(of: first.serviceName)
        #expect(app.isRestartingAll)
        #expect(await app.restartRunner(second.runnerDir.path) == overlap)

        let ready = ["INFO Terminal] WRITE LINE: Listening for Jobs"]
        try Self.writeListenerLog(in: first.runnerDir, file: "Runner_new.log", at: Date(), messages: ready)
        try await waitForKickstart(of: second.serviceName)
        #expect(app.serviceActionResults[first.runnerDir.path] == .recovered)
        #expect(await app.restartRunner(first.runnerDir.path) == overlap)

        try Self.writeListenerLog(in: second.runnerDir, file: "Runner_new.log", at: Date(), messages: ready)
        let outcomes = await batch.value
        #expect(outcomes == [first.runnerDir.path: .recovered, second.runnerDir.path: .recovered])
        #expect(launchd.kickstarts.map(\.serviceName) == [first.serviceName, second.serviceName])
        #expect(!app.isRestartingAll)
        #expect(app.serviceActionRunnerIDs.isEmpty)
    }

    @Test("Restart All skips a runner that accepts a job before its turn")
    @MainActor
    func dashboardRestartAllSkipsNewlyBusyRunner() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let first = try restartFixture(in: temp)
        let second = try createRunnerFixture(
            in: temp, dirName: "runner-2", agentName: "mac-runner-2",
            launchAgentsURL: first.launchAgents, logsRootURL: temp.appendingPathComponent("Logs")
        )
        let previousStart = Date().addingTimeInterval(-10)
        let ready = "INFO Terminal] WRITE LINE: Listening for Jobs"
        try Self.writeListenerLog(
            in: second.runnerDir, file: "Runner_current.log", at: previousStart, messages: [ready]
        )
        let launchd = LifecycleLaunchdMock(snapshots: [
            first.serviceName: .init(serviceName: first.serviceName, isLoaded: true),
            second.serviceName: .init(
                serviceName: second.serviceName, isLoaded: true, pid: 1002, processStartedAt: previousStart
            )
        ]) { mock, operation in
            guard operation.serviceName == first.serviceName else { return }
            let startedAt = Date()
            mock.setStatus(.init(
                serviceName: operation.serviceName, isLoaded: true, pid: 2001, processStartedAt: startedAt
            ))
            try Self.writeListenerLog(
                in: second.runnerDir, file: "Runner_current.log", at: previousStart,
                messages: [ready, "INFO Terminal] WRITE LINE: Running job: build"]
            )
            try Self.writeListenerLog(
                in: first.runnerDir, file: "Runner_new.log", at: startedAt, messages: [ready]
            )
        }
        let app = try serviceActionApp(in: temp, launchAgents: first.launchAgents, launchd: launchd)
        await app.performRefresh()
        #expect(app.runners.first { $0.id == second.runnerDir.path }?.status == .idle)

        let outcomes = await app.restartAllRunners()

        #expect(outcomes[first.runnerDir.path] == .recovered)
        #expect(outcomes[second.runnerDir.path] == .skipped("Runner is executing a CI job."))
        #expect(launchd.kickstarts.map(\.serviceName) == [first.serviceName])
        #expect(app.runners.first { $0.id == second.runnerDir.path }?.status == .busy)
    }

    @Test("Restart All retains its skip after an individual restart finishes")
    @MainActor
    func dashboardKeepsBatchAndIndividualResults() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fixture = try restartFixture(in: temp)
        let launchd = LifecycleLaunchdMock(snapshots: [
            fixture.serviceName: LaunchdServiceSnapshot(serviceName: fixture.serviceName, isLoaded: true)
        ]) { mock, operation in
            mock.setStatus(.init(
                serviceName: operation.serviceName, isLoaded: true, pid: 1001, processStartedAt: Date()
            ))
        }
        let app = try serviceActionApp(in: temp, launchAgents: fixture.launchAgents, launchd: launchd)
        await app.performRefresh()
        let id = fixture.runnerDir.path
        let individual = Task { await app.restartRunner(id) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while launchd.kickstarts.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!launchd.kickstarts.isEmpty)

        let skip = RunnerServiceActionResult.skipped("A service action is already in progress.")
        #expect(await app.restartAllRunners() == [id: skip])
        try Self.writeListenerLog(in: fixture.runnerDir, file: "Runner_replacement.log", at: Date(), messages: [
            "INFO Terminal] WRITE LINE: Listening for Jobs"
        ])
        #expect(await individual.value == .recovered)
        #expect(app.serviceActionResults[id] == .recovered)
        #expect(app.restartAllResults[id] == skip)
        #expect(launchd.kickstarts.count == 1)
    }

    @Test("Read-only verification of live ~/actions-runners installations if present")
    func readOnlyLiveRunnersVerification() throws {
        let liveRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("actions-runners", isDirectory: true)
        guard FileManager.default.fileExists(atPath: liveRoot.path) else {
            return
        }

        let discovery = RunnerDiscovery()
        let logReader = RunnerLogReader()
        let launchdReader = LaunchdStatusReader()
        let resolver = RunnerStatusResolver()

        let candidates = discovery.discoverRunners(in: liveRoot)

        for candidate in candidates {
            let logSnap = logReader.readSnapshot(for: candidate)
            let launchdSnap = candidate.serviceConfig.map { launchdReader.readStatus(for: $0.serviceName) }
            let resolved = resolver.resolve(
                candidate: candidate,
                launchdSnapshot: launchdSnap,
                logSnapshot: logSnap
            ).runner

            #expect(!resolved.id.isEmpty)
            #expect(!resolved.displayName.isEmpty)
        }

        let livePlan = ServiceSetupManager().buildSetupPlan(in: liveRoot)
        #expect(livePlan.count == candidates.count)
    }
}

extension RunnerMonitorTests {
    @MainActor
    @Test("Dashboard attributes a PR job to its Worker repository instead of the runner registration")
    func dashboardShowsActivePullRequest() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let (app, _) = try makeJobContextFixture(
            in: temp,
            listener: listenerJob(jobID: jobID),
            workers: [
                workerJob(jobID: jobID),
                workerJob(
                    jobID: "23885cb4-7c53-4e67-a3a0-37511eb3fd64",
                    loggedAt: "22:36:02",
                    repository: "another-org/unrelated"
                )
            ]
        )

        await app.performRefresh()

        let runner = try #require(app.runners.first)
        let job = try #require(runner.currentJob)
        #expect(runner.status == .busy)
        #expect(runner.registration?.repositoryDisplayName == "registration-org")
        #expect(job.jobName == "Build and Test")
        #expect(job.elapsedDuration(at: Date(timeIntervalSince1970: 1_792_103_850)) == 90)
        #expect(job.repository == "work-org/project")
        #expect(job.pullRequestNumber == 71)
    }

    @MainActor
    @Test("Dashboard reads the PR number from a pull request target's GitHub event")
    func dashboardShowsPullRequestTarget() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let (app, _) = try makeJobContextFixture(
            in: temp,
            listener: listenerJob(jobID: jobID),
            workers: [workerJob(
                jobID: jobID,
                eventName: "pull_request_target",
                ref: "refs/heads/main",
                eventFields: #",{"k":"event","v":{"t":2,"d":[{"k":"number","v":71.0},{"k":"pull_request","v":{"t":2,"d":[{"k":"number","v":71.0}]}}]}}"#
            )]
        )

        await app.performRefresh()

        #expect(app.runners.first?.currentJob?.repository == "work-org/project")
        #expect(app.runners.first?.currentJob?.pullRequestNumber == 71)
    }

    @MainActor
    @Test("A branch or tag job displays its repository without a PR", arguments: ["refs/heads/main", "refs/tags/v1.2.3"])
    func dashboardShowsRepositoryForPushJob(ref: String) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let (app, _) = try makeJobContextFixture(
            in: temp,
            listener: listenerJob(jobID: jobID),
            workers: [workerJob(jobID: jobID, eventName: "push", ref: ref)]
        )

        await app.performRefresh()

        let job = try #require(app.runners.first?.currentJob)
        #expect(job.repository == "work-org/project")
        #expect(job.pullRequestNumber == nil)
    }

    @MainActor
    @Test("Incomplete Worker data leaves job name and elapsed time visible", arguments: [
        "missing", "malformed", "mismatched", "invalid repository"
    ])
    func dashboardKeepsJobDetailsWithoutContext(workerKind: String) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let workers: [String]
        switch workerKind {
        case "malformed":
            workers = ["[2026-10-15 22:36:01Z INFO Worker] Job message:\n {not valid json"]
        case "mismatched":
            workers = [workerJob(jobID: "23885cb4-7c53-4e67-a3a0-37511eb3fd64")]
        case "invalid repository":
            workers = [workerJob(jobID: jobID, repository: "https://github.com/work-org/project")]
        default:
            workers = []
        }
        let (app, _) = try makeJobContextFixture(in: temp, listener: listenerJob(jobID: jobID), workers: workers)

        await app.performRefresh()

        let job = try #require(app.runners.first?.currentJob)
        #expect(job.jobName == "Build and Test")
        #expect(job.elapsedDuration(at: Date(timeIntervalSince1970: 1_792_103_850)) == 90)
        #expect(job.repository == nil)
        #expect(job.pullRequestNumber == nil)
    }

    @MainActor
    @Test("Dashboard clears the previous PR after completion and a same-name job starts")
    func dashboardClearsContextBetweenJobs() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let listener = listenerJob(jobID: jobID)
        let (app, diag) = try makeJobContextFixture(in: temp, listener: listener, workers: [workerJob(jobID: jobID)])
        let logURL = diag.appendingPathComponent("Runner_20261015-223000-utc.log")

        await app.performRefresh()
        #expect(app.runners.first?.currentJob?.pullRequestNumber == 71)

        let completed = listener + "[2026-10-15 22:38:00Z INFO Terminal] WRITE LINE: 2026-10-15 22:38:00Z: Job Build and Test completed with result: Succeeded\n"
        try completed.write(to: logURL, atomically: true, encoding: .utf8)

        await app.performRefresh()
        #expect(app.runners.first?.status == .idle)
        #expect(app.runners.first?.currentJob == nil)

        let next = completed + "[2026-10-15 22:38:10Z INFO Terminal] WRITE LINE: 2026-10-15 22:38:10Z: Running job: Build and Test\n"
        try next.write(to: logURL, atomically: true, encoding: .utf8)

        await app.performRefresh()
        let nextJob = try #require(app.runners.first?.currentJob)
        #expect(nextJob.jobName == "Build and Test")
        #expect(nextJob.repository == nil)
        #expect(nextJob.pullRequestNumber == nil)
    }

    @MainActor
    @Test("Dashboard does not reuse a matching Worker ID from before a new listener session")
    func dashboardIgnoresOldWorkerAfterListenerRotation() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let (app, diag) = try makeJobContextFixture(
            in: temp,
            listener: listenerJob(jobID: jobID),
            workers: [workerJob(jobID: jobID)]
        )

        await app.performRefresh()
        #expect(app.runners.first?.currentJob?.pullRequestNumber == 71)

        let rotatedLogURL = diag.appendingPathComponent("Runner_20261015-224000-utc.log")
        try listenerJob(jobID: jobID, sessionTime: "22:40:00", jobTime: "22:42:00")
            .write(to: rotatedLogURL, atomically: true, encoding: .utf8)

        await app.performRefresh()
        let currentJob = try #require(app.runners.first?.currentJob)
        #expect(currentJob.jobName == "Build and Test")
        #expect(currentJob.repository == nil)
        #expect(currentJob.pullRequestNumber == nil)
    }

    @MainActor
    @Test("Dashboard clears active metadata when the listener exits and records readiness again")
    func dashboardClearsJobAfterListenerExit() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let listener = listenerJob(jobID: jobID)
        let (app, diag) = try makeJobContextFixture(in: temp, listener: listener, workers: [workerJob(jobID: jobID)])

        await app.performRefresh()
        #expect(app.runners.first?.currentJob?.pullRequestNumber == 71)

        let replacement = listener + """
        [2026-10-15 22:38:00Z INFO Terminal] WRITE LINE: Exiting...
        [2026-10-15 22:40:00Z INFO Terminal] WRITE LINE: 2026-10-15 22:40:00Z: Listening for Jobs
        """
        try replacement.write(to: diag.appendingPathComponent("Runner_20261015-223000-utc.log"), atomically: true, encoding: .utf8)

        await app.performRefresh()
        #expect(app.runners.first?.status == .idle)
        #expect(app.runners.first?.currentJob == nil)
    }

    @MainActor
    @Test("A listener reconnect clears repository attribution while retaining evidence of the running job")
    func dashboardClearsRepositoryOnListenerReconnect() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let jobID = "9a1dc3f4-94e8-47f2-9059-9d67d742c24e"
        let listener = listenerJob(jobID: jobID)
        let (app, diag) = try makeJobContextFixture(in: temp, listener: listener, workers: [workerJob(jobID: jobID)])

        await app.performRefresh()
        #expect(app.runners.first?.currentJob?.pullRequestNumber == 71)

        let reconnect = listener + "[2026-10-15 22:38:00Z INFO BrokerMessageListener] Session created.\n"
        try reconnect.write(
            to: diag.appendingPathComponent("Runner_20261015-223000-utc.log"), atomically: true, encoding: .utf8
        )

        await app.performRefresh()
        let runner = try #require(app.runners.first)
        let runningJob = try #require(runner.currentJob)
        #expect(runner.status == .busy)
        #expect(runningJob.jobName == "Build and Test")
        #expect(runningJob.repository == nil)
        #expect(runningJob.pullRequestNumber == nil)
    }

    @MainActor
    private func makeJobContextFixture(
        in temp: URL,
        listener: String,
        workers: [String]
    ) throws -> (app: AppState, diag: URL) {
        let root = temp.appendingPathComponent("actions-runners")
        let launchAgents = temp.appendingPathComponent("LaunchAgents")
        let fixture = try createRunnerFixture(
            in: root,
            gitHubUrl: "https://github.com/registration-org",
            launchAgentsURL: launchAgents,
            logsRootURL: temp.appendingPathComponent("Logs"),
            diagLogs: [("Runner_20261015-223000-utc.log", listener)] + workers.enumerated().map { index, content in
                ("Worker_20261015-22360\(index)-utc.log", content)
            }
        )
        let suiteName = "RunnerMonitorTests.JobContext.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        let app = AppState(
            userDefaults: defaults,
            discovery: RunnerDiscovery(launchAgentsDirectoryURL: launchAgents),
            launchdReader: MockLaunchdStatusReader(defaultSnapshot: LaunchdServiceSnapshot(
                serviceName: fixture.serviceName, isLoaded: true, pid: 1001, runsCount: 1, stateDescription: "running"
            )),
            autoStartLoop: false
        )
        defaults.removePersistentDomain(forName: suiteName)
        return (app, fixture.runnerDir.appendingPathComponent("_diag"))
    }

    private func listenerJob(
        jobID: String,
        sessionTime: String = "22:30:00",
        jobTime: String = "22:36:00"
    ) -> String {
        """
        [2026-10-15 \(sessionTime)Z INFO Listener] Version: 2.335.0
        [2026-10-15 \(sessionTime)Z INFO Terminal] WRITE LINE: 2026-10-15 \(sessionTime)Z: Listening for Jobs
        [2026-10-15 \(jobTime)Z INFO JobDispatcher] Job request 14 for plan 45ebe536-a570-4dde-ad70-8467ea750c81 job \(jobID) received.
        [2026-10-15 \(jobTime)Z INFO Terminal] WRITE LINE: 2026-10-15 \(jobTime)Z: Running job: Build and Test

        """
    }

    private func workerJob(
        jobID: String,
        loggedAt: String = "22:36:01",
        repository: String = "work-org/project",
        eventName: String = "pull_request",
        ref: String = "refs/pull/71/merge",
        eventFields: String = ""
    ) -> String {
        """
        [2026-10-15 \(loggedAt)Z INFO Worker] Waiting to receive the job message from the channel.
        [2026-10-15 \(loggedAt)Z INFO Worker] Job message:
         {
          "jobId": "\(jobID)",
          "contextData": {"github": {"t":2,"d":[
            {"k":"repository","v":"\(repository)"},
            {"k":"event_name","v":"\(eventName)"},
            {"k":"ref","v":"\(ref)"}\(eventFields)
          ]}}
        }
        [2026-10-15 \(loggedAt)Z INFO JobRunner] Job ID \(jobID)

        """
    }
}

private actor SetupPlanInspectionGate {
    private(set) var callCount = 0
    private var firstCompletion: CheckedContinuation<Void, Never>?

    func read() async throws -> [RunnerServiceSetupPlanItem] {
        callCount += 1
        if callCount == 1 {
            await withCheckedContinuation { firstCompletion = $0 }
            throw NSError(domain: "InspectionFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Earlier inspection failed."])
        }
        return []
    }

    func finishFirst() {
        firstCompletion?.resume()
        firstCompletion = nil
    }
}
