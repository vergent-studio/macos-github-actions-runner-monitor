import Foundation

public struct RunnerRegistrationTransitionRequest: Sendable, Equatable {
    public let sourceAccount: GitHubAccount
    public let destination: RunnerRegistrationConfiguration
    public let supervision: RunnerSupervisionSettings
    public let expectedSourceRegistration: RunnerRegistration?

    public init(sourceAccount: GitHubAccount, destination: RunnerRegistrationConfiguration, supervision: RunnerSupervisionSettings, expectedSourceRegistration: RunnerRegistration? = nil) {
        self.sourceAccount = sourceAccount
        self.destination = destination
        self.supervision = supervision
        self.expectedSourceRegistration = expectedSourceRegistration
    }
}

extension AppState {
    @discardableResult
    public func submitRegistrationChange(for runnerID: String, request: RunnerRegistrationTransitionRequest, deferUntilIdle: Bool = false, installer: any RunnerInstalling = RunnerInstaller(), title: String = "Update runner name and work directory") -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let plan = RunnerManagementPlan(title: title, runner: runner, discoveryRootURL: URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath))
        let provider = github.provider
        return submitManagementOperation(plan, deferUntilIdle: deferUntilIdle) { context in
            await RunnerRegistrationTransition.apply(request, context: context, provider: provider, installer: installer)
        }
    }
}

/// Source and destination credentials are acquired before interruption. A failed destination
/// configuration is compensated with a fresh source registration when its state is known.
struct RunnerRegistrationTransition {
    static func retainedRequest(at directory: URL) throws -> RunnerRegistrationTransitionRequest? {
        guard let receipt = try RegistrationTransitionReceipt.load(at: directory) else { return nil }
        return .init(sourceAccount: receipt.source.account, destination: receipt.destination, supervision: (receipt.reviewedPolicy ?? receipt.originalPolicy).settings)
    }

    static func apply(_ request: RunnerRegistrationTransitionRequest, context: RunnerManagementContext, provider: any GitHubManaging, installer: any RunnerInstalling = RunnerInstaller()) async -> RunnerManagementResult {
        guard let candidate = context.candidate else { return .init(outcome: .skipped, message: "The runner installation is no longer present.") }
        let directory = candidate.directoryURL
        var steps: [String] = []
        var receipt: RegistrationTransitionReceipt?
        var serviceRemoved = false
        var sourceRemoved = false
        var destinationRegistered = false
        var hadRetainedReceipt = false
        do {
            try validate(request, candidate: candidate, context: context)
            let pendingReceipt = try RegistrationTransitionReceipt.load(at: directory)
            hadRetainedReceipt = pendingReceipt != nil
            if var pendingReceipt {
                if let identity = pendingReceipt.directoryIdentity, try directoryIdentity(directory) != identity { throw RunnerInstallationError.invalid("The retained installation directory was replaced. Inspect its recovery plan before continuing.") }
                guard pendingReceipt.matches(request) else { throw RunnerInstallationError.invalid("A previous registration transition is unfinished. Resume its original reviewed settings or resolve its recorded resources first.") }
                receipt = pendingReceipt
                if let registration = candidate.registration, pendingReceipt.destinationMatches(registration) {
                    let remote = try await provider.runner(id: registration.agentId, target: request.destination.target, account: request.destination.account)
                    guard remote != nil else { throw RunnerInstallationError.invalid("The retained destination registration is missing on GitHub. Inspect both targets before retrying.") }
                    steps.append("Resumed the verified destination registration")
                    let activation = try await prepareService(candidate: candidate, settings: request.supervision, original: pendingReceipt, context: context)
                    steps += activation.completedSteps
                    if activation.succeeded { try clearReceipts(directory: directory, expected: pendingReceipt) }
                    return .init(outcome: activation.outcome, message: activation.message, completedSteps: steps, recoveryInstructions: activation.recoveryInstructions, resultingRunnerID: directory.path)
                }
                if let source = candidate.registration {
                    guard pendingReceipt.sourceMatches(source), let remote = try await provider.runner(id: source.agentId, target: pendingReceipt.source.target, account: pendingReceipt.source.account), remote.name == pendingReceipt.source.name, !remote.busy else { throw RunnerInstallationError.invalid("The retained source registration cannot be verified as idle. Inspect local and GitHub state before retrying.") }
                    pendingReceipt.sourceRegistrationID = source.agentId
                    receipt = pendingReceipt
                    steps.append("Resumed the verified source registration")
                } else {
                    guard try await provider.runner(id: pendingReceipt.sourceRegistrationID, target: pendingReceipt.source.target, account: pendingReceipt.source.account) == nil else { throw RunnerInstallationError.invalid("The source registration remains on GitHub without its local configuration. Inspect and resolve it before retrying; no destination registration was created.") }
                    sourceRemoved = true
                    serviceRemoved = true
                }
            }
            if receipt == nil {
                if let expected = request.expectedSourceRegistration, candidate.registration != expected {
                    throw RunnerInstallationError.invalid("The registration changed after review. Refresh and review the change again.")
                }
                guard let registration = candidate.registration, let sourceTarget = GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl), request.sourceAccount.host == sourceTarget.host else { throw RunnerInstallationError.invalid("Select an authorized source account for this runner's current target.") }
                await context.reportProgress("Checking source registration and current metadata…")
                let sourceInventory = try await provider.inventory(for: sourceTarget, account: request.sourceAccount)
                guard let sourceRemote = sourceInventory.runners.first(where: { $0.id == registration.agentId }), !sourceRemote.busy else { return .init(outcome: .skipped, message: "The source registration is missing or GitHub reports an active job. Refresh and review the change again.") }
                if sourceTarget.scope == .organization, let message = sourceInventory.groupMessage {
                    throw RunnerInstallationError.invalid("Current group membership could not be verified. \(message)")
                }
                let sourceGroup = sourceInventory.groups.first { $0.runnerIDs.contains(registration.agentId) }?.name
                let source = RunnerRegistrationConfiguration(account: request.sourceAccount, target: sourceTarget, name: registration.agentName, workDirectory: registration.workFolder ?? "_work", labels: sourceRemote.labels.filter(\.isCustom).map(\.name), groupName: sourceGroup, includeDefaultLabels: sourceRemote.labels.contains { !$0.isCustom && $0.name.lowercased() == "self-hosted" })
                if sameConfiguration(source, request.destination), samePolicy(request.supervision, candidate: candidate, context: context) {
                    return .init(outcome: .succeeded, message: "No changes required.")
                }
                let backup = context.backupRootURL.appendingPathComponent("Registration-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                var plistURL: URL?
                if let service = candidate.serviceConfig, service.isServiceFilePresent || service.isPlistPresent {
                    guard let validated = context.lifecycle.validatedPlist(for: candidate, config: service) else { throw RunnerInstallationError.invalid("Repair the runner LaunchAgent before changing registration.") }
                    plistURL = validated
                    try FileManager.default.copyItem(at: validated, to: backup.appendingPathComponent("LaunchAgent.plist"))
                    try FileManager.default.copyItem(at: directory.appendingPathComponent(".service"), to: backup.appendingPathComponent(".service"))
                }
                let settings = candidate.serviceConfig
                let service = settings.map { context.launchdReader.readStatus(for: $0.serviceName) }
                let originalPolicy = RegistrationTransitionReceipt.Policy(runAtLoad: settings?.runAtLoad ?? false, keepAlive: settings?.keepAlive ?? false, throttleInterval: settings?.throttleInterval ?? 30, shouldBeRunning: service?.isRunning ?? false)
                receipt = RegistrationTransitionReceipt(source: source, destination: request.destination, sourceRegistrationID: registration.agentId, backupDirectoryURL: backup, originalPlistURL: plistURL, originalServiceName: settings?.serviceName, originalPolicy: originalPolicy, directoryIdentity: try directoryIdentity(directory), reviewedPolicy: .init(settings: request.supervision))
            }
            guard let original = receipt else { throw RunnerInstallationError.invalid("The transition recovery plan could not be prepared.") }
            await context.reportProgress("Validating the destination and fresh configuration credentials…")
            let destinationInventory = try await provider.inventory(for: request.destination.target, account: request.destination.account)
            guard !destinationInventory.runners.contains(where: { $0.name.caseInsensitiveCompare(request.destination.name) == .orderedSame && !(original.source.target.id == request.destination.target.id && $0.id == original.sourceRegistrationID) }) else { throw RunnerInstallationError.invalid("The destination already has a runner with this name. Choose a different name before retrying.") }
            if let group = request.destination.groupName, !destinationInventory.groups.contains(where: { $0.name == group }) { throw RunnerInstallationError.invalid("The selected destination group is unavailable.") }
            let destinationToken = try await freshToken(provider: provider, configuration: request.destination, removal: false)
            // A fresh source registration token permits compensation after source deregistration.
            _ = try await freshToken(provider: provider, configuration: original.source, removal: false)
            let removalToken = try await freshToken(provider: provider, configuration: original.source, removal: true)
            if let identity = original.directoryIdentity, try directoryIdentity(directory) != identity { throw RunnerInstallationError.invalid("The installation directory changed during validation. Review the transition again.") }
            try original.save(at: directory)
            if !sourceRemoved {
                await context.reportProgress("Rechecking current job activity before changing registration…")
                guard let current = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), current.registration == candidate.registration, current.serviceConfig == candidate.serviceConfig else { throw RunnerInstallationError.invalid("The runner configuration changed during validation. Review the transition again.") }
                if let service = current.serviceConfig.map({ context.launchdReader.readStatus(for: $0.serviceName) }) {
                    let logs = context.logReader.readSnapshot(for: current)
                    if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: logs) { throw RunnerInstallationError.invalid(refusal.message) }
                    if logs.hasPendingJob || logs.currentJob != nil || (logs.isManualSession && !logs.sessionExited) { throw RunnerInstallationError.invalid("The listener became busy or manual activity cannot be interrupted.") }
                    if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) { throw RunnerInstallationError.invalid(refusal.message) }
                }
                let remote = try await provider.runner(id: original.sourceRegistrationID, target: original.source.target, account: request.sourceAccount)
                guard remote != nil, remote?.busy == false else { throw RunnerInstallationError.invalid("The source runner is missing or became busy on GitHub. Review again after its job finishes.") }
                await context.reportProgress("Uninstalling the current service and registration…")
                guard let immediatelyCurrent = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), immediatelyCurrent.registration == current.registration, immediatelyCurrent.serviceConfig == current.serviceConfig else {
                    throw RunnerInstallationError.invalid("The runner configuration changed during the final GitHub check. Review the transition again.")
                }
                let immediateLogs = context.logReader.readSnapshot(for: immediatelyCurrent)
                guard !immediateLogs.hasPendingJob, immediateLogs.currentJob == nil, !(immediateLogs.isManualSession && !immediateLogs.sessionExited), immediateLogs.logAccessError == nil else { throw RunnerInstallationError.invalid("Current job or manual listener activity cannot be interrupted.") }
                serviceRemoved = immediatelyCurrent.serviceConfig?.isServiceFilePresent == true || immediatelyCurrent.serviceConfig?.isPlistPresent == true
                try await uninstallService(candidate: immediatelyCurrent, context: context)
                steps.append("Backed up and uninstalled the source service")
                try await installer.removeConfiguration(at: directory, token: removalToken, progress: context.reportProgress)
                sourceRemoved = true
                guard try await provider.runner(id: original.sourceRegistrationID, target: original.source.target, account: request.sourceAccount) == nil else { throw RunnerInstallationError.invalid("GitHub still reports the source registration. Destination registration was stopped.") }
                steps.append("Verified source registration removal")
            }
            await context.reportProgress("Configuring the reviewed destination registration…")
            let beforeConfiguration = try recoveryCandidate(original, directory: directory, context: context)
            guard beforeConfiguration.registration == nil, !beforeConfiguration.hasCredentials else { throw RunnerInstallationError.invalid("Registration files appeared before destination configuration. Inspect the retained resources before retrying.") }
            let registration = try await installer.configure(at: directory, configuration: request.destination, token: destinationToken, progress: context.reportProgress)
            destinationRegistered = true
            guard let remote = try await provider.runner(id: registration.agentId, target: request.destination.target, account: request.destination.account), remote.name == request.destination.name else { throw RunnerInstallationError.invalid("The new registration exists locally but could not be verified on GitHub. Inspect the destination before retrying.") }
            steps.append("Verified destination registration \(registration.agentId)")
            guard let configured = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), configured.registration?.agentId == registration.agentId, configured.hasCredentials else { throw RunnerInstallationError.invalid("The destination configuration is incomplete. Inspect retained registration files before retrying.") }
            let activation = try await prepareService(candidate: configured, settings: request.supervision, original: original, context: context)
            steps += activation.completedSteps
            if activation.succeeded { try clearReceipts(directory: directory, expected: original) }
            return .init(outcome: activation.outcome, message: activation.succeeded ? "Runner registration updated. \(activation.message)" : activation.message, completedSteps: steps, recoveryInstructions: activation.succeeded ? nil : "The verified destination registration is retained. Retry the same reviewed settings to resume service setup. \(activation.recoveryInstructions ?? "")", resultingRunnerID: directory.path)
        } catch {
            if let original = receipt, sourceRemoved, !destinationRegistered {
                // A failed configure may still have created a remote or local registration.
                let local = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL)?.registration
                if let local, original.destinationMatches(local) {
                    return .init(outcome: .failed, message: error.localizedDescription, completedSteps: steps, recoveryInstructions: "A destination registration is retained locally. Retry these reviewed settings to verify and resume service setup.")
                }
                do {
                    let inventory = try await provider.inventory(for: original.destination.target, account: original.destination.account)
                    guard !inventory.runners.contains(where: { $0.name.caseInsensitiveCompare(original.destination.name) == .orderedSame }) else { throw RunnerInstallationError.invalid("A destination registration may remain after the failed command.") }
                    await context.reportProgress("Restoring the source registration after the failed transition…")
                    let token = try await freshToken(provider: provider, configuration: original.source, removal: false)
                    let recovery = try recoveryCandidate(original, directory: directory, context: context)
                    guard recovery.registration == nil, !recovery.hasCredentials else { throw RunnerInstallationError.invalid("Registration files appeared during compensation. Retain them and inspect local and remote state before retrying.") }
                    let restored = try await installer.configure(at: directory, configuration: original.source, token: token, progress: context.reportProgress)
                    guard try await provider.runner(id: restored.agentId, target: original.source.target, account: original.source.account) != nil, let restoredCandidate = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL) else { throw RunnerInstallationError.invalid("The compensating source registration could not be verified.") }
                    let restoredService = try await prepareService(candidate: restoredCandidate, settings: original.originalPolicy.settings, original: original, context: context)
                    guard restoredService.succeeded else { throw RunnerInstallationError.invalid(restoredService.message) }
                    try clearReceipts(directory: directory, expected: original)
                    steps.append("Restored and verified a fresh source registration")
                    return .init(outcome: .failed, message: error.localizedDescription, completedSteps: steps, recoveryInstructions: "The original target and settings were restored with a fresh GitHub registration. Refresh and review the requested change again.", resultingRunnerID: directory.path)
                } catch let recoveryError {
                    return .init(outcome: .failed, message: error.localizedDescription, completedSteps: steps, recoveryInstructions: "Source recovery requires attention. \(recoveryError.localizedDescription) Retained recovery plan · \(directory.appendingPathComponent(RegistrationTransitionReceipt.filename).path)")
                }
            }
            if let original = receipt, serviceRemoved, !sourceRemoved {
                do {
                    guard let remaining = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), remaining.registration?.agentId == original.sourceRegistrationID else { throw RunnerInstallationError.invalid("Source removal may have partially completed; inspect local and remote registration before retrying.") }
                    try await restoreOriginalService(original, context: context)
                    try clearReceipts(directory: directory, expected: original)
                    steps.append("Restored the original service configuration")
                } catch let recoveryError {
                    return .init(outcome: .failed, message: error.localizedDescription, completedSteps: steps, recoveryInstructions: "Service recovery requires attention. \(recoveryError.localizedDescription)")
                }
            } else if !sourceRemoved, receipt != nil, !hadRetainedReceipt {
                if let receipt { try? clearReceipts(directory: directory, expected: receipt) }
            }
            return .init(outcome: .failed, message: error.localizedDescription, completedSteps: steps, recoveryInstructions: "Review current local and GitHub registration state before retrying. Retained source work files have not been deleted.")
        }
    }

    private static func sameConfiguration(_ lhs: RunnerRegistrationConfiguration, _ rhs: RunnerRegistrationConfiguration) -> Bool {
        lhs.account.id == rhs.account.id && lhs.target.id == rhs.target.id && lhs.name == rhs.name && lhs.workDirectory == rhs.workDirectory && Set(lhs.labels.map { $0.lowercased() }) == Set(rhs.labels.map { $0.lowercased() }) && lhs.groupName == rhs.groupName && lhs.includeDefaultLabels == rhs.includeDefaultLabels
    }

    private static func samePolicy(_ settings: RunnerSupervisionSettings, candidate: DiscoveredRunnerCandidate, context: RunnerManagementContext) -> Bool {
        guard let config = candidate.serviceConfig else { return !settings.shouldBeRunning }
        let live = context.launchdReader.readStatus(for: config.serviceName)
        return live.querySucceeded && config.runAtLoad == settings.runAtLoad && config.keepAlive == settings.keepAlive && config.throttleInterval == settings.throttleInterval && live.isRunning == settings.shouldBeRunning
    }

    private static func freshToken(provider: any GitHubManaging, configuration: RunnerRegistrationConfiguration, removal: Bool) async throws -> GitHubRunnerToken {
        for _ in 0..<2 {
            let token = try await removal ? provider.removalToken(target: configuration.target, account: configuration.account) : provider.registrationToken(target: configuration.target, account: configuration.account)
            if token.expiresAt.timeIntervalSinceNow > 15 { return token }
        }
        throw RunnerInstallationError.invalid("GitHub did not provide a usable fresh configuration credential. Sign in and retry.")
    }

    private static func validate(_ request: RunnerRegistrationTransitionRequest, candidate: DiscoveredRunnerCandidate, context: RunnerManagementContext) throws {
        let directory = candidate.directoryURL
        let installation = RunnerInstallationRequest(directoryURL: directory, configuration: request.destination, supervision: request.supervision)
        try RunnerInstallationOperation.validate(installation, root: context.discoveryRootURL)
        let old = candidate.registration?.workFolder ?? "_work"
        let new = request.destination.workDirectory
        let work = new.hasPrefix("/") ? URL(fileURLWithPath: new).standardizedFileURL : directory.appendingPathComponent(new).standardizedFileURL
        guard work.resolvingSymlinksInPath() == work else { throw RunnerInstallationError.invalid("The selected work directory passes through a symbolic link. Choose a dedicated directory.") }
        guard !directory.path.hasPrefix(work.path + "/"), work != directory else { throw RunnerInstallationError.invalid("The work directory cannot contain the runner installation.") }
        if new != old, FileManager.default.fileExists(atPath: work.path) {
            let children = try FileManager.default.contentsOfDirectory(atPath: work.path)
            guard children.isEmpty else { throw RunnerInstallationError.invalid("Choose an empty new work directory. Existing work files are retained at the original path.") }
        }
        for other in context.discovery.discoverRunners(in: context.discoveryRootURL) where other.directoryURL != directory {
            let otherWork = other.registration?.workFolder ?? "_work"
            let url = otherWork.hasPrefix("/") ? URL(fileURLWithPath: otherWork).standardizedFileURL : other.directoryURL.appendingPathComponent(otherWork).standardizedFileURL
            guard work != url, !work.path.hasPrefix(url.path + "/"), !url.path.hasPrefix(work.path + "/"), work != other.directoryURL, !work.path.hasPrefix(other.directoryURL.path + "/"), !other.directoryURL.path.hasPrefix(work.path + "/") else { throw RunnerInstallationError.invalid("The selected work directory overlaps another runner's installation or work files.") }
        }
    }

    private static func uninstallService(candidate: DiscoveredRunnerCandidate, context: RunnerManagementContext) async throws {
        guard let config = candidate.serviceConfig, config.isServiceFilePresent || config.isPlistPresent else { return }
        guard let plist = context.lifecycle.validatedPlist(for: candidate, config: config), let controller = context.launchdReader as? any LaunchdServiceControlling else { throw RunnerInstallationError.invalid("The source LaunchAgent cannot be safely uninstalled.") }
        let service = context.launchdReader.readStatus(for: config.serviceName)
        let logs = context.logReader.readSnapshot(for: candidate)
        if logs.hasPendingJob || logs.currentJob != nil || (logs.isManualSession && !logs.sessionExited) { throw RunnerInstallationError.invalid("Current job or manual listener activity cannot be interrupted.") }
        if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: logs) { throw RunnerInstallationError.invalid(refusal.message) }
        if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) { throw RunnerInstallationError.invalid(refusal.message) }
        let identity = try directoryIdentity(candidate.directoryURL)
        let reference = candidate.directoryURL.appendingPathComponent(".service")
        let plistData = try Data(contentsOf: plist)
        let referenceData = try Data(contentsOf: reference)
        if service.isLoaded { try controller.bootout(serviceName: config.serviceName) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while true {
            try Task.checkCancellation()
            let stopped = context.launchdReader.readStatus(for: config.serviceName)
            guard stopped.querySucceeded else { throw RunnerInstallationError.invalid("The source service state became unknown while waiting for unload. Registration changes were stopped.") }
            if !stopped.isLoaded {
                guard !stopped.isRunning else { throw RunnerInstallationError.invalid("The source service reported contradictory live state during unload.") }
                break
            }
            // The original process may still be exiting. A replacement process or
            // changed service configuration is never treated as successful bootout.
            guard service.isLoaded, stopped.serviceName == service.serviceName,
                  stopped.runsCount == service.runsCount, stopped.plistPath == service.plistPath,
                  stopped.programPath == service.programPath, stopped.workingDirectoryPath == service.workingDirectoryPath,
                  (!stopped.isRunning && stopped.pid == nil || service.isRunning && stopped.pid == service.pid && stopped.processStartedAt == service.processStartedAt) else {
                throw RunnerInstallationError.invalid("The source service changed while waiting for unload. Inspect the replacement before retrying.")
            }
            let currentLogs = context.logReader.readSnapshot(for: candidate)
            guard !currentLogs.hasPendingJob, currentLogs.currentJob == nil, !(currentLogs.isManualSession && !currentLogs.sessionExited) else {
                throw RunnerInstallationError.invalid("New job or manual listener activity appeared while waiting for service unload.")
            }
            guard clock.now < deadline else { throw RunnerInstallationError.invalid("The source service did not finish unloading within three seconds. Registration changes were stopped; retry after inspecting its state.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard try directoryIdentity(candidate.directoryURL) == identity,
              let current = context.discovery.inspectCandidate(at: candidate.directoryURL, canonicalRootURL: context.discoveryRootURL),
              current.registration == candidate.registration, current.serviceConfig == candidate.serviceConfig,
              context.lifecycle.validatedPlist(for: current, config: config) == plist,
              try Data(contentsOf: plist) == plistData, try Data(contentsOf: reference) == referenceData else {
            throw RunnerInstallationError.invalid("The installation or service files changed during unload. Registration changes were stopped.")
        }
        let finalLogs = context.logReader.readSnapshot(for: current)
        guard !finalLogs.hasPendingJob, finalLogs.currentJob == nil, !(finalLogs.isManualSession && !finalLogs.sessionExited) else {
            throw RunnerInstallationError.invalid("New runner activity prevents removing the stopped service configuration.")
        }
        let finalService = context.launchdReader.readStatus(for: config.serviceName)
        guard finalService.querySucceeded, !finalService.isLoaded, !finalService.isRunning else {
            throw RunnerInstallationError.invalid("The source service changed after unload. Registration changes were stopped.")
        }
        try FileManager.default.removeItem(at: plist)
        if FileManager.default.fileExists(atPath: reference.path) { try FileManager.default.removeItem(at: reference) }
    }

    private static func prepareService(candidate: DiscoveredRunnerCandidate, settings: RunnerSupervisionSettings, original: RegistrationTransitionReceipt, context: RunnerManagementContext) async throws -> RunnerManagementResult {
        if let identity = original.directoryIdentity, try directoryIdentity(candidate.directoryURL) != identity { throw RunnerInstallationError.invalid("The installation directory changed before service configuration.") }
        guard let current = context.discovery.inspectCandidate(at: candidate.directoryURL, canonicalRootURL: context.discoveryRootURL), current.registration == candidate.registration, current.serviceConfig == candidate.serviceConfig else { throw RunnerInstallationError.invalid("The registration or service changed before service configuration. Refresh and review again.") }
        let currentLogs = context.logReader.readSnapshot(for: current)
        guard !currentLogs.hasPendingJob, currentLogs.currentJob == nil, !(currentLogs.isManualSession && !currentLogs.sessionExited) else { throw RunnerInstallationError.invalid("A current job or manual listener prevents service configuration. Wait for it to finish before retrying.") }
        if original.originalPlistURL == nil, !settings.shouldBeRunning { return .init(outcome: .succeeded, message: "Registration configured. The local service remains uninstalled.") }
        let setup = ServiceSetupManager(discovery: context.discovery, launchdReader: context.launchdReader, logReader: context.logReader, launchAgentsDirectoryURL: context.discovery.launchAgentsDirectoryURL, logsRootDirectoryURL: context.discovery.launchAgentsDirectoryURL.deletingLastPathComponent().appendingPathComponent("Logs"))
        guard let item = setup.buildSetupPlan(in: context.discoveryRootURL).first(where: { $0.id == candidate.id }), item.action != .skipNotConfigured else { throw RunnerInstallationError.invalid("The new registration has no valid service setup plan.") }
        if let existing = candidate.serviceConfig, existing.isPlistPresent, existing.workingDirectoryURL != candidate.directoryURL { throw RunnerInstallationError.invalid("The destination service label collides with another installation.") }
        if item.action != .none { _ = try setup.applyConfiguration(for: item, backupRootURL: context.backupRootURL) }
        guard let prepared = context.discovery.inspectCandidate(at: candidate.directoryURL, canonicalRootURL: context.discoveryRootURL), let plist = prepared.serviceConfig?.plistURL else { throw RunnerInstallationError.invalid("The new service configuration could not be read.") }
        // Reapply unrelated source settings while replacing label/executable/directory with the generated destination identity.
        if original.originalPlistURL != nil, item.action != .none {
            let backup = original.backupDirectoryURL.appendingPathComponent("LaunchAgent.plist")
            let originalData = try Data(contentsOf: backup)
            if var originalDictionary = try PropertyListSerialization.propertyList(from: originalData, options: [], format: nil) as? [String: Any], let preparedDictionary = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil) as? [String: Any] {
                for key in ["Label", "ProgramArguments", "WorkingDirectory", "RunAtLoad", "KeepAlive", "ThrottleInterval"] { originalDictionary[key] = preparedDictionary[key] }
                originalDictionary.removeValue(forKey: "Program")
                try PropertyListSerialization.data(fromPropertyList: originalDictionary, format: .xml, options: 0).write(to: plist, options: .atomic)
            }
        }
        let fresh = context.discovery.inspectCandidate(at: candidate.directoryURL, canonicalRootURL: context.discoveryRootURL)
        let policyContext = RunnerManagementContext(candidate: fresh, discoveryRootURL: context.discoveryRootURL, backupRootURL: context.backupRootURL, reportProgress: context.reportProgress, discovery: context.discovery, launchdReader: context.launchdReader, logReader: context.logReader, lifecycle: context.lifecycle)
        return await RunnerSupervisionEditor.apply(settings, context: policyContext)
    }

    private static func directoryIdentity(_ directory: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory, let device = attributes[.systemNumber] as? NSNumber, let inode = attributes[.systemFileNumber] as? NSNumber else { throw RunnerInstallationError.invalid("The retained installation directory cannot be identified safely.") }
        return "\(device):\(inode)"
    }

    private static func recoveryCandidate(_ receipt: RegistrationTransitionReceipt, directory: URL, context: RunnerManagementContext) throws -> DiscoveredRunnerCandidate {
        if let identity = receipt.directoryIdentity, try directoryIdentity(directory) != identity { throw RunnerInstallationError.invalid("The installation directory was replaced. Retained resources require manual recovery.") }
        guard let candidate = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL) else { throw RunnerInstallationError.invalid("The retained installation is unavailable.") }
        let logs = context.logReader.readSnapshot(for: candidate)
        guard !logs.hasPendingJob, logs.currentJob == nil, !(logs.isManualSession && !logs.sessionExited), logs.logAccessError == nil else { throw RunnerInstallationError.invalid("A current job or manual listener prevents automatic recovery.") }
        let names = Set([receipt.originalServiceName, candidate.serviceConfig?.serviceName].compactMap { $0 })
        for name in names {
            let status = context.launchdReader.readStatus(for: name)
            guard status.querySucceeded, !status.isLoaded, !status.isRunning else { throw RunnerInstallationError.invalid("A current or unknown LaunchAgent prevents automatic recovery. Stop and inspect it before retrying.") }
        }
        return candidate
    }

    private static func restoreOriginalService(_ receipt: RegistrationTransitionReceipt, context: RunnerManagementContext) async throws {
        guard let plist = receipt.originalPlistURL, let directory = context.candidate?.directoryURL else { return }
        let data = try Data(contentsOf: receipt.backupDirectoryURL.appendingPathComponent("LaunchAgent.plist"))
        let referenceData = try Data(contentsOf: receipt.backupDirectoryURL.appendingPathComponent(".service"))
        // Read-only eligibility inspection precedes every restoration write. A replacement
        // service belongs to the external actor and must never be overwritten or started.
        let candidate = try recoveryCandidate(receipt, directory: directory, context: context)
        guard candidate.registration?.agentId == receipt.sourceRegistrationID, candidate.registration.map(receipt.sourceMatches) == true else { throw RunnerInstallationError.invalid("The source registration changed before recovery.") }
        for (url, expected) in [(plist, data), (directory.appendingPathComponent(".service"), referenceData)] {
            if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true, try Data(contentsOf: url) == expected else { throw RunnerInstallationError.invalid("A service file was replaced or edited. Retain it and inspect the saved backup before manual recovery.") }
            }
        }
        try data.write(to: plist, options: .atomic)
        try referenceData.write(to: directory.appendingPathComponent(".service"), options: .atomic)
        if receipt.originalPolicy.shouldBeRunning, let controller = context.launchdReader as? any LaunchdServiceControlling {
            guard let restored = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), let serviceName = receipt.originalServiceName else { throw RunnerInstallationError.invalid("The restored source service could not be rediscovered.") }
            let attempt = context.lifecycle.captureAttempt(for: restored, service: context.launchdReader.readStatus(for: serviceName))
            let activation = try await context.lifecycle.activate(candidate: restored, attempt: attempt) {
                try controller.bootstrap(plistURL: plist)
                if !receipt.originalPolicy.runAtLoad && !receipt.originalPolicy.keepAlive { try controller.kickstart(serviceName: serviceName, replacingRunningProcess: false) }
            }
            guard activation == .recovered else { throw RunnerInstallationError.invalid(activation.message) }
        }
    }

    private static func clearReceipts(directory: URL, expected: RegistrationTransitionReceipt) throws {
        if let identity = expected.directoryIdentity, try directoryIdentity(directory) != identity { throw RunnerInstallationError.invalid("The installation directory changed before recovery-plan cleanup. Retained resources require review.") }
        if let current = try RegistrationTransitionReceipt.load(at: directory) {
            guard current.backupDirectoryURL == expected.backupDirectoryURL, current.source == expected.source, current.destination == expected.destination else { throw RunnerInstallationError.invalid("The retained recovery plan was replaced. Inspect it before cleanup.") }
        }
        for name in [RegistrationTransitionReceipt.filename, RunnerInstallationReceipt.filename] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}

private struct RegistrationTransitionReceipt: Codable {
    struct Policy: Codable {
        let runAtLoad: Bool
        let keepAlive: Bool
        let throttleInterval: Int
        let shouldBeRunning: Bool
        init(runAtLoad: Bool, keepAlive: Bool, throttleInterval: Int, shouldBeRunning: Bool) {
            self.runAtLoad = runAtLoad; self.keepAlive = keepAlive; self.throttleInterval = throttleInterval; self.shouldBeRunning = shouldBeRunning
        }
        init(settings: RunnerSupervisionSettings) { self.init(runAtLoad: settings.runAtLoad, keepAlive: settings.keepAlive, throttleInterval: settings.throttleInterval, shouldBeRunning: settings.shouldBeRunning) }
        var settings: RunnerSupervisionSettings { .init(runAtLoad: runAtLoad, keepAlive: keepAlive, throttleInterval: throttleInterval, shouldBeRunning: shouldBeRunning) }
    }
    let source: RunnerRegistrationConfiguration
    let destination: RunnerRegistrationConfiguration
    var sourceRegistrationID: Int
    let backupDirectoryURL: URL
    let originalPlistURL: URL?
    let originalServiceName: String?
    let originalPolicy: Policy
    let directoryIdentity: String?
    let reviewedPolicy: Policy?
    static let filename = ".runner-monitor-registration-transition.json"
    func save(at directory: URL) throws { try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.filename), options: .atomic) }
    static func load(at directory: URL) throws -> Self? {
        let url = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw RunnerInstallationError.invalid("The retained registration transition receipt is invalid.") }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func matches(_ request: RunnerRegistrationTransitionRequest) -> Bool { source.account.id == request.sourceAccount.id && destination == request.destination && (reviewedPolicy == nil || reviewedPolicy?.settings == request.supervision) }
    func sourceMatches(_ registration: RunnerRegistration) -> Bool { registration.agentName == source.name && GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl)?.id == source.target.id && registration.workFolder == source.workDirectory }
    func destinationMatches(_ registration: RunnerRegistration) -> Bool { registration.agentName == destination.name && GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl)?.id == destination.target.id && registration.workFolder == destination.workDirectory }
}
