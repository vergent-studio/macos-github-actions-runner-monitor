import Foundation

/// Outcome shown alongside the runner that was targeted by a maintenance action.
public enum RunnerServiceActionResult: Sendable, Equatable {
    case recovered
    case needsSetup(String)
    case skipped(String)
    case failed(String)
    case timedOut(String)

    public var message: String {
        switch self {
        case .recovered:
            return "Recovered. Listener is ready."
        case .needsSetup(let reason):
            return "Setup required. \(reason)"
        case .skipped(let reason):
            return "Skipped. \(reason)"
        case .failed(let reason):
            return "Failed. \(reason)"
        case .timedOut(let reason):
            return "Timed out. \(reason)"
        }
    }

    public var requiresSetup: Bool {
        if case .needsSetup = self { return true }
        return false
    }
}

/// Acts on the runner's current launchd state and verifies the new listener session.
struct RunnerServiceLifecycle: Sendable {
    let discovery: RunnerDiscovery
    let launchdReader: any LaunchdStatusReading
    let logReader: RunnerLogReader
    let readinessTimeout: Duration

    func restart(candidate: DiscoveredRunnerCandidate) async -> RunnerServiceActionResult {
        guard candidate.registration != nil, candidate.configurationErrors.isEmpty,
              candidate.hasValidBinaries, candidate.hasCredentials else {
            return .needsSetup(candidate.configurationErrors.first ?? "The runner installation is incomplete.")
        }
        guard let config = candidate.serviceConfig,
              let plist = validatedPlist(for: candidate, config: config) else {
            return .needsSetup("Install or repair this runner's LaunchAgent in Settings.")
        }
        guard let controller = launchdReader as? any LaunchdServiceControlling else {
            return .failed("LaunchAgent controls are unavailable.")
        }

        do {
            if try controller.isDisabled(serviceName: config.serviceName) {
                return .needsSetup("Enable this runner's LaunchAgent in Settings.")
            }

            let service = launchdReader.readStatus(for: config.serviceName)
            guard service.querySucceeded else {
                return .skipped("Unable to determine the LaunchAgent state. \(service.errorMessage ?? "")")
            }
            guard service.isLoaded else {
                return .needsSetup("Load this runner's LaunchAgent through supervision setup in Settings.")
            }
            if let loadedPlistPath = service.plistPath,
               URL(fileURLWithPath: loadedPlistPath).standardizedFileURL.resolvingSymlinksInPath() != plist {
                return .needsSetup("The loaded LaunchAgent differs from this runner's configuration.")
            }

            let attempt = captureAttempt(for: candidate, service: service)
            if let refusal = refusalToInterrupt(service: service, logs: attempt.previousLogs) {
                return refusal
            }
            return try await activate(candidate: candidate, attempt: attempt) {
                try controller.kickstart(serviceName: config.serviceName, replacingRunningProcess: service.isRunning)
            }
        } catch {
            return .failed("Could not start the LaunchAgent. \(SecretRedactor.redact(error.localizedDescription))")
        }
    }

    func validatedPlist(for candidate: DiscoveredRunnerCandidate, config: RunnerServiceConfig) -> URL? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        guard config.isInstalled, config.validationIssues.isEmpty,
              config.serviceName.hasPrefix("actions.runner."),
              config.serviceName.unicodeScalars.allSatisfy(allowed.contains),
              let configuredPlist = config.plistURL,
              config.workingDirectoryURL?.path == candidate.directoryURL.path,
              let executable = config.programArguments.first else {
            return nil
        }

        let plist = configuredPlist.standardizedFileURL.resolvingSymlinksInPath()
        let launchAgents = discovery.launchAgentsDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let runnerScript = candidate.directoryURL.appendingPathComponent("runsvc.sh")
        guard plist.deletingLastPathComponent().path == launchAgents.path,
              plist.lastPathComponent == "\(config.serviceName).plist",
              URL(fileURLWithPath: executable).standardizedFileURL.resolvingSymlinksInPath().path == runnerScript.path,
              runnerScript.resolvingSymlinksInPath().path == runnerScript.path else {
            return nil
        }
        return plist
    }

    /// Returns a reason when loaded activity cannot be established safely just before a mutation.
    func refusalToInterrupt(service: LaunchdServiceSnapshot, logs: RunnerLogSnapshot) -> RunnerServiceActionResult? {
        guard service.querySucceeded else {
            return .skipped("Unable to determine the LaunchAgent state. \(service.errorMessage ?? "")")
        }
        guard service.isRunning else { return nil }

        guard let processStart = service.processStartedAt,
              let sessionStart = logs.sessionStartedAt,
              Self.logTime(sessionStart, isAtOrAfter: processStart),
              logs.logAccessError == nil,
              !logs.sessionExited,
              !logs.isServiceRetryingInStdout,
              !logs.isServiceFatalFailureInStdout else {
            return .skipped("Unable to determine whether the current listener is running a job.")
        }
        if logs.currentJob != nil {
            return .skipped("Runner is executing a CI job.")
        }
        guard logs.isReady else {
            return .skipped("Unable to determine whether the current listener is running a job.")
        }
        return nil
    }

    struct Attempt: Sendable {
        let previousService: LaunchdServiceSnapshot
        let previousLogs: RunnerLogSnapshot
        fileprivate let previousOutput: [URL: LogPosition]
    }

    func captureAttempt(for candidate: DiscoveredRunnerCandidate, service: LaunchdServiceSnapshot) -> Attempt {
        let output = [candidate.serviceConfig?.standardOutURL, candidate.serviceConfig?.standardErrorURL]
            .compactMap { $0 }
        var positions: [URL: LogPosition] = [:]
        for url in output {
            positions[url] = Self.logPosition(url)
        }
        return Attempt(
            previousService: service,
            previousLogs: logReader.readSnapshot(for: candidate),
            previousOutput: positions
        )
    }

    func activate(
        candidate: DiscoveredRunnerCandidate,
        attempt: Attempt,
        launch: () throws -> Void
    ) async throws -> RunnerServiceActionResult {
        let startedAt = Date()
        try launch()
        return await waitForReadiness(candidate: candidate, attempt: attempt, startedAt: startedAt)
    }

    private func waitForReadiness(
        candidate original: DiscoveredRunnerCandidate, attempt: Attempt, startedAt: Date
    ) async -> RunnerServiceActionResult {
        guard let config = original.serviceConfig else {
            return .needsSetup("The runner's LaunchAgent configuration is missing.")
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: readinessTimeout)
        var timeoutMessage = "Check the runner's diagnostics and GitHub connection, then try again."
        repeat {
            let service = launchdReader.readStatus(for: config.serviceName)
            let candidate = discovery.inspectCandidate(
                at: original.directoryURL, canonicalRootURL: original.directoryURL.deletingLastPathComponent()
            ) ?? original
            let logs = logReader.readSnapshot(for: candidate)
            let newSession = logs.sessionLogURL != attempt.previousLogs.sessionLogURL ||
                logs.sessionStartedAt != attempt.previousLogs.sessionStartedAt
            let currentSession = newSession && logs.sessionStartedAt.map {
                Self.logTime($0, isAtOrAfter: startedAt)
            } == true
            let currentOutputFailure = outputFailure(for: config, since: attempt.previousOutput)

            if currentSession, let rejectedAt = logs.registrationRejectedAt,
               Self.logTime(rejectedAt, isAtOrAfter: startedAt) {
                return .failed("GitHub rejected the runner registration. Reconfigure this runner with GitHub.")
            }
            if let currentOutputFailure {
                return .failed("The listener failed to start. \(currentOutputFailure)")
            }
            if currentSession && logs.sessionExited && !service.isRunning {
                let reason = logs.lastErrorMessage ?? "The listener exited before it became ready."
                return .failed(reason)
            }
            if service.querySucceeded, service.isLoaded, !service.isRunning,
               let runs = service.runsCount, let previousRuns = attempt.previousService.runsCount, runs > previousRuns,
               let exit = service.lastExitStatus, exit != 0 {
                return .failed("The LaunchAgent exited with status \(exit). Check the runner diagnostics.")
            }

            let replacementPID = service.pid.flatMap { $0 > 0 && $0 != attempt.previousService.pid ? $0 : nil }
            let sessionMatchesProcess = service.processStartedAt.map { processStartedAt in
                logs.sessionStartedAt.map { Self.logTime($0, isAtOrAfter: processStartedAt) } == true
            } ?? true
            let readyAt = logs.readyAt ?? logs.currentJob?.startedAt
            if service.querySucceeded, service.isLoaded, let replacementPID,
               currentSession, sessionMatchesProcess, logs.logAccessError == nil,
               logs.isReady, !logs.sessionExited, let readyAt, Self.logTime(readyAt, isAtOrAfter: startedAt) {
                let confirmation = launchdReader.readStatus(for: config.serviceName)
                if confirmation.querySucceeded, confirmation.isLoaded, confirmation.pid == replacementPID,
                   confirmation.processStartedAt == service.processStartedAt {
                    return .recovered
                }
            }

            if let failure = logs.lastErrorMessage, currentSession {
                timeoutMessage = "The listener never became ready. Latest diagnostic: \(failure)"
            } else if !service.querySucceeded {
                timeoutMessage = "Could not verify LaunchAgent status. \(service.errorMessage ?? "")"
            } else if replacementPID != nil {
                timeoutMessage = "The replacement service did not report a ready listener. Check the runner diagnostics."
            }

            if clock.now >= deadline { break }
            do {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(250))))
            } catch {
                return .failed("Readiness verification was interrupted.")
            }
        } while true
        return .timedOut(timeoutMessage)
    }

    fileprivate struct LogPosition: Sendable {
        let inode: UInt64
        let size: UInt64
    }

    private static func logPosition(_ url: URL) -> LogPosition? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber else { return nil }
        return LogPosition(inode: inode.uint64Value, size: size.uint64Value)
    }

    private func outputFailure(for config: RunnerServiceConfig, since baseline: [URL: LogPosition]) -> String? {
        if let url = config.standardOutURL,
           let output = Self.newOutput(at: url, since: baseline[url]),
           case let parsed = RunnerLogReader.parseServiceStdout(output), parsed.isFatalFailure {
            return parsed.failureMessage
        }
        if let url = config.standardErrorURL,
           let output = Self.newOutput(at: url, since: baseline[url]),
           let fatalLine = output.components(separatedBy: .newlines).last(where: {
               $0.contains("Stopping the runner after") || $0.contains("Session Conflict error, stop the service")
           }) {
            return SecretRedactor.redact(fatalLine)
        }
        return nil
    }

    private static func newOutput(at url: URL, since previous: LogPosition?) -> String? {
        guard let current = logPosition(url) else { return nil }
        let limit: UInt64 = 128 * 1024
        let oldSize = previous.flatMap { $0.inode == current.inode && $0.size <= current.size ? $0.size : nil } ?? 0
        let start = max(oldSize, current.size > limit ? current.size - limit : 0)
        guard start < current.size, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: start)
            let data = try handle.read(upToCount: Int(current.size - start)) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }

    /// Runner diagnostics carry UTC timestamps rounded down to whole seconds.
    private static func logTime(_ logTime: Date, isAtOrAfter event: Date) -> Bool {
        logTime.timeIntervalSince1970 >= floor(event.timeIntervalSince1970)
    }
}
