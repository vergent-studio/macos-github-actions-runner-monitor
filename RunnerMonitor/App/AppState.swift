import Foundation
import AppKit
import Observation
import ServiceManagement

public enum ManagementDestination: String, CaseIterable, Sendable {
    case runners
    case settings
}

public enum ManagementSection: String, CaseIterable, Sendable {
    case configuration = "Configuration"
    case registration = "Registration"
    case maintenance = "Maintenance"
    case activity = "Activity"
}

public enum SetupPlanScanState: Sendable, Equatable {
    case idle
    case scanning
    case completed
    case failed(String)
}

/// Central observable state for the Runner Monitor application.
@MainActor
@Observable
public final class AppState {
    // MARK: - Observable State

    public let managementDrafts = RunnerManagementDrafts()
    public let metadata: RunnerMetadataState
    public let github: GitHubManagementState
    public var runners: [Runner] = []
    public var aggregateStatus: AggregateRunnerStatus = .unknown
    public var recentEvents: [RunnerEvent] = []
    public var selectedRunnerId: String?
    public var selectedRunnerLogs: [RunnerLogEntry] = []
    public var isRefreshing: Bool = false
    public var lastRefreshedAt: Date?
    public var lastRefreshDurationMs: Double?
    public var managementDestination: ManagementDestination = .runners
    public var managementSection: ManagementSection = .configuration
    public var isFleetMaintenanceSelected = false
    public var selectedManagementRunnerID: String?
    public private(set) var setupPlanScanState: SetupPlanScanState = .idle
    public private(set) var lastSetupPlanRefreshAt: Date?
    public var setupPlanItems: [RunnerServiceSetupPlanItem] = []
    public private(set) var setupActionResults: [String: RunnerServiceSetupResult] = [:]
    public private(set) var isApplyingSupervisionSetup = false
    public private(set) var automaticRecoveryMessages: [String: String] = [:]
    public var automaticRecoveryEnabled = true {
        didSet { userDefaults.set(automaticRecoveryEnabled, forKey: "RunnerMonitor.automaticRecoveryEnabled") }
    }
    public private(set) var pausedRecoveryIdentities: Set<String> = []
    @ObservationIgnored private var recoveryAttempts: [String: Int] = [:]
    @ObservationIgnored private var recoveryLastAttempt: [String: Date] = [:]
    @ObservationIgnored private var isRecoveringAutomatically = false
    public private(set) var serviceActionResults: [String: RunnerServiceActionResult] = [:]
    public private(set) var isRestartingAll = false
    public private(set) var restartAllResults: [String: RunnerServiceActionResult] = [:]

    public private(set) var managementOperations: [UUID: RunnerManagementOperation] = [:]
    @ObservationIgnored private var managementTasks: [UUID: Task<Void, Never>] = [:]

    public var hasPendingManagementOperations: Bool {
        managementOperations.values.contains { $0.state.isPending }
    }

    public var serviceActionRunnerIDs: Set<String> {
        Set(reservedServiceActions.keys)
    }

    public var selectedRunner: Runner? {
        guard let selectedRunnerId else { return nil }
        return runners.first(where: { $0.id == selectedRunnerId })
    }

    public var summarySubtitle: String {
        guard !runners.isEmpty else {
            return "No runners discovered"
        }
        let idleCount = runners.filter { $0.status == .idle }.count
        let busyCount = runners.filter { $0.status == .busy }.count
        let attentionCount = runners.count - idleCount - busyCount
        var parts: [String] = []
        if busyCount > 0 { parts.append("\(busyCount) busy") }
        if idleCount > 0 { parts.append("\(idleCount) idle") }
        if attentionCount > 0 { parts.append("\(attentionCount) need attention") }
        return parts.joined(separator: " · ")
    }

    // MARK: - User Preferences (Persisted via UserDefaults)

    public var discoveryRootPath: String {
        didSet {
            userDefaults.set(discoveryRootPath, forKey: Keys.discoveryRootPath)
            setupPlanGeneration += 1
            setupPlanItems = []
            setupPlanScanState = .idle
            lastSetupPlanRefreshAt = nil
            triggerImmediateRefresh()
        }
    }

    public var refreshIntervalSeconds: Double {
        didSet {
            let clamped = max(2.0, min(60.0, refreshIntervalSeconds))
            if refreshIntervalSeconds != clamped {
                refreshIntervalSeconds = clamped
                return
            }
            userDefaults.set(refreshIntervalSeconds, forKey: Keys.refreshIntervalSeconds)
            restartRefreshLoop()
        }
    }

    public var maxDisplayedLogLines: Int {
        didSet {
            let clamped = max(50, min(2000, maxDisplayedLogLines))
            if maxDisplayedLogLines != clamped {
                maxDisplayedLogLines = clamped
                return
            }
            userDefaults.set(maxDisplayedLogLines, forKey: Keys.maxDisplayedLogLines)
        }
    }

    /// Preferred number of runner cards visible before scrolling, subject to screen space.
    public var dashboardVisibleRunnerCount: Int {
        didSet {
            let normalized = max(1, min(10, dashboardVisibleRunnerCount))
            if dashboardVisibleRunnerCount != normalized { dashboardVisibleRunnerCount = normalized }
            userDefaults.set(normalized, forKey: Keys.dashboardVisibleRunnerCount)
            if oldValue != normalized { dashboardManualViewportHeight = 0 }
        }
    }

    /// Zero selects automatic sizing; a positive value remembers a manual bottom-edge resize.
    public var dashboardManualViewportHeight: Double {
        didSet {
            let normalized = Self.normalizedDashboardHeight(dashboardManualViewportHeight)
            if dashboardManualViewportHeight != normalized { dashboardManualViewportHeight = normalized }
            userDefaults.set(normalized, forKey: Keys.dashboardManualViewportHeight)
        }
    }

    private static func normalizedDashboardHeight(_ value: Double) -> Double {
        value.isFinite && value > 0 ? max(160, min(2000, value)) : 0
    }

    public var notifyOnFailures: Bool {
        didSet {
            userDefaults.set(notifyOnFailures, forKey: Keys.notifyOnFailures)
            if notifyOnFailures {
                notificationManager.requestAuthorizationIfNeeded()
            }
        }
    }

    public var notifyOnRestarts: Bool {
        didSet {
            userDefaults.set(notifyOnRestarts, forKey: Keys.notifyOnRestarts)
            if notifyOnRestarts {
                notificationManager.requestAuthorizationIfNeeded()
            }
        }
    }

    public var notifyOnJobs: Bool {
        didSet {
            userDefaults.set(notifyOnJobs, forKey: Keys.notifyOnJobs)
            if notifyOnJobs {
                notificationManager.requestAuthorizationIfNeeded()
            }
        }
    }

    public var launchAtLogin: Bool {
        didSet {
            userDefaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            updateLaunchAtLoginRegistration(enabled: launchAtLogin)
        }
    }

    // MARK: - Dependencies

    private let userDefaults: UserDefaults
    private let discovery: RunnerDiscovery
    private let launchdReader: any LaunchdStatusReading
    private let logReader: RunnerLogReader
    private let statusResolver: RunnerStatusResolver
    private let notificationManager: NotificationManager
    private let setupManager: ServiceSetupManager
    private let setupPlanLoader: (@Sendable (URL) async throws -> [RunnerServiceSetupPlanItem])?
    private var setupPlanGeneration = 0
    private let setupBackupRootURL: URL
    private let serviceLifecycle: RunnerServiceLifecycle
    private var reservedServiceActions: [String: String] = [:]

    private var refreshLoopTask: Task<Void, Never>?
    private var automaticRecoveryLoopTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private let maxRecentEvents: Int = 50

    private enum Keys {
        static let discoveryRootPath = "RunnerMonitor.discoveryRootPath"
        static let refreshIntervalSeconds = "RunnerMonitor.refreshIntervalSeconds"
        static let maxDisplayedLogLines = "RunnerMonitor.maxDisplayedLogLines"
        static let dashboardVisibleRunnerCount = "RunnerMonitor.dashboardVisibleRunnerCount"
        static let dashboardManualViewportHeight = "RunnerMonitor.dashboardManualViewportHeight"
        static let notifyOnFailures = "RunnerMonitor.notifyOnFailures"
        static let notifyOnRestarts = "RunnerMonitor.notifyOnRestarts"
        static let notifyOnJobs = "RunnerMonitor.notifyOnJobs"
        static let launchAtLogin = "RunnerMonitor.launchAtLogin"
    }

    public init(
        userDefaults: UserDefaults = .standard,
        discovery: RunnerDiscovery = RunnerDiscovery(),
        launchdReader: any LaunchdStatusReading = LaunchdStatusReader(),
        logReader: RunnerLogReader = RunnerLogReader(),
        statusResolver: RunnerStatusResolver = RunnerStatusResolver(),
        notificationManager: NotificationManager = .shared,
        autoStartLoop: Bool = true,
        serviceReadinessTimeout: Duration = .seconds(45),
        setupPlanLoader: (@Sendable (URL) async throws -> [RunnerServiceSetupPlanItem])? = nil,
        githubProvider: any GitHubManaging = GitHubCLIClient(),
        setupBackupRootURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RunnerMonitor/Backups", isDirectory: true)
    ) {
        self.metadata = RunnerMetadataState(userDefaults: userDefaults)
        self.github = GitHubManagementState(provider: githubProvider)
        self.setupPlanLoader = setupPlanLoader
        self.userDefaults = userDefaults
        self.discovery = discovery
        self.launchdReader = launchdReader
        self.logReader = logReader
        self.statusResolver = statusResolver
        self.notificationManager = notificationManager
        self.serviceLifecycle = RunnerServiceLifecycle(
            discovery: discovery,
            launchdReader: launchdReader,
            logReader: logReader,
            readinessTimeout: serviceReadinessTimeout
        )
        self.setupBackupRootURL = setupBackupRootURL
        self.setupManager = ServiceSetupManager(
            discovery: discovery,
            launchdReader: launchdReader,
            logReader: logReader,
            statusResolver: statusResolver,
            launchAgentsDirectoryURL: discovery.launchAgentsDirectoryURL
        )

        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("actions-runners", isDirectory: true).path

        self.discoveryRootPath = userDefaults.string(forKey: Keys.discoveryRootPath) ?? defaultRoot

        let storedInterval = userDefaults.double(forKey: Keys.refreshIntervalSeconds)
        self.refreshIntervalSeconds = storedInterval > 0 ? storedInterval : 5.0

        let storedMaxLines = userDefaults.integer(forKey: Keys.maxDisplayedLogLines)
        self.maxDisplayedLogLines = storedMaxLines > 0 ? storedMaxLines : 300

        let storedVisibleCount = userDefaults.object(forKey: Keys.dashboardVisibleRunnerCount) as? Int ?? 5
        self.dashboardVisibleRunnerCount = max(1, min(10, storedVisibleCount))
        self.dashboardManualViewportHeight = Self.normalizedDashboardHeight(userDefaults.double(forKey: Keys.dashboardManualViewportHeight))

        self.notifyOnFailures = userDefaults.object(forKey: Keys.notifyOnFailures) as? Bool ?? true
        self.notifyOnRestarts = userDefaults.object(forKey: Keys.notifyOnRestarts) as? Bool ?? true
        self.notifyOnJobs = userDefaults.object(forKey: Keys.notifyOnJobs) as? Bool ?? false
        self.launchAtLogin = userDefaults.object(forKey: Keys.launchAtLogin) as? Bool ?? false

        automaticRecoveryEnabled = userDefaults.object(forKey: "RunnerMonitor.automaticRecoveryEnabled") as? Bool ?? true
        pausedRecoveryIdentities = Set(userDefaults.stringArray(forKey: "RunnerMonitor.pausedAutomaticRecovery") ?? [])
        if autoStartLoop {
            setupSleepWakeObserver()
            restartRefreshLoop()
            startAutomaticRecoveryLoop()
        }
    }

    // MARK: - Selection & Logs

    public func selectRunner(_ runner: Runner?) {
        selectedRunnerId = runner?.id
        if let runner {
            reloadLogs(for: runner)
        } else {
            selectedRunnerLogs = []
        }
    }

    public func reloadLogsForSelectedRunner() {
        guard let runner = selectedRunner else { return }
        reloadLogs(for: runner)
    }

    private func reloadLogs(for runner: Runner) {
        let maxLines = maxDisplayedLogLines
        let logReaderRef = self.logReader
        Task {
            let entries = await Task.detached(priority: .userInitiated) {
                logReaderRef.readLogEntries(for: runner, maxEntries: maxLines)
            }.value
            if self.selectedRunnerId == runner.id {
                self.selectedRunnerLogs = entries
            }
        }
    }

    // MARK: - Refresh Control

    public func triggerImmediateRefresh() {
        Task {
            await performRefresh()
        }
    }

    public func restartRefreshLoop() {
        refreshLoopTask?.cancel()
        let interval = refreshIntervalSeconds
        refreshLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
            while !Task.isCancelled {
                let nanoseconds = UInt64(interval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                if Task.isCancelled { break }
                await self.performRefresh()
            }
        }
    }

    private func startAutomaticRecoveryLoop() {
        automaticRecoveryLoopTask?.cancel()
        automaticRecoveryLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                // Let observation publish its initial snapshot before attempting recovery.
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
                guard let self else { break }
                await self.performAutomaticRecovery()
            }
        }
    }

    public func performRefresh() async {
        if isRefreshing { return }
        isRefreshing = true
        let startTime = CFAbsoluteTimeGetCurrent()

        let rootURL = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath, isDirectory: true)
        let previousByID = Dictionary(uniqueKeysWithValues: runners.map { ($0.id, $0) })
        let currentSelectedId = selectedRunnerId
        let maxLines = maxDisplayedLogLines

        let discoveryRef = self.discovery
        let launchdRef = self.launchdReader
        let logReaderRef = self.logReader
        let resolverRef = self.statusResolver

        let (outputs, updatedLogs) = await Task.detached(priority: .utility) { () -> ([RunnerResolutionOutput], [RunnerLogEntry]?) in
            let candidates = discoveryRef.discoverRunners(in: rootURL)
            var resolvedOutputs: [RunnerResolutionOutput] = []
            var logsForSelected: [RunnerLogEntry]?

            for candidate in candidates {
                let launchdSnap: LaunchdServiceSnapshot?
                if let svcName = candidate.serviceConfig?.serviceName {
                    launchdSnap = launchdRef.readStatus(for: svcName)
                } else {
                    launchdSnap = nil
                }

                let logSnap = logReaderRef.readSnapshot(for: candidate)
                let previous = previousByID[candidate.directoryURL.path]

                let output = resolverRef.resolve(
                    candidate: candidate,
                    launchdSnapshot: launchdSnap,
                    logSnapshot: logSnap,
                    previousRunner: previous,
                    processStartedAt: launchdSnap?.processStartedAt
                )
                resolvedOutputs.append(output)

                if let currentSelectedId, output.runner.id == currentSelectedId {
                    logsForSelected = logReaderRef.readLogEntries(for: output.runner, maxEntries: maxLines)
                }
            }

            return (resolvedOutputs, logsForSelected)
        }.value

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        self.runners = outputs.map { $0.runner }
        self.aggregateStatus = AggregateRunnerStatus.resolve(from: self.runners)
        self.lastRefreshedAt = Date()
        self.lastRefreshDurationMs = elapsedMs

        if let updatedLogs {
            self.selectedRunnerLogs = updatedLogs
        }

        let newEvents = outputs.flatMap { $0.emittedEvents }
        if !newEvents.isEmpty {
            let combined = (newEvents + self.recentEvents)
                .sorted(by: { $0.timestamp > $1.timestamp })
            self.recentEvents = Array(combined.prefix(maxRecentEvents))
            for event in newEvents {
                notificationManager.postNotification(
                    for: event,
                    notifyOnFailures: notifyOnFailures,
                    notifyOnRestarts: notifyOnRestarts,
                    notifyOnJobs: notifyOnJobs
                )
            }
        }

        isRefreshing = false
    }

    // MARK: - Service Recovery

    @discardableResult
    public func restartAllRunners() async -> [String: RunnerServiceActionResult] {
        guard !isRestartingAll, !runners.isEmpty else { return [:] }
        isRestartingAll = true

        // Own every target before awaiting readiness for the first runner.
        let rootURL = discoveryRootURL
        var reservedRunners: [Runner] = []
        restartAllResults = [:]
        for runner in runners {
            if reserveServiceAction(for: runner.id, serviceName: runner.serviceConfig?.serviceName) {
                reservedRunners.append(runner)
            } else {
                restartAllResults[runner.id] = Self.serviceActionAlreadyInProgress
            }
        }
        defer {
            for runner in reservedRunners { releaseServiceAction(for: runner.id) }
            isRestartingAll = false
        }

        for runner in reservedRunners {
            restartAllResults[runner.id] = await restartReservedRunner(
                runner.id, serviceName: runner.serviceConfig?.serviceName, in: rootURL
            )
        }
        await performRefresh()
        return restartAllResults
    }

    @discardableResult
    public func restartRunner(_ runnerID: String) async -> RunnerServiceActionResult {
        let serviceName = runners.first(where: { $0.id == runnerID })?.serviceConfig?.serviceName
        guard reserveServiceAction(for: runnerID, serviceName: serviceName) else {
            return Self.serviceActionAlreadyInProgress
        }
        defer { releaseServiceAction(for: runnerID) }
        let result = await restartReservedRunner(runnerID, serviceName: serviceName, in: discoveryRootURL)
        await performRefresh()
        return result
    }

    private static let serviceActionAlreadyInProgress = RunnerServiceActionResult.skipped(
        "A service action is already in progress."
    )

    private var discoveryRootURL: URL {
        URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    private func reserveServiceAction(for runnerID: String, serviceName: String?) -> Bool {
        guard reservedServiceActions[runnerID] == nil else { return false }
        let key = serviceName ?? runnerID
        guard !reservedServiceActions.values.contains(key) else { return false }
        reservedServiceActions[runnerID] = key
        serviceActionResults.removeValue(forKey: runnerID)
        return true
    }

    private func releaseServiceAction(for runnerID: String) {
        reservedServiceActions.removeValue(forKey: runnerID)
    }

    private func restartReservedRunner(
        _ runnerID: String, serviceName: String?, in rootURL: URL
    ) async -> RunnerServiceActionResult {
        let discovery = self.discovery
        let lifecycle = serviceLifecycle
        let result = await Task.detached(priority: .userInitiated) { () -> RunnerServiceActionResult in
            guard let candidate = discovery.discoverRunners(in: rootURL).first(where: { $0.id == runnerID }) else {
                return .skipped("The runner is no longer present in the discovery folder.")
            }
            guard candidate.serviceConfig?.serviceName == serviceName else {
                return .needsSetup("The LaunchAgent configuration changed. Refresh and check supervision setup.")
            }
            return await lifecycle.restart(candidate: candidate)
        }.value
        serviceActionResults[runnerID] = result
        return result
    }

    // Recovery is a separate coordinator; discovery/status polling remains read-only.
    private func recoveryIdentity(_ runner: Runner) -> String {
        [discoveryRootURL.standardizedFileURL.path, runner.id,
         String(runner.registration?.agentId ?? 0), runner.registration?.gitHubUrl ?? ""].joined(separator: "|")
    }

    public func isAutomaticRecoveryPaused(for runner: Runner) -> Bool {
        pausedRecoveryIdentities.contains(recoveryIdentity(runner))
    }

    public func setAutomaticRecoveryPaused(_ paused: Bool, for runner: Runner) {
        let identity = recoveryIdentity(runner)
        if paused { pausedRecoveryIdentities.insert(identity) }
        else { pausedRecoveryIdentities.remove(identity) }
        userDefaults.set(Array(pausedRecoveryIdentities), forKey: "RunnerMonitor.pausedAutomaticRecovery")
        recoveryAttempts[identity] = nil
        recoveryLastAttempt[identity] = nil
        automaticRecoveryMessages[runner.id] = paused ? "Automatic recovery paused for this runner." : nil
    }

    public func performAutomaticRecovery(now: Date = Date()) async {
        guard automaticRecoveryEnabled, !isRecoveringAutomatically, !isApplyingSupervisionSetup,
              !Task.isCancelled else { return }
        isRecoveringAutomatically = true
        defer { isRecoveringAutomatically = false }
        let root = discoveryRootURL
        let observedRunners = runners
        var attemptedRecovery = false
        for runner in observedRunners {
            guard !Task.isCancelled, root == discoveryRootURL, automaticRecoveryEnabled, !isApplyingSupervisionSetup else { break }
            let identity = recoveryIdentity(runner)
            if runner.status == .idle || runner.status == .busy {
                recoveryAttempts[identity] = nil
                recoveryLastAttempt[identity] = nil
                automaticRecoveryMessages[runner.id] = nil
                continue
            }
            guard runner.servicePID == nil, runner.currentJob == nil,
                  runner.registration != nil, runner.hasCredentials, runner.hasValidBinaries,
                  !isAutomaticRecoveryPaused(for: runner) else { continue }
            let count = recoveryAttempts[identity, default: 0]
            guard count < 3 else { continue }
            if let last = recoveryLastAttempt[identity], now.timeIntervalSince(last) < Double(count * 60) { continue }
            let plan = await buildSetupPlan(in: root)
            guard root == discoveryRootURL, automaticRecoveryEnabled,
                  !isAutomaticRecoveryPaused(for: runner), !Task.isCancelled,
                  let item = plan.first(where: { $0.id == runner.id }) else { continue }
            guard !isApplyingSupervisionSetup,
                  reserveServiceAction(for: runner.id, serviceName: item.serviceName) else { continue }
            automaticRecoveryMessages[runner.id] = "Attempting automatic recovery…"
            attemptedRecovery = true
            recoveryAttempts[identity] = count + 1
            recoveryLastAttempt[identity] = now
            let setup = setupManager
            let lifecycle = serviceLifecycle
            let backup = setupBackupRootURL
            let result = await Task.detached(priority: .utility) {
                await setup.recoverAutomatically(item, expectedRegistration: runner.registration,
                    in: root, backupRootURL: backup, lifecycle: lifecycle)
            }.value
            releaseServiceAction(for: runner.id)
            guard root == discoveryRootURL else { break }
            setupActionResults[runner.id] = result
            if result == .activation(.recovered) || result == .alreadyConfigured {
                serviceActionResults[runner.id] = result == .activation(.recovered) ? .recovered : nil
                automaticRecoveryMessages[runner.id] = "Automatic recovery verified a ready listener."
            } else {
                automaticRecoveryMessages[runner.id] = count + 1 >= 3
                    ? "Automatic recovery stopped after 3 attempts. Open Maintenance. " + result.message
                    : "Automatic recovery will retry. " + result.message
            }
        }
        if attemptedRecovery {
            await performRefresh()
            await performSetupPlanRefresh()
        }
    }

    // MARK: - Service Supervision Setup

    public func showManagement(_ destination: ManagementDestination, runnerID: String? = nil) {
        managementDestination = destination
        if let runnerID {
            isFleetMaintenanceSelected = false
            selectedManagementRunnerID = runnerID
            managementSection = .maintenance
        }
        if selectedManagementRunnerID == nil { selectedManagementRunnerID = runners.first?.id }
    }

    public func refreshSetupPlan() {
        Task { await performSetupPlanRefresh() }
    }

    public func performSetupPlanRefresh() async {
        guard !isApplyingSupervisionSetup else { return }
        setupPlanGeneration += 1
        let generation = setupPlanGeneration
        let rootURL = discoveryRootURL
        let setup = setupManager
        let loader = setupPlanLoader
        setupPlanScanState = .scanning
        do {
            let plan: [RunnerServiceSetupPlanItem]
            if let loader {
                plan = try await loader(rootURL)
            } else {
                plan = try await Task.detached(priority: .userInitiated) {
                    // Surface discovery access failures instead of presenting an empty scan.
                    _ = try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
                    return setup.buildSetupPlan(in: rootURL)
                }.value
            }
            guard generation == setupPlanGeneration, rootURL == discoveryRootURL,
                  !isApplyingSupervisionSetup else { return }
            setupPlanItems = plan
            lastSetupPlanRefreshAt = Date()
            setupPlanScanState = .completed
        } catch {
            guard generation == setupPlanGeneration, rootURL == discoveryRootURL,
                  !isApplyingSupervisionSetup else { return }
            setupPlanItems = []
            setupPlanScanState = .failed("Could not inspect \(SecretRedactor.redact(rootURL.path)). Check the discovery directory in App Settings. \(SecretRedactor.redact(error.localizedDescription))")
        }
    }

    public func applyServiceSupervisionSetup(for runnerID: String? = nil, startServices: Bool = true) async {
        guard !isApplyingSupervisionSetup else { return }
        isApplyingSupervisionSetup = true
        setupPlanGeneration += 1
        let generation = setupPlanGeneration
        setupPlanScanState = .idle
        let rootURL = discoveryRootURL
        let backupRoot = setupBackupRootURL
        let setup = setupManager
        let lifecycle = serviceLifecycle
        if let runnerID { setupActionResults[runnerID] = nil } else { setupActionResults = [:] }
        let plan = await buildSetupPlan(in: rootURL)
        if generation == setupPlanGeneration, rootURL == discoveryRootURL {
            setupPlanItems = plan
        }

        for item in plan where runnerID == nil || item.id == runnerID {
            guard generation == setupPlanGeneration, rootURL == discoveryRootURL else { break }
            guard reserveServiceAction(for: item.id, serviceName: item.serviceName) else {
                setupActionResults[item.id] = .activation(.skipped("A service action is already in progress."))
                continue
            }
            defer { releaseServiceAction(for: item.id) }
            setupActionResults[item.id] = await Task.detached(priority: .userInitiated) {
                await setup.applySetup(
                    for: item, in: rootURL, backupRootURL: backupRoot, startServices: startServices, lifecycle: lifecycle
                )
            }.value
            if let runner = runners.first(where: { $0.id == item.id }), startServices,
               setupActionResults[item.id] == .activation(.recovered) || setupActionResults[item.id] == .alreadyConfigured {
                setAutomaticRecoveryPaused(false, for: runner)
                serviceActionResults[item.id] = setupActionResults[item.id] == .activation(.recovered) ? .recovered : nil
            }
        }

        isApplyingSupervisionSetup = false
        await performSetupPlanRefresh()
        await performRefresh()
    }

    private func buildSetupPlan(in rootURL: URL) async -> [RunnerServiceSetupPlanItem] {
        let setup = setupManager
        return await Task.detached(priority: .userInitiated) {
            setup.buildSetupPlan(in: rootURL)
        }.value
    }

    // MARK: - Reviewed Management Operations

    @discardableResult
    public func submitManagementOperation(
        _ plan: RunnerManagementPlan,
        deferUntilIdle: Bool = false,
        additionalRunnerIDs: [String] = [],
        shouldBeRunningAfterSuccess: Bool? = nil,
        execute: @escaping @Sendable (RunnerManagementContext) async -> RunnerManagementResult
    ) -> UUID? {
        guard reserveServiceAction(for: plan.runnerID, serviceName: plan.expectedServiceConfig?.serviceName) else { return nil }
        var reservedPaths: [String] = []
        for path in Set(additionalRunnerIDs.map { URL(fileURLWithPath: $0).standardizedFileURL.path }) where path != plan.runnerID {
            guard reserveServiceAction(for: path, serviceName: nil) else {
                for reserved in reservedPaths { releaseServiceAction(for: reserved) }
                releaseServiceAction(for: plan.runnerID)
                return nil
            }
            reservedPaths.append(path)
        }
        let lexicalReservations = reservedPaths
        let submittedRoot = discoveryRootURL.standardizedFileURL
        let resourceURLs = ([plan.runnerID] + reservedPaths).map { URL(fileURLWithPath: $0).standardizedFileURL }
        managementOperations[plan.id] = RunnerManagementOperation(plan: plan, state: .pending("Checking runner activity…"))
        let discovery = self.discovery
        let launchd = launchdReader
        let logs = logReader
        let lifecycle = serviceLifecycle
        let backupRoot = setupBackupRootURL
        managementTasks[plan.id] = Task { [weak self] in
            guard let self else { return }
            var additionalReservations = lexicalReservations
            defer {
                self.releaseServiceAction(for: plan.runnerID)
                for reserved in additionalReservations { self.releaseServiceAction(for: reserved) }
                self.managementTasks.removeValue(forKey: plan.id)
            }
            // Resolve filesystem aliases away from the UI actor. Lexical reservations above
            // remain held until their canonical aliases can be acquired atomically here.
            let qualified = await Task.detached(priority: .userInitiated) {
                let root = RunnerManagementPlan.canonicalURL(plan.discoveryRootURL)
                let currentRoot = RunnerManagementPlan.canonicalURL(submittedRoot)
                let paths = resourceURLs.map { RunnerManagementPlan.canonicalURL($0).path }
                return (root, currentRoot, paths)
            }.value
            guard !Task.isCancelled else { return }
            guard self.discoveryRootURL.standardizedFileURL == submittedRoot, qualified.0 == qualified.1 else {
                self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "The discovery root changed. Review this operation again."))
                return
            }
            let canonicalRoot = qualified.0
            let canonicalPaths = qualified.2
            let ownedPaths = Set([plan.runnerID] + additionalReservations)
            for path in Set(canonicalPaths).subtracting(ownedPaths) {
                guard self.reserveServiceAction(for: path, serviceName: nil) else {
                    self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "A service action already reserves this runner or destination through another path."))
                    return
                }
                additionalReservations.append(path)
            }
            while !Task.isCancelled {
                guard self.discoveryRootURL.standardizedFileURL == submittedRoot else {
                    self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "The discovery root changed. Review this operation again."))
                    return
                }
                let evidence = await Task.detached(priority: .userInitiated) {
                    let beforeRoot = RunnerManagementPlan.canonicalURL(submittedRoot)
                    let beforePaths = resourceURLs.map { RunnerManagementPlan.canonicalURL($0).path }
                    let candidate = discovery.inspectCandidate(at: plan.directoryURL, canonicalRootURL: canonicalRoot)
                    let service = candidate?.serviceConfig.map { launchd.readStatus(for: $0.serviceName) }
                    let snapshot = candidate.map { logs.readSnapshot(for: $0) }
                    let afterRoot = RunnerManagementPlan.canonicalURL(submittedRoot)
                    let afterPaths = resourceURLs.map { RunnerManagementPlan.canonicalURL($0).path }
                    return (candidate, service, snapshot, beforeRoot == canonicalRoot && afterRoot == canonicalRoot,
                            beforePaths == canonicalPaths && afterPaths == canonicalPaths)
                }.value
                guard !Task.isCancelled else { return }
                guard self.discoveryRootURL.standardizedFileURL == submittedRoot, evidence.3 else {
                    self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "The discovery root changed. Review this operation again."))
                    return
                }
                guard evidence.4 else {
                    self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "A reserved runner or destination path changed. Review this operation again."))
                    return
                }
                let candidate = evidence.0
                if plan.requiresExistingRunner {
                    guard let candidate, !candidate.escapedRootBoundary,
                          candidate.registration == plan.expectedRegistration,
                          candidate.serviceConfig == plan.expectedServiceConfig else {
                        self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "The runner configuration changed. Review this operation again."))
                        return
                    }
                }
                if plan.requiresIdle, let service = evidence.1, let snapshot = evidence.2,
                   let refusal = lifecycle.refusalToInterrupt(service: service, logs: snapshot) {
                    if !deferUntilIdle {
                        self.finishManagement(plan.id, result: .init(outcome: .skipped, message: refusal.message))
                        return
                    }
                    self.managementOperations[plan.id]?.state = .pending(refusal.message)
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    continue
                }
                if plan.requiresIdle, let snapshot = evidence.2,
                   (snapshot.isManualSession && !snapshot.sessionExited || snapshot.hasPendingJob || snapshot.currentJob != nil) {
                    if !deferUntilIdle {
                        self.finishManagement(plan.id, result: .init(outcome: .skipped, message: "Runner activity cannot safely be interrupted."))
                        return
                    }
                    self.managementOperations[plan.id]?.state = .pending("Waiting for the current runner job or session to finish.")
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    continue
                }
                self.managementOperations[plan.id]?.state = .running("Applying reviewed changes…")
                let context = RunnerManagementContext(
                    candidate: candidate, discoveryRootURL: canonicalRoot, backupRootURL: backupRoot,
                    reportProgress: { [weak self] stage in
                        await self?.setManagementProgress(plan.id, stage: stage)
                    }, discovery: discovery, launchdReader: launchd, logReader: logs, lifecycle: lifecycle
                )
                let result = await Task.detached(priority: .userInitiated) { await execute(context) }.value
                if let resultingID = result.resultingRunnerID {
                    if self.selectedManagementRunnerID == plan.runnerID { self.selectedManagementRunnerID = resultingID }
                    if self.selectedRunnerId == plan.runnerID { self.selectedRunnerId = resultingID }
                }
                // Keep the service reservation until observation has published the changed identity.
                while self.isRefreshing && !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
                }
                await self.performRefresh()
                if result.succeeded, submittedRoot == self.discoveryRootURL.standardizedFileURL,
                   let shouldRun = shouldBeRunningAfterSuccess,
                   let updatedRunner = self.runners.first(where: { $0.id == (result.resultingRunnerID ?? plan.runnerID) }) {
                    self.setAutomaticRecoveryPaused(!shouldRun, for: updatedRunner)
                }
                self.finishManagement(plan.id, result: result)
                return
            }
        }
        return plan.id
    }

    public func cancelPendingManagementOperation(_ id: UUID) {
        guard managementOperations[id]?.state.isPending == true else { return }
        managementTasks[id]?.cancel()
        managementOperations[id]?.state = .cancelled
    }

    public func cancelPendingManagementOperations() {
        for operation in managementOperations.values where operation.state.isPending {
            cancelPendingManagementOperation(operation.id)
        }
    }

    @discardableResult
    public func submitRunnerRelocation(for runnerID: String, destinationURL: URL, deferUntilIdle: Bool = false) -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let plan = RunnerManagementPlan(title: "Relocate runner installation", runner: runner, discoveryRootURL: discoveryRootURL)
        return submitManagementOperation(plan, deferUntilIdle: deferUntilIdle, additionalRunnerIDs: [destinationURL.path],
            shouldBeRunningAfterSuccess: runner.servicePID != nil && !isAutomaticRecoveryPaused(for: runner)) { context in
            await RunnerRelocation.move(to: destinationURL, context: context)
        }
    }

    private func setManagementProgress(_ id: UUID, stage: String) {
        guard managementOperations[id]?.state.isFinished == false else { return }
        managementOperations[id]?.state = .running(SecretRedactor.redact(stage))
    }

    private func finishManagement(_ id: UUID, result: RunnerManagementResult) {
        managementOperations[id]?.state = .completed(result)
    }

    @discardableResult
    public func submitSupervisionChange(
        for runnerID: String, settings: RunnerSupervisionSettings, deferUntilIdle: Bool = false
    ) -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let plan = RunnerManagementPlan(title: "Update service supervision", runner: runner, discoveryRootURL: discoveryRootURL)
        return submitManagementOperation(plan, deferUntilIdle: deferUntilIdle,
            shouldBeRunningAfterSuccess: settings.shouldBeRunning) { context in
            await RunnerSupervisionEditor.apply(settings, context: context)
        }
    }

    // MARK: - Private Helpers

    private func setupSleepWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerImmediateRefresh()
            }
        }
    }

    private func updateLaunchAtLoginRegistration(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Best-effort registration; ad-hoc or unbundled test runs may not support SMAppService
        }
    }
}
