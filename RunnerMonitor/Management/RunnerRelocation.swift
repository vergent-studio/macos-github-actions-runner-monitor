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
            if service.isLoaded {
                try controller.bootout(serviceName: config.serviceName)
                unloaded = true
            }
            // moveItem refuses an existing destination. A destination created after validation is retained.
            try FileManager.default.moveItem(at: source, to: destination)
            moved = true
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
                    if let originalPlist { try originalPlist.write(to: plist, options: .atomic) }
                    for (name, data) in originals { try data.write(to: destination.appendingPathComponent(name), options: .atomic) }
                    guard !FileManager.default.fileExists(atPath: source.path) else { throw Self.error("The original path is occupied. Restore the relocation backup manually.") }
                    try FileManager.default.moveItem(at: destination, to: source)
                    moved = false
                    completed.append("Restored the original installation and configuration")
                }
                if unloaded && originallyRunning { try controller.bootstrap(plistURL: plist) }
                return .init(outcome: .failed, message: failure, completedSteps: completed,
                             recoveryInstructions: "The runner remains at its original location. Review the destination and current service state before retrying.")
            } catch {
                return .init(outcome: .failed, message: failure, completedSteps: completed,
                             recoveryInstructions: "Recovery could not complete. Inspect \(source.path), \(destination.path), and the relocation backup before retrying. \(SecretRedactor.redact(error.localizedDescription))",
                             resultingRunnerID: moved ? destination.path : nil)
            }
        }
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
