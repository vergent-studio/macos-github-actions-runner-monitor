import Darwin
import Foundation
import CoreFoundation

/// Parsed evidence from a runner's diagnostic and service logs.
public struct RunnerLogSnapshot: Sendable, Equatable {
    public let hasRunSessionLog: Bool
    public let sessionLogURL: URL?
    public let sessionStartedAt: Date?
    public let runnerVersion: String?
    public let isReady: Bool
    public let readyAt: Date?
    public let currentJob: RunnerJobInfo?
    public let hasPendingJob: Bool
    public let lastCompletedJob: RunnerJobInfo?
    public let sessionExited: Bool
    public let sessionExitedAt: Date?
    public let lastActivityAt: Date?
    public let lastErrorMessage: String?
    public let lastErrorAt: Date?
    public let listenerPID: Int32?
    public let isServiceRetryingInStdout: Bool
    public let isServiceFatalFailureInStdout: Bool
    public let serviceStdoutFailureMessage: String?
    public let observedStdoutRestarts: Int
    public let recentJobEvents: [RunnerJobInfo]
    public let logAccessError: String?
    public let registrationRejectedAt: Date?
    public let isManualSession: Bool

    public init(
        hasRunSessionLog: Bool = false,
        sessionLogURL: URL? = nil,
        sessionStartedAt: Date? = nil,
        runnerVersion: String? = nil,
        isReady: Bool = false,
        readyAt: Date? = nil,
        currentJob: RunnerJobInfo? = nil,
        hasPendingJob: Bool = false,
        lastCompletedJob: RunnerJobInfo? = nil,
        sessionExited: Bool = false,
        sessionExitedAt: Date? = nil,
        lastActivityAt: Date? = nil,
        lastErrorMessage: String? = nil,
        lastErrorAt: Date? = nil,
        listenerPID: Int32? = nil,
        isServiceRetryingInStdout: Bool = false,
        isServiceFatalFailureInStdout: Bool = false,
        serviceStdoutFailureMessage: String? = nil,
        observedStdoutRestarts: Int = 0,
        recentJobEvents: [RunnerJobInfo] = [],
        logAccessError: String? = nil,
        registrationRejectedAt: Date? = nil,
        isManualSession: Bool = false
    ) {
        self.hasRunSessionLog = hasRunSessionLog
        self.sessionLogURL = sessionLogURL
        self.sessionStartedAt = sessionStartedAt
        self.runnerVersion = runnerVersion
        self.isReady = isReady
        self.readyAt = readyAt
        self.currentJob = currentJob
        self.hasPendingJob = hasPendingJob
        self.lastCompletedJob = lastCompletedJob
        self.sessionExited = sessionExited
        self.sessionExitedAt = sessionExitedAt
        self.lastActivityAt = lastActivityAt
        self.lastErrorMessage = lastErrorMessage
        self.lastErrorAt = lastErrorAt
        self.listenerPID = listenerPID
        self.isServiceRetryingInStdout = isServiceRetryingInStdout
        self.isServiceFatalFailureInStdout = isServiceFatalFailureInStdout
        self.serviceStdoutFailureMessage = serviceStdoutFailureMessage
        self.observedStdoutRestarts = observedStdoutRestarts
        self.recentJobEvents = recentJobEvents
        self.logAccessError = logAccessError
        self.registrationRejectedAt = registrationRejectedAt
        self.isManualSession = isManualSession
    }
}

/// Reads and parses official GitHub runner diagnostic logs (`_diag/Runner_*.log`, `Worker_*.log`)
/// and LaunchAgent stdout/stderr logs using bounded tail reads.
/// Never modifies log files or loads entire large historical files into memory.
public final class RunnerLogReader: @unchecked Sendable {
    private struct FileCursor {
        let inode: UInt64
        let size: UInt64
        let modificationDate: Date?
        let limit: Int
        let cachedTailText: String
    }

    private let lock = NSLock()
    private var fileCursors: [String: FileCursor] = [:]
    public let maxTailBytes: Int

    public init(maxTailBytes: Int = 256 * 1024) {
        self.maxTailBytes = maxTailBytes
    }

    public func readSnapshot(for candidate: DiscoveredRunnerCandidate) -> RunnerLogSnapshot {
        let runnerLogs = candidate.diagnosticLogURLs.filter { $0.lastPathComponent.hasPrefix("Runner_") }

        var selectedLog: (url: URL, head: String, tail: String, startedAt: Date?)?
        var accessError: String?

        // An older session can flush output after its replacement starts. Use the
        // first diagnostic timestamp, with discovery order breaking ties.
        for url in runnerLogs.prefix(6) {
            let head = (try? Self.readHead(of: url, maxBytes: 8 * 1024)) ?? ""
            let startedAt = Self.firstDiagnosticTimestamp(in: head)
            if let selectedLog, (startedAt ?? .distantPast) <= (selectedLog.startedAt ?? .distantPast) {
                continue
            }
            switch readBoundedTail(of: url, maxBytes: maxTailBytes) {
            case .success(let tail):
                guard !Self.isConfigureOnlyLog(head.isEmpty ? tail : head) else { continue }
                selectedLog = (url, head, tail, startedAt ?? Self.firstDiagnosticTimestamp(in: tail))
            case .failure(let error):
                if accessError == nil {
                    accessError = "Unable to read \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
        }

        // Also inspect service stdout/stderr if configured
        var listenerPID: Int32?
        var isServiceRetrying = false
        var isServiceFatalFailure = false
        var serviceStdoutFailureMessage: String?
        var observedStdoutRestarts = 0

        if let stdoutURL = candidate.serviceConfig?.standardOutURL,
           Self.outputMayBelongToSession(stdoutURL, startedAt: selectedLog?.startedAt),
           case .success(let stdoutText) = readBoundedTail(of: stdoutURL, maxBytes: 128 * 1024) {
            let stdoutInfo = Self.parseServiceStdout(stdoutText)
            listenerPID = stdoutInfo.listenerPID
            isServiceRetrying = stdoutInfo.isRetrying
            isServiceFatalFailure = stdoutInfo.isFatalFailure
            serviceStdoutFailureMessage = stdoutInfo.failureMessage
            observedStdoutRestarts = stdoutInfo.restartCount
        }

        if let stderrURL = candidate.serviceConfig?.standardErrorURL,
           Self.outputMayBelongToSession(stderrURL, startedAt: selectedLog?.startedAt),
           case .success(let stderrText) = readBoundedTail(of: stderrURL, maxBytes: 64 * 1024) {
            let trimmed = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let lastLine = trimmed.components(separatedBy: .newlines).last {
                let redacted = SecretRedactor.redact(lastLine)
                if lastLine.localizedCaseInsensitiveContains("Stopping the runner after") ||
                    lastLine.localizedCaseInsensitiveContains("Failed:") {
                    isServiceFatalFailure = true
                    serviceStdoutFailureMessage = redacted
                } else if serviceStdoutFailureMessage == nil {
                    serviceStdoutFailureMessage = redacted
                }
            }
        }

        guard let selectedLog else {
            return RunnerLogSnapshot(
                hasRunSessionLog: false,
                listenerPID: listenerPID,
                isServiceRetryingInStdout: isServiceRetrying,
                isServiceFatalFailureInStdout: isServiceFatalFailure,
                serviceStdoutFailureMessage: serviceStdoutFailureMessage,
                observedStdoutRestarts: observedStdoutRestarts,
                logAccessError: accessError
            )
        }

        return Self.parseRunnerDiagnosticLog(
            headText: selectedLog.head,
            tailText: selectedLog.tail,
            logURL: selectedLog.url,
            listenerPID: listenerPID,
            isServiceRetryingInStdout: isServiceRetrying,
            isServiceFatalFailureInStdout: isServiceFatalFailure,
            serviceStdoutFailureMessage: serviceStdoutFailureMessage,
            observedStdoutRestarts: observedStdoutRestarts,
            logAccessError: accessError,
            workerLogURLs: candidate.diagnosticLogURLs.filter { $0.lastPathComponent.hasPrefix("Worker_") }
        )
    }

    private static func firstDiagnosticTimestamp(in text: String) -> Date? {
        for line in text.split(separator: "\n").prefix(40) {
            if let time = parseBracketedDiagnosticLine(String(line))?.timestamp { return time }
        }
        return nil
    }

    private static func outputMayBelongToSession(_ url: URL, startedAt: Date?) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
              values.isRegularFile == true else { return false }
        guard let startedAt, let modifiedAt = values.contentModificationDate else { return true }
        return modifiedAt >= startedAt
    }

    /// Reads and redacts log entries for the bounded log viewer.
    public func readLogEntries(for runner: Runner, maxEntries: Int = 300) -> [RunnerLogEntry] {
        var entries: [RunnerLogEntry] = []

        // 1. Read from up to 2 most recent Runner_*.log files and 1 Worker_*.log file
        let runnerDiagLogs = runner.diagnosticLogURLs.filter { $0.lastPathComponent.hasPrefix("Runner_") }.prefix(2)
        let workerDiagLogs = runner.diagnosticLogURLs.filter { $0.lastPathComponent.hasPrefix("Worker_") }.prefix(1)

        for url in runnerDiagLogs {
            if case .success(let text) = readBoundedTail(of: url, maxBytes: 128 * 1024) {
                entries.append(contentsOf: Self.parseLogEntries(from: text, sourceName: url.lastPathComponent, sourceKind: .diagnosticRunner, limit: maxEntries))
            }
        }

        for url in workerDiagLogs {
            if case .success(let text) = readBoundedTail(of: url, maxBytes: 64 * 1024) {
                entries.append(contentsOf: Self.parseLogEntries(from: text, sourceName: url.lastPathComponent, sourceKind: .diagnosticWorker, limit: maxEntries / 2))
            }
        }

        // 2. Read from service stdout and stderr if available
        if let stdoutURL = runner.serviceConfig?.standardOutURL,
           FileManager.default.fileExists(atPath: stdoutURL.path),
           case .success(let text) = readBoundedTail(of: stdoutURL, maxBytes: 64 * 1024) {
            entries.append(contentsOf: Self.parseLogEntries(from: text, sourceName: "stdout.log", sourceKind: .standardOut, limit: maxEntries / 2))
        }

        if let stderrURL = runner.serviceConfig?.standardErrorURL,
           FileManager.default.fileExists(atPath: stderrURL.path),
           case .success(let text) = readBoundedTail(of: stderrURL, maxBytes: 64 * 1024) {
            entries.append(contentsOf: Self.parseLogEntries(from: text, sourceName: "stderr.log", sourceKind: .standardError, limit: maxEntries / 2))
        }

        // Sort entries chronologically when timestamps are available, keeping recent entries bounded
        let sorted = entries.sorted { a, b in
            switch (a.timestamp, b.timestamp) {
            case let (ta?, tb?):
                return ta < tb
            default:
                return false
            }
        }

        if sorted.count > maxEntries {
            return Array(sorted.suffix(maxEntries))
        }
        return sorted
    }

    // MARK: - Bounded & Rotation-Safe File Reading

    public func readBoundedTail(of fileURL: URL, maxBytes: Int) -> Result<String, Error> {
        let path = fileURL.path
        let fileManager = FileManager.default

        do {
            let attrs = try fileManager.attributesOfItem(atPath: fileURL.resolvingSymlinksInPath().path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadUnsupportedScheme) }
            let limit = max(1024, maxBytes)
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let modDate = attrs[.modificationDate] as? Date

            lock.lock()
            if let cached = fileCursors[path],
               cached.inode == inode,
               cached.size == fileSize,
               cached.modificationDate == modDate,
               cached.limit == limit {
                let text = cached.cachedTailText
                lock.unlock()
                return .success(text)
            }
            lock.unlock()

            let handle = try Self.openRegularLog(fileURL)
            defer {
                try? handle.close()
            }

            let readLimit = UInt64(limit)
            var startOffset: UInt64 = 0
            if fileSize > readLimit {
                startOffset = fileSize - readLimit
                try handle.seek(toOffset: startOffset)
            }

            let data = try handle.read(upToCount: Int(fileSize - startOffset)) ?? Data()
            var text = String(decoding: data, as: UTF8.self)

            // If we seeked into the middle of the file, drop the partial first line
            if startOffset > 0, let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }

            lock.lock()
            fileCursors[path] = FileCursor(
                inode: inode,
                size: fileSize,
                modificationDate: modDate,
                limit: limit,
                cachedTailText: text
            )
            lock.unlock()

            return .success(text)
        } catch {
            lock.lock()
            fileCursors.removeValue(forKey: path)
            lock.unlock()
            return .failure(error)
        }
    }

    // Nonblocking open avoids hanging if a regular log is replaced by a pipe.
    static func openRegularLog(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func readHead(of fileURL: URL, maxBytes: Int) throws -> String {
        let handle = try openRegularLog(fileURL)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Log Format Parsing

    public static func isConfigureOnlyLog(_ text: String) -> Bool {
        let hasSetupCommand = text.contains("Adding Command: configure") ||
            text.contains("Command 'configure': 'True'") ||
            text.contains("Adding Command: remove") ||
            text.contains("Command 'remove': 'True'")
        let hasRunCommand = text.contains("Adding Command: run") ||
            text.contains("Listening for Jobs") ||
            text.contains("Running job:")
        return hasSetupCommand && !hasRunCommand
    }

    public static func parseRunnerDiagnosticLog(
        headText: String,
        tailText: String,
        logURL: URL,
        listenerPID: Int32? = nil,
        isServiceRetryingInStdout: Bool = false,
        isServiceFatalFailureInStdout: Bool = false,
        serviceStdoutFailureMessage: String? = nil,
        observedStdoutRestarts: Int = 0,
        logAccessError: String? = nil,
        workerLogURLs: [URL] = []
    ) -> RunnerLogSnapshot {
        var sessionStartedAt: Date?
        var runnerVersion: String?
        var isReady = false
        var readyAt: Date?
        var pendingJobID: UUID?
        var hasPendingJob = false
        var activeJobID: UUID?
        var activeJobName: String?
        var activeJobStartedAt: Date?
        var lastCompletedJob: RunnerJobInfo?
        var recentJobEvents: [RunnerJobInfo] = []
        var sessionExited = false
        var sessionExitedAt: Date?
        var lastActivityAt: Date?
        var lastErrorMessage: String?
        var lastErrorAt: Date?
        var registrationRejectedAt: Date?
        let isManualSession = headText.contains("Set runner startup type - Manual") ||
            tailText.contains("Set runner startup type - Manual")

        // Inspect head lines for initial timestamp & version
        if !headText.isEmpty {
            for rawLine in headText.components(separatedBy: .newlines).prefix(40) {
                if let parsed = parseBracketedDiagnosticLine(rawLine) {
                    if sessionStartedAt == nil, let ts = parsed.timestamp {
                        sessionStartedAt = ts
                    }
                    if runnerVersion == nil, parsed.component == "Listener", parsed.message.hasPrefix("Version: ") {
                        runnerVersion = String(parsed.message.dropFirst("Version: ".count)).trimmingCharacters(in: .whitespaces)
                    }
                }
            }
        }

        // Inspect tail lines for lifecycle transitions, jobs, and errors
        for rawLine in tailText.components(separatedBy: .newlines) {
            guard !rawLine.isEmpty else { continue }
            guard let parsed = parseBracketedDiagnosticLine(rawLine) else { continue }

            if sessionStartedAt == nil, let ts = parsed.timestamp {
                sessionStartedAt = ts
            }
            if let ts = parsed.timestamp {
                lastActivityAt = ts
            }

            if runnerVersion == nil, parsed.component == "Listener", parsed.message.hasPrefix("Version: ") {
                runnerVersion = String(parsed.message.dropFirst("Version: ".count)).trimmingCharacters(in: .whitespaces)
            }

            if parsed.level == .error {
                let msg = SecretRedactor.redact(parsed.message)
                // Ignore separator hashes
                if !msg.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).isEmpty {
                    lastErrorMessage = msg
                    lastErrorAt = parsed.timestamp
                }
            }

            if parsed.message.localizedCaseInsensitiveContains("runner registration has been deleted") ||
                parsed.message.localizedCaseInsensitiveContains("runner registration no longer exists") ||
                parsed.message.localizedCaseInsensitiveContains("the runner no longer exists on the server") ||
                parsed.message.localizedCaseInsensitiveContains("runner OAuth token has been revoked") ||
                (parsed.level == .error &&
                 (parsed.message.contains("RunnerNotFoundException") ||
                  parsed.message.contains("TaskAgentNotFoundException"))) {
                registrationRejectedAt = parsed.timestamp
            }

            let sessionCreated = parsed.message == "Session created." &&
                (parsed.component == "BrokerMessageListener" || parsed.component == "MessageListener")
            if sessionCreated {
                // Keep conservative job-activity evidence across reconnects.
                activeJobID = nil
                pendingJobID = nil
            }
            if parsed.message.contains("Listening for Jobs") || sessionCreated {
                isReady = true
                if readyAt == nil {
                    readyAt = parsed.timestamp
                }
                sessionExited = false
            }

            if parsed.component == "JobDispatcher",
               parsed.message.hasPrefix("Job request "), parsed.message.hasSuffix(" received.") {
                pendingJobID = hasPendingJob ? nil : receivedJobID(from: parsed.message)
                hasPendingJob = true
            }

            var terminalExited = false
            // Terminal WRITE LINE markers for jobs and exit
            if parsed.component == "Terminal", parsed.message.hasPrefix("WRITE LINE:") {
                let writeContent = String(parsed.message.dropFirst("WRITE LINE:".count)).trimmingCharacters(in: .whitespaces)

                if let runningRange = writeContent.range(of: "Running job: ") {
                    let jobName = String(writeContent[runningRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !jobName.isEmpty {
                        isReady = true
                        sessionExited = false
                        activeJobID = pendingJobID
                        pendingJobID = nil
                        hasPendingJob = false
                        activeJobName = jobName
                        activeJobStartedAt = parsed.timestamp
                    }
                } else if let jobPrefixRange = writeContent.range(of: ": Job "),
                          let completedRange = writeContent.range(
                            of: " completed with result: ",
                            range: jobPrefixRange.upperBound..<writeContent.endIndex
                          ) {
                    let jobName = String(writeContent[jobPrefixRange.upperBound..<completedRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let result = String(writeContent[completedRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let started = (activeJobName == jobName) ? activeJobStartedAt : nil
                    let completedJob = RunnerJobInfo(
                        jobName: jobName,
                        startedAt: started,
                        completedAt: parsed.timestamp,
                        result: result
                    )
                    lastCompletedJob = completedJob
                    recentJobEvents.append(completedJob)
                    if activeJobName == jobName {
                        activeJobID = nil
                        activeJobName = nil
                        activeJobStartedAt = nil
                    }
                } else {
                    terminalExited = writeContent == "Exiting..."
                }
            }

            let listenerExited = parsed.component == "Listener" &&
                (parsed.message.contains("Runner execution been cancelled") ||
                 parsed.message.contains("Runner listener exited"))
            if terminalExited || listenerExited {
                sessionExited = true
                sessionExitedAt = parsed.timestamp
                isReady = false
                readyAt = nil
                pendingJobID = nil
                hasPendingJob = false
                activeJobID = nil
                activeJobName = nil
                activeJobStartedAt = nil
            }
        }

        let currentJob: RunnerJobInfo?
        if let activeJobName, !sessionExited {
            let context = activeJobID.flatMap { jobID -> WorkerJobContext? in
                // If a newer listener log could not be read, the selected log may be an older session.
                guard logAccessError == nil else { return nil }
                return readWorkerJobContext(jobID: jobID, startedAt: activeJobStartedAt, workerLogURLs: workerLogURLs)
            }
            currentJob = RunnerJobInfo(
                jobName: activeJobName,
                startedAt: activeJobStartedAt,
                repository: context?.repository,
                pullRequestNumber: context?.pullRequestNumber
            )
        } else {
            currentJob = nil
        }

        return RunnerLogSnapshot(
            hasRunSessionLog: true,
            sessionLogURL: logURL,
            sessionStartedAt: sessionStartedAt,
            runnerVersion: runnerVersion,
            isReady: isReady,
            readyAt: readyAt,
            currentJob: currentJob,
            hasPendingJob: hasPendingJob,
            lastCompletedJob: lastCompletedJob,
            sessionExited: sessionExited,
            sessionExitedAt: sessionExitedAt,
            lastActivityAt: lastActivityAt,
            lastErrorMessage: lastErrorMessage,
            lastErrorAt: lastErrorAt,
            listenerPID: listenerPID,
            isServiceRetryingInStdout: isServiceRetryingInStdout,
            isServiceFatalFailureInStdout: isServiceFatalFailureInStdout,
            serviceStdoutFailureMessage: serviceStdoutFailureMessage,
            observedStdoutRestarts: observedStdoutRestarts,
            recentJobEvents: recentJobEvents,
            logAccessError: logAccessError,
            registrationRejectedAt: registrationRejectedAt,
            isManualSession: isManualSession
        )
    }

    private static func receivedJobID(from message: String) -> UUID? {
        let parts = message.split(separator: " ")
        guard parts.count == 9, UInt64(parts[2]) != nil,
              parts[3] == "for", parts[4] == "plan", UUID(uuidString: String(parts[5])) != nil,
              parts[6] == "job" else { return nil }
        return UUID(uuidString: String(parts[7]))
    }

    private struct WorkerJobContext {
        let repository: String
        let pullRequestNumber: Int?
    }

    private static func readWorkerJobContext(
        jobID: UUID,
        startedAt: Date?,
        workerLogURLs: [URL]
    ) -> WorkerJobContext? {
        guard let startedAt else { return nil }
        for url in workerLogURLs.prefix(6) {
            // Worker writes its job message near startup. Keep this read bounded even for long-running jobs.
            guard let head = try? readHead(of: url, maxBytes: 512 * 1024),
                  let marker = head.range(of: " INFO Worker] Job message:") else { continue }
            let lineStart = head[..<marker.lowerBound].lastIndex(of: "\n")
                .map { head.index(after: $0) } ?? head.startIndex
            guard let timestamp = parseBracketedDiagnosticLine(String(head[lineStart..<marker.upperBound]))?.timestamp,
                  timestamp >= startedAt else { continue }

            let body = head[marker.upperBound...]
            let payloadEnd = body.range(of: "\n[")?.lowerBound ?? body.endIndex
            guard let message = try? JSONSerialization.jsonObject(with: Data(body[..<payloadEnd].utf8)) as? [String: Any],
                  let workerID = message["jobId"] as? String,
                  UUID(uuidString: workerID) == jobID,
                  let context = message["contextData"] as? [String: Any],
                  let github = context["github"],
                  let repository = contextValue("repository", in: github) as? String,
                  repository.range(of: #"\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?/(?!\.\.?\z)[A-Za-z0-9._-]{1,100}\z"#, options: .regularExpression) != nil,
                  SecretRedactor.redact(repository) == repository else { continue }

            return WorkerJobContext(repository: repository, pullRequestNumber: pullRequestNumber(in: github))
        }
        return nil
    }

    private static func contextValue(_ key: String, in context: Any?) -> Any? {
        // The runner encodes GitHub expression dictionaries as a list of key/value pairs.
        guard let dictionary = context as? [String: Any] else { return nil }
        if let entries = dictionary["d"] as? [[String: Any]] {
            return entries.first { $0["k"] as? String == key }?["v"]
        }
        return dictionary[key]
    }

    private static func pullRequestNumber(in github: Any) -> Int? {
        let eventName = contextValue("event_name", in: github) as? String
        let pullRequestEvents: Set<String> = [
            "pull_request", "pull_request_target", "pull_request_review", "pull_request_review_comment"
        ]
        let refNumber = pullRequestNumber(from: contextValue("ref", in: github) as? String)
        guard let eventName else { return refNumber }
        guard pullRequestEvents.contains(eventName) else { return nil }

        // Some PR events use the base branch ref, so also check the structured event payload.
        let event = contextValue("event", in: github)
        let pullRequest = contextValue("pull_request", in: event)
        let numbers = [
            refNumber,
            positiveInteger(contextValue("number", in: pullRequest)),
            positiveInteger(contextValue("number", in: event))
        ].compactMap { $0 }
        guard let number = numbers.first, numbers.allSatisfy({ $0 == number }) else { return nil }
        return number
    }

    private static func positiveInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int(exactly: number.doubleValue),
              integer > 0 else { return nil }
        return integer
    }

    private static func pullRequestNumber(from ref: String?) -> Int? {
        guard let ref else { return nil }
        let parts = ref.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == "refs", parts[1] == "pull",
              parts[3] == "merge" || parts[3] == "head",
              parts[2].utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(parts[2]), number > 0 else { return nil }
        return number
    }

    public struct StdoutParseResult: Sendable, Equatable {
        public let listenerPID: Int32?
        public let isRetrying: Bool
        public let isFatalFailure: Bool
        public let failureMessage: String?
        public let restartCount: Int
    }

    public static func parseServiceStdout(_ text: String) -> StdoutParseResult {
        var listenerPID: Int32?
        var isRetrying = false
        var isFatalFailure = false
        var failureMessage: String?
        var restartCount = 0

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("Started listener process, pid: ") {
                let pidStr = line.dropFirst("Started listener process, pid: ".count).trimmingCharacters(in: .whitespaces)
                listenerPID = Int32(pidStr)
                isRetrying = false
                isFatalFailure = false
            } else if line.contains("Listening for Jobs") {
                isRetrying = false
                isFatalFailure = false
            } else if line.contains("re-launch runner in 5 seconds") {
                isRetrying = true
                restartCount += 1
                failureMessage = SecretRedactor.redact(line)
            } else if line.contains("Stopping the runner after 10 consecutive") ||
                        line.contains("Session Conflict error, stop the service") ||
                        line.contains("Runner listener exit with terminated error") ||
                        line.hasPrefix("Runner listener fail to start") {
                isRetrying = false
                isFatalFailure = true
                failureMessage = SecretRedactor.redact(line)
            }
        }

        return StdoutParseResult(
            listenerPID: listenerPID,
            isRetrying: isRetrying,
            isFatalFailure: isFatalFailure,
            failureMessage: failureMessage,
            restartCount: restartCount
        )
    }

    public struct ParsedDiagnosticLine {
        public let rawTimestamp: String
        public let timestamp: Date?
        public let level: LogLevel
        public let component: String
        public let message: String
    }

    /// Parses lines formatted like: `[2026-10-15 17:17:42Z INFO Terminal] WRITE LINE: ...`
    public static func parseBracketedDiagnosticLine(_ line: String) -> ParsedDiagnosticLine? {
        guard line.hasPrefix("["),
              let closingBracket = line.firstIndex(of: "]") else {
            return nil
        }

        let header = String(line[line.index(after: line.startIndex)..<closingBracket])
        let messageStart = line.index(after: closingBracket)
        let message = String(line[messageStart...]).trimmingCharacters(in: .whitespaces)

        // Header format: "2026-10-15 17:17:42Z INFO ComponentName"
        // Timestamp is first 20 chars ("YYYY-MM-DD HH:MM:SSZ")
        guard header.count >= 25 else { return nil }
        let tsEndIndex = header.index(header.startIndex, offsetBy: 20)
        let rawTimestamp = String(header[..<tsEndIndex])
        let remainder = String(header[tsEndIndex...]).trimmingCharacters(in: .whitespaces)

        let parts = remainder.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }

        let levelToken = String(parts[0])
        let component = parts.count > 1 ? String(parts[1]) : ""

        let level: LogLevel
        switch levelToken {
        case "INFO": level = .info
        case "WARN": level = .warning
        case "ERR": level = .error
        default: level = .other
        }

        return ParsedDiagnosticLine(
            rawTimestamp: rawTimestamp,
            timestamp: parseUTCTimestamp(rawTimestamp),
            level: level,
            component: component,
            message: message
        )
    }

    public static func parseLogEntries(
        from text: String,
        sourceName: String,
        sourceKind: LogSourceKind,
        limit: Int
    ) -> [RunnerLogEntry] {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let tailLines = lines.count > limit ? Array(lines.suffix(limit)) : lines

        var entries: [RunnerLogEntry] = []
        entries.reserveCapacity(tailLines.count)

        for rawLine in tailLines {
            if let parsed = parseBracketedDiagnosticLine(rawLine) {
                entries.append(
                    RunnerLogEntry(
                        timestamp: parsed.timestamp,
                        rawTimestamp: parsed.rawTimestamp,
                        level: parsed.level,
                        component: parsed.component,
                        message: SecretRedactor.redact(parsed.message),
                        sourceName: sourceName,
                        sourceKind: sourceKind
                    )
                )
            } else {
                let redacted = SecretRedactor.redact(rawLine)
                let inferredLevel: LogLevel
                if rawLine.localizedCaseInsensitiveContains("error") || rawLine.localizedCaseInsensitiveContains("exception") || rawLine.localizedCaseInsensitiveContains("failed") {
                    inferredLevel = .error
                } else if rawLine.localizedCaseInsensitiveContains("warn") {
                    inferredLevel = .warning
                } else {
                    inferredLevel = .other
                }
                entries.append(
                    RunnerLogEntry(
                        timestamp: nil,
                        rawTimestamp: nil,
                        level: inferredLevel,
                        component: nil,
                        message: redacted,
                        sourceName: sourceName,
                        sourceKind: sourceKind
                    )
                )
            }
        }
        return entries
    }

    public static func parseUTCTimestamp(_ string: String) -> Date? {
        // Fast ISO-like parser for "YYYY-MM-DD HH:MM:SSZ"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let isoCandidate = string.replacingOccurrences(of: " ", with: "T")
        return formatter.date(from: isoCandidate)
    }
}
