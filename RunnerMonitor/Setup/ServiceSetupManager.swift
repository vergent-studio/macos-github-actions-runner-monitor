import Foundation

/// Action proposed for a single runner during service supervision setup.
public enum ServiceSetupActionKind: String, Codable, Sendable, Equatable {
    /// The saved supervision policy is configured; runtime health is reported separately.
    case none = "Supervision policy configured"
    /// Runner is registered, but LaunchAgent service is not installed yet.
    case installAndConfigure = "Install LaunchAgent and configure automatic recovery"
    /// LaunchAgent plist exists, but is missing KeepAlive/ThrottleInterval or needs repair.
    case updateSupervisionPolicy = "Update LaunchAgent supervision policy (KeepAlive + ThrottleInterval)"
    /// Existing service configuration is broken (e.g. missing plist or wrong WorkingDirectory) and needs repair.
    case repairInvalidConfiguration = "Repair invalid service configuration"
    /// Runner is not registered with GitHub yet; cannot install service.
    case skipNotConfigured = "Skip (runner registration is incomplete)"
}

public struct RunnerServiceSetupPlanItem: Identifiable, Sendable, Equatable {
    public var id: String { runnerDirectoryURL.path }
    public let runnerName: String
    public let runnerDirectoryURL: URL
    public let serviceName: String
    public let targetPlistURL: URL
    public let action: ServiceSetupActionKind
    public let isCurrentlyRunning: Bool
    public let isCurrentlyBusy: Bool
    public let explanation: String
    public let rollbackInstructions: String

    public init(
        runnerName: String,
        runnerDirectoryURL: URL,
        serviceName: String,
        targetPlistURL: URL,
        action: ServiceSetupActionKind,
        isCurrentlyRunning: Bool,
        isCurrentlyBusy: Bool,
        explanation: String,
        rollbackInstructions: String
    ) {
        self.runnerName = runnerName
        self.runnerDirectoryURL = runnerDirectoryURL
        self.serviceName = serviceName
        self.targetPlistURL = targetPlistURL
        self.action = action
        self.isCurrentlyRunning = isCurrentlyRunning
        self.isCurrentlyBusy = isCurrentlyBusy
        self.explanation = explanation
        self.rollbackInstructions = rollbackInstructions
    }
}

public enum RunnerServiceSetupResult: Sendable, Equatable {
    case alreadyConfigured
    case configured
    case activation(RunnerServiceActionResult)

    public var message: String {
        switch self {
        case .alreadyConfigured:
            return "Automatic supervision is already configured."
        case .configured:
            return "Automatic supervision configured."
        case .activation(.recovered):
            return "Automatic supervision configured. Listener is ready."
        case .activation(let result):
            return result.message
        }
    }
}

public struct ServiceSetupBackup: Sendable, Equatable {
    public let runnerDirectoryURL: URL
    public let serviceName: String
    public let backupDirectoryURL: URL
    public let backedUpPlistURL: URL?
    public let backedUpServiceFileURL: URL?
}

/// Manages discovery, planning, idempotent LaunchAgent plist preparation, validation, backup, and rollback
/// for official GitHub Actions macOS runner services.
public struct ServiceSetupManager: Sendable {
    public let discovery: RunnerDiscovery
    public let launchdReader: any LaunchdStatusReading
    public let logReader: RunnerLogReader
    public let statusResolver: RunnerStatusResolver
    public let launchAgentsDirectoryURL: URL
    public let logsRootDirectoryURL: URL
    public let userName: String
    public let homeDirectoryURL: URL

    public init(
        discovery: RunnerDiscovery = RunnerDiscovery(),
        launchdReader: any LaunchdStatusReading = LaunchdStatusReader(),
        logReader: RunnerLogReader = RunnerLogReader(),
        statusResolver: RunnerStatusResolver = RunnerStatusResolver(),
        launchAgentsDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true),
        logsRootDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true),
        userName: String = NSUserName(),
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.discovery = discovery
        self.launchdReader = launchdReader
        self.logReader = logReader
        self.statusResolver = statusResolver
        self.launchAgentsDirectoryURL = launchAgentsDirectoryURL
        self.logsRootDirectoryURL = logsRootDirectoryURL
        self.userName = userName
        self.homeDirectoryURL = homeDirectoryURL
    }

    // MARK: - Step 1–5: Build Read-Only Setup Plan

    public func buildSetupPlan(in rootURL: URL) -> [RunnerServiceSetupPlanItem] {
        let candidates = discovery.discoverRunners(in: rootURL)
        var items: [RunnerServiceSetupPlanItem] = []

        for candidate in candidates {
            let runnerName = candidate.registration?.agentName ?? candidate.directoryName

            if candidate.escapedRootBoundary || !candidate.configurationErrors.isEmpty || candidate.registration == nil {
                let err = candidate.configurationErrors.first ?? "Runner registration is incomplete."
                let fallbackSvc = candidate.serviceConfig?.serviceName ?? "actions.runner.\(candidate.directoryName)"
                let plistURL = launchAgentsDirectoryURL.appendingPathComponent("\(fallbackSvc).plist")
                items.append(
                    RunnerServiceSetupPlanItem(
                        runnerName: runnerName,
                        runnerDirectoryURL: candidate.directoryURL,
                        serviceName: fallbackSvc,
                        targetPlistURL: plistURL,
                        action: .skipNotConfigured,
                        isCurrentlyRunning: false,
                        isCurrentlyBusy: false,
                        explanation: err,
                        rollbackInstructions: "No changes will be made to \(runnerName)."
                    )
                )
                continue
            }

            let svcName = candidate.serviceConfig?.serviceName
                ?? Self.deriveDefaultServiceName(from: candidate)
            let plistURL = candidate.serviceConfig?.plistURL
                ?? launchAgentsDirectoryURL.appendingPathComponent("\(svcName).plist")

            let launchdSnap = launchdReader.readStatus(for: svcName)
            let logSnap = logReader.readSnapshot(for: candidate)
            let resolved = statusResolver.resolve(
                candidate: candidate,
                launchdSnapshot: launchdSnap,
                logSnapshot: logSnap
            ).runner

            let isRunning = launchdSnap.isRunning
            let isBusy = resolved.status == .busy

            let rollbackCmd = "launchctl unload \"\(plistURL.path)\" && (cd \"\(candidate.directoryURL.path)\" && ./svc.sh uninstall)"

            if let svcConfig = candidate.serviceConfig {
                let loadedProgramMismatch = RunnerServiceLifecycle.loadedProgramDiffers(launchdSnap, from: candidate.directoryURL)
                let needsRepair = svcConfig.isPlistPresent &&
                    (svcConfig.workingDirectoryURL?.path != candidate.directoryURL.path ||
                     svcConfig.effectiveProgram.map { RunnerServiceLifecycle.isRunnerScript($0, in: candidate.directoryURL) } != true ||
                     svcConfig.serviceName != plistURL.deletingPathExtension().lastPathComponent || loadedProgramMismatch)
                if !svcConfig.validationIssues.isEmpty || needsRepair {
                    items.append(
                        RunnerServiceSetupPlanItem(
                            runnerName: runnerName,
                            runnerDirectoryURL: candidate.directoryURL,
                            serviceName: svcName,
                            targetPlistURL: plistURL,
                            action: .repairInvalidConfiguration,
                            isCurrentlyRunning: isRunning,
                            isCurrentlyBusy: isBusy,
                            explanation: svcConfig.validationIssues.isEmpty
                                ? "The LaunchAgent must point to this runner's directory and service script."
                                : svcConfig.validationIssues.joined(separator: " "),
                            rollbackInstructions: rollbackCmd
                        )
                    )
                } else if svcConfig.isServiceFilePresent && svcConfig.isPlistPresent {
                    if svcConfig.hasAutomaticSupervision {
                        items.append(
                            RunnerServiceSetupPlanItem(
                                runnerName: runnerName,
                                runnerDirectoryURL: candidate.directoryURL,
                                serviceName: svcName,
                                targetPlistURL: plistURL,
                                action: .none,
                                isCurrentlyRunning: isRunning,
                                isCurrentlyBusy: isBusy,
                                explanation: "LaunchAgent \(svcName) is already installed with KeepAlive and ThrottleInterval=\(svcConfig.throttleInterval ?? 30).",
                                rollbackInstructions: rollbackCmd
                            )
                        )
                    } else {
                        items.append(
                            RunnerServiceSetupPlanItem(
                                runnerName: runnerName,
                                runnerDirectoryURL: candidate.directoryURL,
                                serviceName: svcName,
                                targetPlistURL: plistURL,
                                action: .updateSupervisionPolicy,
                                isCurrentlyRunning: isRunning,
                                isCurrentlyBusy: isBusy,
                                explanation: "Update \(plistURL.lastPathComponent) to ensure RunAtLoad=true, KeepAlive=true, and ThrottleInterval=30 while preserving official runner fields.",
                                rollbackInstructions: rollbackCmd
                            )
                        )
                    }
                } else {
                    items.append(
                        RunnerServiceSetupPlanItem(
                            runnerName: runnerName,
                            runnerDirectoryURL: candidate.directoryURL,
                            serviceName: svcName,
                            targetPlistURL: plistURL,
                            action: .installAndConfigure,
                            isCurrentlyRunning: isRunning,
                            isCurrentlyBusy: isBusy,
                            explanation: "Create runsvc.sh, .service, log directory, and LaunchAgent \(plistURL.path) with RunAtLoad=true, KeepAlive=true, ThrottleInterval=30.",
                            rollbackInstructions: rollbackCmd
                        )
                    )
                }
            } else {
                items.append(
                    RunnerServiceSetupPlanItem(
                        runnerName: runnerName,
                        runnerDirectoryURL: candidate.directoryURL,
                        serviceName: svcName,
                        targetPlistURL: plistURL,
                        action: .installAndConfigure,
                        isCurrentlyRunning: isRunning,
                        isCurrentlyBusy: isBusy,
                        explanation: "Install LaunchAgent \(plistURL.path) with RunAtLoad=true, KeepAlive=true, ThrottleInterval=30.",
                        rollbackInstructions: rollbackCmd
                    )
                )
            }
        }

        return items
    }

    // MARK: - Live Setup

    /// Applies the reviewed policy to one installation. A changed plist must be read
    /// again by launchd, even when its service is already loaded and stopped.
    func applySetup(
        for item: RunnerServiceSetupPlanItem,
        in rootURL: URL,
        backupRootURL: URL,
        startServices: Bool,
        lifecycle: RunnerServiceLifecycle,
        automatic: Bool = false
    ) async -> RunnerServiceSetupResult {
        guard item.action != .skipNotConfigured else {
            return .activation(.skipped(item.explanation))
        }
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let candidate = discovery.inspectCandidate(at: item.runnerDirectoryURL, canonicalRootURL: root),
              candidate.configurationErrors.isEmpty,
              (candidate.serviceConfig?.serviceName ?? Self.deriveDefaultServiceName(from: candidate)) == item.serviceName,
              isSafeTarget(item) else {
            return .activation(.skipped("The runner or its LaunchAgent configuration changed. Inspect the setup plan again."))
        }
        do {
            if !startServices {
                _ = try applyConfiguration(for: item, backupRootURL: backupRootURL)
                return item.action == .none ? .alreadyConfigured : .configured
            }

            guard let controller = launchdReader as? any LaunchdServiceControlling else {
                return .activation(.failed("LaunchAgent controls are unavailable."))
            }
            let disabled = try controller.isDisabled(serviceName: item.serviceName)
            if automatic {
                let fresh = launchdReader.readStatus(for: item.serviceName)
                guard fresh.querySucceeded, !fresh.isRunning, !disabled,
                      !Self.plistIsDisabled(item.targetPlistURL) else {
                    return .activation(.skipped("Service state changed. Automatic recovery deferred."))
                }
            }
            if item.action != .none {
                let before = launchdReader.readStatus(for: item.serviceName)
                if automatic && (!before.querySucceeded || before.isRunning) {
                    return .activation(.skipped("Service started before automatic configuration. No changes applied."))
                }
                let logs = logReader.readSnapshot(for: candidate)
                if let refusal = refusalToChange(item, service: before, logs: logs, lifecycle: lifecycle) {
                    return .activation(refusal)
                }
            }

            let backup = try applyConfiguration(for: item, backupRootURL: backupRootURL)
            var didBootout = false
            do {
                guard let prepared = discovery.inspectCandidate(at: item.runnerDirectoryURL, canonicalRootURL: root),
                      let config = prepared.serviceConfig, config.hasAutomaticSupervision,
                      let plist = lifecycle.validatedPlist(for: prepared, config: config),
                      plist.path == item.targetPlistURL.resolvingSymlinksInPath().path else {
                    throw Self.setupError("The prepared LaunchAgent failed validation. Inspect the setup plan again.")
                }
                let latest = launchdReader.readStatus(for: item.serviceName)
                if automatic && (!latest.querySucceeded || latest.isRunning) {
                    return .activation(.skipped("Service is running or its state changed. Automatic recovery deferred."))
                }
                if item.action == .none && latest.isLoaded {
                    if let refusal = refusalToUseService(item, service: latest) {
                        return .activation(refusal)
                    }
                    if disabled {
                        try controller.enable(serviceName: item.serviceName)
                    }
                    if latest.isRunning {
                        return disabled ? .configured : .alreadyConfigured
                    }
                    return .activation(await lifecycle.restart(candidate: prepared, onlyIfStopped: automatic))
                }

                let attempt = lifecycle.captureAttempt(for: prepared, service: latest)
                // A job can start while the backup and updated plist are being written.
                if let refusal = refusalToChange(item, service: latest, logs: attempt.previousLogs, lifecycle: lifecycle) {
                    if let backup { try rollback(using: backup) }
                    return .activation(refusal)
                }
                if latest.isLoaded || automatic {
                    if let refusal = lifecycle.refusalIfServiceChanged(since: latest) {
                        if let backup { try rollback(using: backup) }
                        return .activation(refusal)
                    }
                }
                if latest.isLoaded {
                    try controller.bootout(serviceName: item.serviceName)
                    didBootout = true
                }
                if disabled || (!latest.isLoaded && Self.plistIsDisabled(plist)) {
                    try controller.enable(serviceName: item.serviceName)
                }
                return .activation(try await lifecycle.activate(candidate: prepared, attempt: attempt) {
                    // RunAtLoad starts the listener when the updated LaunchAgent is registered.
                    try controller.bootstrap(plistURL: plist)
                })
            } catch {
                if let backup {
                    do {
                        try rollback(using: backup)
                    } catch {
                        return .activation(.failed("Could not restore the prior configuration. Check the setup backup. \(SecretRedactor.redact(error.localizedDescription))"))
                    }
                }
                if didBootout {
                    // Reapply the prior plist after a failed bootstrap so the existing service
                    // can still run. The restored settings also allow setup to be retried.
                    do {
                        try controller.bootstrap(plistURL: item.targetPlistURL)
                    } catch {
                        return .activation(.failed("Could not reload the LaunchAgent or restore the prior service. \(SecretRedactor.redact(error.localizedDescription))"))
                    }
                }
                throw error
            }
        } catch {
            return .activation(.failed(SecretRedactor.redact(error.localizedDescription)))
        }
    }

    /// Automatic recovery never interrupts a running service or overrides a disabled one.
    func recoverAutomatically(
        _ item: RunnerServiceSetupPlanItem, expectedRegistration: RunnerRegistration?,
        in rootURL: URL, backupRootURL: URL, lifecycle: RunnerServiceLifecycle
    ) async -> RunnerServiceSetupResult {
        guard let candidate = discovery.inspectCandidate(at: item.runnerDirectoryURL,
                canonicalRootURL: rootURL.standardizedFileURL.resolvingSymlinksInPath()),
              candidate.registration == expectedRegistration,
              candidate.registration != nil, candidate.hasValidBinaries, candidate.hasCredentials,
              !candidate.escapedRootBoundary,
              let controller = launchdReader as? any LaunchdServiceControlling else {
            return .activation(.needsSetup("The runner installation changed or is incomplete. Review Maintenance."))
        }
        do {
            let status = launchdReader.readStatus(for: item.serviceName)
            guard status.querySucceeded, !status.isRunning else {
                return .activation(.skipped("Service is running or its state cannot be verified."))
            }
            if try controller.isDisabled(serviceName: item.serviceName) {
                return .activation(.needsSetup("Automatic recovery respects this disabled service. Enable it explicitly in Maintenance."))
            }
            if Self.plistIsDisabled(item.targetPlistURL) {
                return .activation(.needsSetup("Automatic recovery respects Disabled in this LaunchAgent. Review Maintenance."))
            }
            return await applySetup(for: item, in: rootURL, backupRootURL: backupRootURL,
                                    startServices: true, lifecycle: lifecycle, automatic: true)
        } catch {
            return .activation(.failed(SecretRedactor.redact(error.localizedDescription)))
        }
    }

    private func refusalToUseService(
        _ item: RunnerServiceSetupPlanItem,
        service: LaunchdServiceSnapshot
    ) -> RunnerServiceActionResult? {
        guard service.querySucceeded else {
            return .skipped("Unable to determine the LaunchAgent state. \(service.errorMessage ?? "")")
        }
        if let path = service.plistPath,
           URL(fileURLWithPath: path).resolvingSymlinksInPath().path != item.targetPlistURL.resolvingSymlinksInPath().path {
            return .skipped("The loaded LaunchAgent points to a different plist.")
        }
        return nil
    }

    private func refusalToChange(
        _ item: RunnerServiceSetupPlanItem,
        service: LaunchdServiceSnapshot,
        logs: RunnerLogSnapshot,
        lifecycle: RunnerServiceLifecycle
    ) -> RunnerServiceActionResult? {
        if let refusal = refusalToUseService(item, service: service) { return refusal }
        if service.isRunning && (item.action == .repairInvalidConfiguration ||
            RunnerServiceLifecycle.loadedProgramDiffers(service, from: item.runnerDirectoryURL)) {
            return .skipped("Unable to establish the activity of a running LaunchAgent with invalid runner configuration.")
        }
        return lifecycle.refusalToInterrupt(service: service, logs: logs)
    }

    // MARK: - Filesystem Preparation, Validation, and Backup

    @discardableResult
    public func applyConfiguration(
        for item: RunnerServiceSetupPlanItem,
        backupRootURL: URL
    ) throws -> ServiceSetupBackup? {
        guard item.action != .skipNotConfigured, item.action != .none else { return nil }
        guard isSafeTarget(item) else {
            throw Self.setupError("The LaunchAgent plist must be installed in the current user's LaunchAgents directory.")
        }
        let fileManager = FileManager.default
        let runnerDir = item.runnerDirectoryURL
        let serviceFileURL = runnerDir.appendingPathComponent(".service")
        let plistURL = item.targetPlistURL

        // 1. Back up existing .plist and .service if present
        let backupDir = backupRootURL.appendingPathComponent(item.serviceName, isDirectory: true)
        try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)

        var backedUpPlistURL: URL?
        if fileManager.fileExists(atPath: plistURL.path) {
            let dest = backupDir.appendingPathComponent(plistURL.lastPathComponent)
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            try fileManager.copyItem(at: plistURL, to: dest)
            backedUpPlistURL = dest
        }

        var backedUpServiceFileURL: URL?
        if fileManager.fileExists(atPath: serviceFileURL.path) {
            let dest = backupDir.appendingPathComponent(".service.bak")
            if fileManager.fileExists(atPath: dest.path) {
                try fileManager.removeItem(at: dest)
            }
            try fileManager.copyItem(at: serviceFileURL, to: dest)
            backedUpServiceFileURL = dest
        }

        let backup = ServiceSetupBackup(
            runnerDirectoryURL: runnerDir,
            serviceName: item.serviceName,
            backupDirectoryURL: backupDir,
            backedUpPlistURL: backedUpPlistURL,
            backedUpServiceFileURL: backedUpServiceFileURL
        )

        let serviceLogDir = logsRootDirectoryURL.appendingPathComponent(item.serviceName, isDirectory: true)
        var plistDict = loadOrRenderBasePlist(for: item, runnerDir: runnerDir, serviceLogDir: serviceLogDir)

        if item.action != .updateSupervisionPolicy {
            // Prepare the service script and required paths for a new or repaired installation.
            let binRunsvcURL = runnerDir.appendingPathComponent("bin/runsvc.sh")
            let rootRunsvcURL = runnerDir.appendingPathComponent("runsvc.sh")
            let canonicalRunner = runnerDir.resolvingSymlinksInPath().path
            guard rootRunsvcURL.resolvingSymlinksInPath().path == canonicalRunner + "/runsvc.sh" else {
                throw Self.setupError("The runner service script must be inside the runner directory.")
            }
            if !fileManager.fileExists(atPath: rootRunsvcURL.path),
               binRunsvcURL.resolvingSymlinksInPath().path == canonicalRunner + "/bin/runsvc.sh",
               fileManager.fileExists(atPath: binRunsvcURL.path) {
                try fileManager.copyItem(at: binRunsvcURL, to: rootRunsvcURL)
            }
            guard fileManager.fileExists(atPath: rootRunsvcURL.path) else {
                throw Self.setupError("The runner service script is missing.")
            }
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rootRunsvcURL.path)
            try fileManager.createDirectory(at: serviceLogDir, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let existingArgs = plistDict["ProgramArguments"] as? [String] ?? []
            plistDict["Label"] = item.serviceName
            plistDict.removeValue(forKey: "Program")
            plistDict["ProgramArguments"] = [rootRunsvcURL.path] + existingArgs.dropFirst()
            plistDict["WorkingDirectory"] = runnerDir.path
            plistDict["StandardOutPath"] = plistDict["StandardOutPath"] ?? serviceLogDir.appendingPathComponent("stdout.log").path
            plistDict["StandardErrorPath"] = plistDict["StandardErrorPath"] ?? serviceLogDir.appendingPathComponent("stderr.log").path
            var environment = (plistDict["EnvironmentVariables"] as? [String: Any]) ?? [:]
            environment["ACTIONS_RUNNER_SVC"] = environment["ACTIONS_RUNNER_SVC"] ?? "1"
            plistDict["EnvironmentVariables"] = environment
            plistDict["ProcessType"] = plistDict["ProcessType"] ?? "Interactive"
            plistDict["SessionCreate"] = plistDict["SessionCreate"] ?? true
        }
        plistDict["RunAtLoad"] = true
        plistDict["KeepAlive"] = true
        plistDict["ThrottleInterval"] = 30

        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try Self.validatePlistData(plistData, expectedServiceName: item.serviceName, expectedWorkingDir: runnerDir.path)
        try plistData.write(to: plistURL, options: .atomic)

        if item.action != .updateSupervisionPolicy {
            do {
                try (plistURL.path + "\n").write(to: serviceFileURL, atomically: true, encoding: .utf8)
            } catch {
                try rollback(using: backup)
                throw error
            }
        }
        return backup
    }

    public func rollback(using backup: ServiceSetupBackup) throws {
        let fileManager = FileManager.default
        let plistURL = launchAgentsDirectoryURL.appendingPathComponent("\(backup.serviceName).plist")
        let serviceFileURL = backup.runnerDirectoryURL.appendingPathComponent(".service")

        if let backedUpPlist = backup.backedUpPlistURL, fileManager.fileExists(atPath: backedUpPlist.path) {
            if fileManager.fileExists(atPath: plistURL.path) {
                try fileManager.removeItem(at: plistURL)
            }
            try fileManager.copyItem(at: backedUpPlist, to: plistURL)
        } else if fileManager.fileExists(atPath: plistURL.path) {
            try fileManager.removeItem(at: plistURL)
        }

        if let backedUpService = backup.backedUpServiceFileURL, fileManager.fileExists(atPath: backedUpService.path) {
            if fileManager.fileExists(atPath: serviceFileURL.path) {
                try fileManager.removeItem(at: serviceFileURL)
            }
            try fileManager.copyItem(at: backedUpService, to: serviceFileURL)
        } else if fileManager.fileExists(atPath: serviceFileURL.path) {
            try fileManager.removeItem(at: serviceFileURL)
        }
    }

    public static func validatePlistData(
        _ data: Data,
        expectedServiceName: String,
        expectedWorkingDir: String
    ) throws {
        guard let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw NSError(domain: "ServiceSetupManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Generated LaunchAgent plist is not a valid dictionary."])
        }
        guard (obj["Label"] as? String) == expectedServiceName else {
            throw NSError(domain: "ServiceSetupManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "LaunchAgent Label does not match expected service name."])
        }
        let workingDirectory = (obj["WorkingDirectory"] as? String).map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        }
        guard workingDirectory?.path == URL(fileURLWithPath: expectedWorkingDir).resolvingSymlinksInPath().path else {
            throw NSError(domain: "ServiceSetupManager", code: 4, userInfo: [NSLocalizedDescriptionKey: "LaunchAgent WorkingDirectory does not match runner directory."])
        }
        guard (obj["RunAtLoad"] as? Bool) == true, (obj["KeepAlive"] as? Bool) == true else {
            throw NSError(domain: "ServiceSetupManager", code: 5, userInfo: [NSLocalizedDescriptionKey: "LaunchAgent supervision keys (RunAtLoad / KeepAlive) are missing."])
        }
        guard (obj["ThrottleInterval"] as? Int) == 30 else {
            throw NSError(domain: "ServiceSetupManager", code: 6, userInfo: [NSLocalizedDescriptionKey: "LaunchAgent ThrottleInterval is not set to 30."])
        }
    }

    // MARK: - Helpers

    private func isSafeTarget(_ item: RunnerServiceSetupPlanItem) -> Bool {
        RunnerServiceLifecycle.validatedTarget(
            item.targetPlistURL, serviceName: item.serviceName, in: launchAgentsDirectoryURL
        ) != nil
    }

    private static func plistIsDisabled(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return false
        }
        return plist["Disabled"] as? Bool == true
    }

    private static func setupError(_ message: String) -> NSError {
        NSError(domain: "ServiceSetupManager", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func loadOrRenderBasePlist(
        for item: RunnerServiceSetupPlanItem,
        runnerDir: URL,
        serviceLogDir: URL
    ) -> [String: Any] {
        // 1. If existing valid plist exists, preserve its fields
        if let existingData = try? Data(contentsOf: item.targetPlistURL),
           let existingDict = try? PropertyListSerialization.propertyList(from: existingData, options: [], format: nil) as? [String: Any] {
            return existingDict
        }

        // 2. Otherwise render from bin/actions.runner.plist.template if available
        let templateURL = runnerDir.appendingPathComponent("bin/actions.runner.plist.template")
        if let templateText = try? String(contentsOf: templateURL, encoding: .utf8) {
            let rendered = templateText
                .replacingOccurrences(of: "{{User}}", with: userName)
                .replacingOccurrences(of: "{{SvcName}}", with: item.serviceName)
                .replacingOccurrences(of: "{{RunnerRoot}}", with: runnerDir.path)
                .replacingOccurrences(of: "{{UserHome}}", with: homeDirectoryURL.path)
            if let renderedData = rendered.data(using: .utf8),
               let dict = try? PropertyListSerialization.propertyList(from: renderedData, options: [], format: nil) as? [String: Any] {
                return dict
            }
        }

        // 3. Fallback standard dictionary matching official GitHub runner template
        return [
            "Label": item.serviceName,
            "ProgramArguments": [runnerDir.appendingPathComponent("runsvc.sh").path],
            "UserName": userName,
            "WorkingDirectory": runnerDir.path,
            "RunAtLoad": true,
            "StandardOutPath": serviceLogDir.appendingPathComponent("stdout.log").path,
            "StandardErrorPath": serviceLogDir.appendingPathComponent("stderr.log").path,
            "EnvironmentVariables": ["ACTIONS_RUNNER_SVC": "1"],
            "ProcessType": "Interactive",
            "SessionCreate": true
        ]
    }

    public static func deriveDefaultServiceName(from candidate: DiscoveredRunnerCandidate) -> String {
        let repoPart = candidate.registration?.repositoryDisplayName?
            .replacingOccurrences(of: "/", with: "-") ?? "local"
        let agentPart = (candidate.registration?.agentName ?? candidate.directoryName)
            .replacingOccurrences(of: " ", with: "_")
        return "actions.runner.\(repoPart).\(agentPart)"
    }
}
