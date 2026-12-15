import Foundation

/// The resources explicitly selected in the removal review. File deletion is opt-in.
public struct RunnerRemovalRequest: Sendable, Equatable {
    public let account: GitHubAccount?
    public let removeRegistration: Bool
    public let uninstallService: Bool
    public let deleteInstallation: Bool
    public let deleteWorkFiles: Bool
    public let retainedWorkDestination: URL?

    public init(
        account: GitHubAccount? = nil,
        removeRegistration: Bool = false,
        uninstallService: Bool = true,
        deleteInstallation: Bool = false,
        deleteWorkFiles: Bool = false,
        retainedWorkDestination: URL? = nil
    ) {
        self.account = account
        self.removeRegistration = removeRegistration
        self.uninstallService = uninstallService
        self.deleteInstallation = deleteInstallation
        self.deleteWorkFiles = deleteWorkFiles
        self.retainedWorkDestination = retainedWorkDestination
    }
}

extension AppState {
    @discardableResult
    public func submitRunnerRemoval(
        for runnerID: String, request: RunnerRemovalRequest, deferUntilIdle: Bool = false
    ) -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath)
        let plan = RunnerManagementPlan(title: "Remove runner resources", runner: runner, discoveryRootURL: root)
        let provider = github.provider
        return submitManagementOperation(plan, deferUntilIdle: deferUntilIdle) { context in
            await RunnerRemoval.apply(request, context: context, provider: provider)
        }
    }
}

struct RunnerRemoval {
    static func apply(
        _ request: RunnerRemovalRequest, context: RunnerManagementContext, provider: any GitHubManaging
    ) async -> RunnerManagementResult {
        guard let candidate = context.candidate else {
            return .init(outcome: .skipped, message: "The runner installation is no longer present.")
        }
        let manager = FileManager.default
        let directory = candidate.directoryURL.standardizedFileURL
        var completed: [String] = []
        var clearedRegistration = false
        do {
            let originalInode = try manager.attributesOfItem(atPath: directory.path)[.systemFileNumber] as? NSNumber
            guard request.removeRegistration || request.uninstallService || request.deleteInstallation || request.deleteWorkFiles else {
                return .init(outcome: .succeeded, message: "No resources selected for removal.")
            }
            let root = context.discoveryRootURL.standardizedFileURL.resolvingSymlinksInPath()
            guard directory.resolvingSymlinksInPath() == directory,
                  directory.deletingLastPathComponent() == root,
                  directory.lastPathComponent.hasPrefix(context.discovery.directoryPrefix) else {
                throw RemovalError("The installation path changed or lies outside the discovery root. Review removal again.")
            }
            let work = workDirectory(for: candidate)
            if (request.deleteInstallation || request.deleteWorkFiles || request.removeRegistration),
               candidate.serviceConfig?.isServiceFilePresent == true, !request.uninstallService {
                throw RemovalError("Select local service removal before deregistering this installed runner or deleting its files.")
            }
            if request.deleteInstallation, candidate.registration != nil, !request.removeRegistration {
                throw RemovalError("Select GitHub registration removal before deleting this registered installation.")
            }
            if request.deleteWorkFiles, let work {
                try validateWork(work, installation: directory, context: context)
            }
            if request.deleteInstallation, !request.deleteWorkFiles, let work,
               work == directory || isInside(directory, work) {
                throw RemovalError("The work directory contains the installation. Review the data choices before deleting it.")
            }
            let preservedWork = request.deleteInstallation && !request.deleteWorkFiles && work.map { isInside($0, directory) } == true
            if preservedWork, let work, manager.fileExists(atPath: work.path) {
                guard let destination = request.retainedWorkDestination else {
                    throw RemovalError("Choose and review a retention destination for work files before deleting the installation.")
                }
                try validateRetention(destination, context: context)
                try validateWork(work, installation: directory, context: context)
            }

            var remote: GitHubRemoteRunner?
            var registrationTarget: GitHubRunnerTarget?
            if request.removeRegistration, let registration = candidate.registration {
                guard let account = request.account,
                      let target = GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl),
                      target.host == account.host else {
                    throw RemovalError("Select an authorized GitHub account for this runner’s current registration target.")
                }
                await context.reportProgress("Checking GitHub registration and permissions…")
                remote = try await provider.runner(id: registration.agentId, target: target, account: account)
                guard remote?.busy != true else {
                    return .init(outcome: .skipped, message: "GitHub reports an active job. Review removal after it finishes.")
                }
                registrationTarget = target
            }

            await context.reportProgress("Rechecking activity before local service removal…")
            let service = candidate.serviceConfig.map { context.launchdReader.readStatus(for: $0.serviceName) }
            if let service {
                let logs = context.logReader.readSnapshot(for: candidate)
                if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: logs) {
                    return .init(outcome: .skipped, message: refusal.message)
                }
                if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) {
                    return .init(outcome: .skipped, message: refusal.message)
                }
            }
            if request.uninstallService, let config = candidate.serviceConfig {
                guard let plistURL = config.plistURL,
                      let safePlist = RunnerServiceLifecycle.validatedTarget(plistURL, serviceName: config.serviceName, in: context.discovery.launchAgentsDirectoryURL) else {
                    throw RemovalError("The LaunchAgent reference is invalid. Repair it before removal.")
                }
                if config.isPlistPresent, context.lifecycle.validatedPlist(for: candidate, config: config) == nil {
                    throw RemovalError("The LaunchAgent does not match this runner’s executable and directory. Repair it before removal.")
                }
                if let service, RunnerServiceLifecycle.loadedProgramDiffers(service, from: directory) {
                    throw RemovalError("The loaded LaunchAgent points to another installation. Inspect it before removal.")
                }
                let expectedPlist = config.isPlistPresent ? try Data(contentsOf: safePlist) : nil
                let reference = directory.appendingPathComponent(".service")
                let expectedReference = config.isServiceFilePresent ? try Data(contentsOf: reference) : nil
                if service?.isLoaded == true {
                    guard let controller = context.launchdReader as? any LaunchdServiceControlling else {
                        throw RemovalError("LaunchAgent controls are unavailable.")
                    }
                    try controller.bootout(serviceName: config.serviceName)
                }
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(3))
                while true {
                    try Task.checkCancellation()
                    let stopped = context.launchdReader.readStatus(for: config.serviceName)
                    guard stopped.querySucceeded else { throw RemovalError("Service state became unknown while waiting for unload. Resources were retained.") }
                    if !stopped.isLoaded {
                        guard !stopped.isRunning else { throw RemovalError("The service reported contradictory live state during unload.") }
                        break
                    }
                    guard let service, service.isLoaded,
                          stopped.runsCount == service.runsCount, stopped.plistPath == service.plistPath,
                          stopped.programPath == service.programPath, stopped.workingDirectoryPath == service.workingDirectoryPath,
                          (!stopped.isRunning && stopped.pid == nil || service.isRunning && stopped.pid == service.pid && stopped.processStartedAt == service.processStartedAt) else {
                        throw RemovalError("The service changed while unloading. Inspect the replacement before retrying removal.")
                    }
                    let logs = context.logReader.readSnapshot(for: candidate)
                    guard !logs.hasPendingJob, logs.currentJob == nil, !(logs.isManualSession && !logs.sessionExited) else { throw RemovalError("New job or manual activity appeared while unloading. Resources were retained.") }
                    guard clock.now < deadline else { throw RemovalError("The service did not finish unloading within three seconds. Inspect it before retrying removal.") }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try verifyInstallation(directory, inode: originalInode, registration: candidate.registration)
                guard let current = context.discovery.inspectCandidate(at: directory, canonicalRootURL: root), current.serviceConfig == candidate.serviceConfig,
                      (expectedPlist == nil || (try? Data(contentsOf: safePlist)) == expectedPlist),
                      (expectedReference == nil || (try? Data(contentsOf: reference)) == expectedReference) else {
                    throw RemovalError("The service files changed during unload. Resources were retained.")
                }
                let currentLogs = context.logReader.readSnapshot(for: current)
                guard !currentLogs.hasPendingJob, currentLogs.currentJob == nil, !(currentLogs.isManualSession && !currentLogs.sessionExited) else { throw RemovalError("Activity changed during unload. Resources were retained.") }
                let stopped = context.launchdReader.readStatus(for: config.serviceName)
                guard stopped.querySucceeded, !stopped.isLoaded, !stopped.isRunning else { throw RemovalError("Service state changed before file removal. Resources were retained.") }
                let backup = context.backupRootURL.appendingPathComponent("Removal-\(UUID())")
                try manager.createDirectory(at: backup, withIntermediateDirectories: true)
                for source in [safePlist, directory.appendingPathComponent(".service")] where manager.fileExists(atPath: source.path) {
                    try manager.copyItem(at: source, to: backup.appendingPathComponent(source.lastPathComponent))
                }
                try removeIfPresent(safePlist)
                try removeIfPresent(directory.appendingPathComponent(".service"))
                completed.append("Uninstalled the local LaunchAgent; backup · \(backup.path)")
            }

            if request.removeRegistration, let registration = candidate.registration,
               let target = registrationTarget, let account = request.account {
                await context.reportProgress("Removing the selected GitHub registration…")
                if remote != nil {
                    // Permission and busy evidence may change while launchd is being unloaded.
                    let current = try await provider.runner(id: registration.agentId, target: target, account: account)
                    guard current?.busy != true else { throw RemovalError("A job appeared on GitHub before deregistration. The stopped local service is retained for recovery.") }
                    if current != nil { try await provider.removeRunner(registration.agentId, target: target, account: account) }
                }
                guard try await provider.runner(id: registration.agentId, target: target, account: account) == nil else {
                    throw RemovalError("GitHub still reports the registration. Local registration files were retained.")
                }
                completed.append("Verified GitHub registration removal")
                try verifyInstallation(directory, inode: originalInode, registration: candidate.registration)
                // Clear the same local registration and credential state removed by the official unconfigure flow.
                for name in [".runner", ".credentials", ".credentials_rsaparams", ".credentials_migrated"] {
                    let path = directory.appendingPathComponent(name)
                    guard path.resolvingSymlinksInPath().deletingLastPathComponent() == directory else {
                        throw RemovalError("A registration file points outside the installation. Inspect the remaining local files.")
                    }
                    try removeIfPresent(path)
                }
                clearedRegistration = true
                completed.append("Cleared the removed local registration and credentials")
            }

            await context.reportProgress("Applying the reviewed file choices…")
            try verifyInstallation(directory, inode: originalInode, registration: clearedRegistration ? nil : candidate.registration)
            if request.deleteInstallation || request.deleteWorkFiles {
                if let fresh = context.discovery.inspectCandidate(at: directory, canonicalRootURL: root) {
                    let logs = context.logReader.readSnapshot(for: fresh)
                    if logs.hasPendingJob || logs.currentJob != nil || (logs.isManualSession && !logs.sessionExited) {
                        throw RemovalError("Runner activity changed during removal. File deletion was stopped.")
                    }
                    if let freshConfig = fresh.serviceConfig {
                        let live = context.launchdReader.readStatus(for: freshConfig.serviceName)
                        guard live.querySucceeded, !live.isRunning, !live.isLoaded else {
                            throw RemovalError("The local service changed during removal. File deletion was stopped.")
                        }
                    }
                }
            }
            if request.deleteWorkFiles, let work, manager.fileExists(atPath: work.path) {
                try validateWork(work, installation: directory, context: context)
                try manager.removeItem(at: work)
                completed.append("Deleted reviewed work files · \(work.path)")
            } else if preservedWork, let work, manager.fileExists(atPath: work.path), let destination = request.retainedWorkDestination {
                try validateRetention(destination, context: context)
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: work, to: destination)
                completed.append("Retained work files · \(destination.path)")
            }
            if request.deleteInstallation {
                try manager.removeItem(at: directory)
                completed.append("Deleted the reviewed installation · \(directory.path)")
            }
            return .init(outcome: .succeeded, message: "Selected runner resources removed. Unselected files are retained.", completedSteps: completed)
        } catch {
            return .init(outcome: .failed, message: error.localizedDescription, completedSteps: completed,
                         recoveryInstructions: "Review the completed steps and remaining local and GitHub resources, refresh runner status, then retry the remaining choices. Deregistered runners require a new registration before starting again.")
        }
    }

    static func workDirectory(for candidate: DiscoveredRunnerCandidate) -> URL? {
        let value = candidate.registration?.workFolder ?? "_work"
        guard !value.isEmpty else { return nil }
        return (value.hasPrefix("/") ? URL(fileURLWithPath: value) : candidate.directoryURL.appendingPathComponent(value))
            .standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func isInside(_ path: URL, _ directory: URL) -> Bool {
        path.path.hasPrefix(directory.path + "/")
    }

    private static func validateWork(_ work: URL, installation: URL, context: RunnerManagementContext) throws {
        guard isInside(work, installation), work != installation else {
            throw RemovalError("Work-file deletion or retention requires an exclusive directory inside this installation. External work files are retained.")
        }
        let others = context.discovery.discoverRunners(in: context.discoveryRootURL).filter { $0.id != installation.path }
        guard !others.contains(where: { other in
            guard let otherWork = workDirectory(for: other) else { return false }
            return otherWork == work || isInside(work, otherWork) || isInside(otherWork, work)
        }) else { throw RemovalError("Another runner shares these work files. Keep them and resolve the shared directory before deletion.") }
    }

    private static func validateRetention(_ destination: URL, context: RunnerManagementContext) throws {
        let expectedParent = context.discoveryRootURL.resolvingSymlinksInPath().appendingPathComponent(".runner-monitor-retained-work")
        guard destination.resolvingSymlinksInPath().deletingLastPathComponent().path == expectedParent.path,
              (try? FileManager.default.attributesOfItem(atPath: destination.path)) == nil else {
            throw RemovalError("The work-file retention destination changed or already exists. Review a new destination.")
        }
    }

    private static func verifyInstallation(_ directory: URL, inode: NSNumber?, registration: RunnerRegistration?) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard directory.resolvingSymlinksInPath() == directory,
              attributes[.systemFileNumber] as? NSNumber == inode else {
            throw RemovalError("The installation directory was replaced during removal. Inspect remaining resources.")
        }
        let registrationURL = directory.appendingPathComponent(".runner")
        let current = try? JSONDecoder().decode(RunnerRegistration.self, from: Data(contentsOf: registrationURL))
        guard current == registration else {
            throw RemovalError("The runner registration changed during removal. Local file deletion was stopped.")
        }
    }

    private static func removeIfPresent(_ path: URL) throws {
        if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey])) != nil {
            try FileManager.default.removeItem(at: path)
        }
    }
}

private struct RemovalError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
