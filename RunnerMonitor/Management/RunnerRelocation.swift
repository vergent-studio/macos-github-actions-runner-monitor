import Foundation

struct RunnerRelocation {
    static func destination(_ url: URL, for candidate: DiscoveredRunnerCandidate, root: URL, prefix: String) throws -> URL {
        let source = candidate.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let requested = url.standardizedFileURL
        let canonical = requested.resolvingSymlinksInPath()
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        guard requested.path == canonical.path, canonical.deletingLastPathComponent().path == canonicalRoot.path,
              canonical.lastPathComponent.hasPrefix(prefix), canonical.path != source.path else {
            throw error("Choose a different runner directory directly inside the discovery root. The destination must use the runner directory prefix and cannot be a symlink.")
        }
        guard !FileManager.default.fileExists(atPath: canonical.path) else {
            throw error("The destination already exists. Choose an empty destination name.")
        }
        return canonical
    }

    static func move(to destinationURL: URL, context: RunnerManagementContext) async -> RunnerManagementResult {
        guard let candidate = context.candidate, candidate.configurationErrors.isEmpty,
              let config = candidate.serviceConfig,
              let plist = context.lifecycle.validatedPlist(for: candidate, config: config),
              let controller = context.launchdReader as? any LaunchdServiceControlling else {
            return .init(outcome: .failed, message: "Repair this runner’s installation and LaunchAgent before relocating it.")
        }
        let source = candidate.directoryURL
        var completed: [String] = []
        var moved = false
        var unloaded = false
        var originallyRunning = false
        var originalPlist: Data?
        var originals: [String: Data] = [:]
        var destination = destinationURL
        var movedIdentity: UInt64?
        var writtenFiles: [String: Data] = [:]
        var writtenPlist: Data?
        do {
            destination = try Self.destination(destinationURL, for: candidate, root: context.discoveryRootURL, prefix: context.discovery.directoryPrefix)
            let service = context.launchdReader.readStatus(for: config.serviceName)
            originallyRunning = service.isRunning
            guard service.querySucceeded,
                  !RunnerServiceLifecycle.loadedProgramDiffers(service, from: source),
                  service.plistPath.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() == plist }) != false else {
                return .init(outcome: .skipped, message: "The loaded LaunchAgent does not match the reviewed runner configuration.")
            }
            let attempt = context.lifecycle.captureAttempt(for: candidate, service: service)
            if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: attempt.previousLogs) {
                return .init(outcome: .skipped, message: refusal.message)
            }
            await context.reportProgress("Backing up relocation configuration…")
            let data = try Data(contentsOf: plist)
            originalPlist = data
            guard var policy = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                throw error("The LaunchAgent configuration could not be read.")
            }
            for name in [".runner", ".service", ".path"] {
                let file = source.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path) {
                    guard file.resolvingSymlinksInPath().path == file.path,
                          (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                        throw error("The relocation configuration contains an unsafe file reference.")
                    }
                    originals[name] = try Data(contentsOf: file)
                }
            }
            let backup = context.backupRootURL.appendingPathComponent(config.serviceName).appendingPathComponent("relocation-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try data.write(to: backup.appendingPathComponent(plist.lastPathComponent), options: .atomic)
            for (name, contents) in originals { try contents.write(to: backup.appendingPathComponent(name), options: .atomic) }
            completed.append("Backed up runner and LaunchAgent configuration")
            policy["WorkingDirectory"] = destination.path
            if let program = policy["Program"] as? String { policy["Program"] = rebased(program, source: source, destination: destination) }
            if let args = policy["ProgramArguments"] as? [String] { policy["ProgramArguments"] = args.map { rebased($0, source: source, destination: destination) } }
            for key in ["StandardOutPath", "StandardErrorPath"] {
                if let value = policy[key] as? String { policy[key] = rebased(value, source: source, destination: destination) }
            }
            let updatedPlist = try PropertyListSerialization.data(fromPropertyList: policy, format: .xml, options: 0)
            var updatedFiles = originals
            if let registrationData = originals[".runner"], var registration = try JSONSerialization.jsonObject(with: registrationData.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(registrationData.dropFirst(3)) : registrationData) as? [String: Any] {
                for key in ["workFolder", "WorkFolder", "monitorSocketAddress", "MonitorSocketAddress"] {
                    if let path = registration[key] as? String { registration[key] = rebased(path, source: source, destination: destination) }
                }
                updatedFiles[".runner"] = try JSONSerialization.data(withJSONObject: registration, options: [.prettyPrinted, .sortedKeys])
            }
            if let pathData = originals[".path"], let path = String(data: pathData, encoding: .utf8) {
                updatedFiles[".path"] = Data(path.split(separator: ":", omittingEmptySubsequences: false).map { rebased(String($0), source: source, destination: destination) }.joined(separator: ":").utf8)
            }
            await context.reportProgress("Moving the reviewed runner installation…")
            let freshLogs = context.logReader.readSnapshot(for: candidate)
            if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: freshLogs) {
                return .init(outcome: .skipped, message: refusal.message, completedSteps: completed)
            }
            if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) {
                return .init(outcome: .skipped, message: refusal.message, completedSteps: completed)
            }
            destination = try Self.destination(destinationURL, for: candidate, root: context.discoveryRootURL, prefix: context.discovery.directoryPrefix)
            let sourceIdentity = Self.directoryIdentity(source)
            if service.isLoaded {
                try controller.bootout(serviceName: config.serviceName)
                try await waitForUnload(service, candidate: candidate, context: context)
                unloaded = true
            }
            guard sourceIdentity != nil, Self.directoryIdentity(source) == sourceIdentity,
                  let current = context.discovery.inspectCandidate(at: source, canonicalRootURL: context.discoveryRootURL),
                  current.registration == candidate.registration, current.serviceConfig == candidate.serviceConfig,
                  try Data(contentsOf: plist) == data else { throw error("The installation or service changed during unload. Relocation was stopped.") }
            for (name, expected) in originals {
                guard try Data(contentsOf: source.appendingPathComponent(name)) == expected else { throw error("A runner configuration file changed during unload. Relocation was stopped.") }
            }
            let stoppedLogs = context.logReader.readSnapshot(for: current)
            guard !stoppedLogs.hasPendingJob, stoppedLogs.currentJob == nil, !(stoppedLogs.isManualSession && !stoppedLogs.sessionExited) else { throw error("New runner activity prevents relocating the stopped installation.") }
            destination = try Self.destination(destinationURL, for: current, root: context.discoveryRootURL, prefix: context.discovery.directoryPrefix)
            // moveItem refuses an existing destination. A destination created after validation is retained.
            try FileManager.default.moveItem(at: source, to: destination)
            moved = true
            movedIdentity = Self.directoryIdentity(destination)
            writtenFiles = updatedFiles
            writtenPlist = updatedPlist
            completed.append("Moved the installation and its contained work files")
            for (name, contents) in updatedFiles { try contents.write(to: destination.appendingPathComponent(name), options: .atomic) }
            try updatedPlist.write(to: plist, options: .atomic)
            completed.append("Updated runner paths and LaunchAgent configuration")
            guard let relocated = context.discovery.inspectCandidate(at: destination, canonicalRootURL: context.discoveryRootURL),
                  relocated.configurationErrors.isEmpty, let relocatedConfig = relocated.serviceConfig,
                  context.lifecycle.validatedPlist(for: relocated, config: relocatedConfig) != nil else {
                throw error("The relocated installation failed validation.")
            }
            if originallyRunning {
                await context.reportProgress("Checking the relocated runner’s fresh listener…")
                let result = try await context.lifecycle.activate(candidate: relocated, attempt: attempt) {
                    try controller.bootstrap(plistURL: plist)
                    if !config.runAtLoad && !config.keepAlive { try controller.kickstart(serviceName: config.serviceName, replacingRunningProcess: false) }
                }
                guard result == .recovered else {
                    return .init(outcome: .failed, message: result.message, completedSteps: completed,
                                 recoveryInstructions: "The runner is now at \(destination.path). Review its service settings and retry recovery there.", resultingRunnerID: destination.path)
                }
                completed.append("Verified a fresh listener at the relocated installation")
            } else {
                let stopped = context.launchdReader.readStatus(for: config.serviceName)
                guard stopped.querySucceeded && !stopped.isRunning else { throw error("The relocated service’s stopped state could not be verified.") }
            }
            return .init(outcome: .succeeded, message: "Runner relocated to \(destination.path).", completedSteps: completed,
                         recoveryInstructions: originallyRunning ? nil : "The runner remains stopped. Enable Run the service after applying in its supervision editor to start it with the preserved policy.", resultingRunnerID: destination.path)
        } catch {
            let failure = SecretRedactor.redact(error.localizedDescription)
            do {
                if moved {
                    // Rollback is itself a disruptive operation. Inspect without changing anything
                    // before restoring paths, and retain the destination if another owner appeared.
                    guard !FileManager.default.fileExists(atPath: source.path),
                          let movedIdentity, Self.directoryIdentity(destination) == movedIdentity else {
                        throw Self.error("The source or destination changed during relocation. The destination configuration has been retained for manual recovery.")
                    }
                    let rollbackService = context.launchdReader.readStatus(for: config.serviceName)
                    guard rollbackService.querySucceeded, !rollbackService.isRunning else {
                        throw Self.error("The destination service is running or its activity is unknown. Its installation was retained in place.")
                    }
                    guard let rollbackCandidate = context.discovery.inspectCandidate(at: destination, canonicalRootURL: context.discoveryRootURL),
                          !rollbackCandidate.escapedRootBoundary else {
                        throw Self.error("The destination installation can no longer be validated.")
                    }
                    let rollbackLogs = context.logReader.readSnapshot(for: rollbackCandidate)
                    guard rollbackLogs.currentJob == nil, !rollbackLogs.hasPendingJob,
                          !rollbackLogs.isManualSession || rollbackLogs.sessionExited else {
                        throw Self.error("The destination has active or indeterminate listener activity. Its installation was retained in place.")
                    }
                    for (name, original) in originals {
                        let file = destination.appendingPathComponent(name)
                        let current = try Data(contentsOf: file)
                        guard file.resolvingSymlinksInPath().path == file.path,
                              current == original || current == writtenFiles[name] else {
                            throw Self.error("A destination configuration file changed after relocation. Retain it for manual recovery.")
                        }
                    }
                    let currentPlist = try Data(contentsOf: plist)
                    guard currentPlist == originalPlist || currentPlist == writtenPlist else {
                        throw Self.error("The LaunchAgent configuration changed after relocation. Retain it for manual recovery.")
                    }
                    if let refusal = context.lifecycle.refusalIfServiceChanged(since: rollbackService) {
                        throw Self.error(refusal.message)
                    }
                    if rollbackService.isLoaded {
                        try controller.bootout(serviceName: config.serviceName)
                        try await waitForUnload(rollbackService, candidate: rollbackCandidate, context: context)
                    }
                    guard try Data(contentsOf: plist) == currentPlist else { throw Self.error("The LaunchAgent changed during recovery unload. Retain the destination for inspection.") }
                    for (name, original) in originals {
                        let current = try Data(contentsOf: destination.appendingPathComponent(name))
                        guard current == original || current == writtenFiles[name] else { throw Self.error("Runner configuration changed during recovery unload. Retain the destination for inspection.") }
                    }
                    guard !FileManager.default.fileExists(atPath: source.path), Self.directoryIdentity(destination) == movedIdentity else {
                        throw Self.error("The source or destination changed while checking recovery. The installation was retained in place.")
                    }
                    if let originalPlist { try originalPlist.write(to: plist, options: .atomic) }
                    for (name, data) in originals { try data.write(to: destination.appendingPathComponent(name), options: .atomic) }
                    try FileManager.default.moveItem(at: destination, to: source)
                    moved = false
                    completed.append("Restored the original installation and configuration")
                }
                if unloaded && originallyRunning {
                    let stopped = context.launchdReader.readStatus(for: config.serviceName)
                    guard stopped.querySucceeded, !stopped.isLoaded, !stopped.isRunning,
                          let originalPlist, try Data(contentsOf: plist) == originalPlist,
                          let restored = context.discovery.inspectCandidate(at: source, canonicalRootURL: context.discoveryRootURL),
                          restored.registration == candidate.registration, restored.serviceConfig == candidate.serviceConfig else { throw Self.error("The original service changed before recovery. Inspect it before restarting.") }
                    let logs = context.logReader.readSnapshot(for: restored)
                    guard !logs.hasPendingJob, logs.currentJob == nil, !(logs.isManualSession && !logs.sessionExited) else { throw Self.error("New listener activity prevents restarting the original installation.") }
                    try controller.bootstrap(plistURL: plist)
                }
                return .init(outcome: .failed, message: failure, completedSteps: completed,
                             recoveryInstructions: "The runner remains at its original location. Review the destination and current service state before retrying.")
            } catch {
                return .init(outcome: .failed, message: failure, completedSteps: completed,
                             recoveryInstructions: "Recovery could not complete. Inspect \(source.path), \(destination.path), and the relocation backup before retrying. \(SecretRedactor.redact(error.localizedDescription))",
                             resultingRunnerID: moved && Self.directoryIdentity(destination) == movedIdentity ? destination.path : nil)
            }
        }
    }

    private static func waitForUnload(_ observed: LaunchdServiceSnapshot, candidate: DiscoveredRunnerCandidate, context: RunnerManagementContext) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while true {
            try Task.checkCancellation()
            let current = context.launchdReader.readStatus(for: observed.serviceName)
            guard current.querySucceeded else { throw error("Service state became unknown while waiting for unload. Installation files were retained.") }
            if !current.isLoaded {
                guard !current.isRunning else { throw error("The service reported contradictory live state during unload.") }
                return
            }
            guard current.serviceName == observed.serviceName, current.runsCount == observed.runsCount,
                  current.plistPath == observed.plistPath, current.programPath == observed.programPath,
                  current.workingDirectoryPath == observed.workingDirectoryPath,
                  (!current.isRunning && current.pid == nil || observed.isRunning && current.pid == observed.pid && current.processStartedAt == observed.processStartedAt) else {
                throw error("The service changed while unloading. Inspect the replacement before retrying relocation.")
            }
            let logs = context.logReader.readSnapshot(for: candidate)
            guard !logs.hasPendingJob, logs.currentJob == nil, !(logs.isManualSession && !logs.sessionExited) else { throw error("New job or manual activity appeared while unloading. Installation files were retained.") }
            guard clock.now < deadline else { throw error("The service did not finish unloading within three seconds. Inspect its state before retrying relocation.") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func directoryIdentity(_ url: URL) -> UInt64? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              values[.type] as? FileAttributeType == .typeDirectory else { return nil }
        return (values[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    private static func rebased(_ path: String, source: URL, destination: URL) -> String {
        guard path.hasPrefix("/") else { return path }
        let value = URL(fileURLWithPath: path).standardizedFileURL.path
        guard value == source.path || value.hasPrefix(source.path + "/") else { return path }
        return destination.path + value.dropFirst(source.path.count)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "RunnerRelocation", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
