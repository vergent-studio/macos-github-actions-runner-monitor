import Darwin
import Foundation

/// Snapshot of a LaunchAgent's runtime state as reported by `launchd`.
public struct LaunchdServiceSnapshot: Sendable, Equatable {
    public let serviceName: String
    public let isLoaded: Bool
    public let pid: Int32?
    public let lastExitStatus: Int32?
    public let runsCount: Int?
    public let stateDescription: String?
    public let querySucceeded: Bool
    public let errorMessage: String?
    public let processStartedAt: Date?
    public let plistPath: String?
    public let programPath: String?
    public let workingDirectoryPath: String?

    public init(
        serviceName: String,
        isLoaded: Bool,
        pid: Int32? = nil,
        lastExitStatus: Int32? = nil,
        runsCount: Int? = nil,
        stateDescription: String? = nil,
        querySucceeded: Bool = true,
        errorMessage: String? = nil,
        processStartedAt: Date? = nil,
        plistPath: String? = nil,
        programPath: String? = nil,
        workingDirectoryPath: String? = nil
    ) {
        self.serviceName = serviceName
        self.isLoaded = isLoaded
        self.pid = pid
        self.lastExitStatus = lastExitStatus
        self.runsCount = runsCount
        self.stateDescription = stateDescription
        self.querySucceeded = querySucceeded
        self.errorMessage = errorMessage
        self.processStartedAt = processStartedAt
        self.plistPath = plistPath
        self.programPath = programPath
        self.workingDirectoryPath = workingDirectoryPath
    }

    public var isRunning: Bool {
        if let pid, pid > 0 {
            return true
        }
        return stateDescription == "running"
    }
}

public protocol LaunchdStatusReading: Sendable {
    func readStatus(for serviceName: String) -> LaunchdServiceSnapshot
}

/// Mutates one service in the same user domain used to read its state.
public protocol LaunchdServiceControlling: LaunchdStatusReading {
    func isDisabled(serviceName: String) throws -> Bool
    func kickstart(serviceName: String, replacingRunningProcess: Bool) throws
    func enable(serviceName: String) throws
    func bootout(serviceName: String) throws
    func bootstrap(plistURL: URL) throws
}

public extension LaunchdServiceControlling {
    func isDisabled(serviceName: String) throws -> Bool { false }
}

/// Reads per-user LaunchAgent state using `/bin/launchctl` with fixed arguments (no shell execution).
public struct LaunchdStatusReader: LaunchdServiceControlling, Sendable {
    public let userID: uid_t

    public init(userID: uid_t = getuid()) {
        self.userID = userID
    }

    private var domain: String { "gui/\(userID)" }

    public func readStatus(for serviceName: String) -> LaunchdServiceSnapshot {
        let result = Self.runLaunchctl(arguments: ["print", "\(domain)/\(serviceName)"])
        if result.exitCode == 0 {
            return Self.parseLaunchctlPrintOutput(result.output, serviceName: serviceName)
        }

        if result.exitCode == 113 && result.output.contains("Could not find service") {
            return LaunchdServiceSnapshot(serviceName: serviceName, isLoaded: false, stateDescription: "not loaded")
        }

        return LaunchdServiceSnapshot(
            serviceName: serviceName,
            isLoaded: false,
            querySucceeded: false,
            errorMessage: result.message
        )
    }

    public func isDisabled(serviceName: String) throws -> Bool {
        let result = Self.runLaunchctl(arguments: ["print-disabled", domain])
        guard result.exitCode == 0 else { throw result.error }
        return result.output.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line == "\"\(serviceName)\" => disabled" || line == "\"\(serviceName)\" => true"
        }
    }

    public func kickstart(serviceName: String, replacingRunningProcess: Bool) throws {
        var arguments = ["kickstart"]
        if replacingRunningProcess {
            arguments.append("-k")
        }
        arguments.append("\(domain)/\(serviceName)")
        try runServiceCommand(arguments)
    }

    public func enable(serviceName: String) throws {
        try runServiceCommand(["enable", "\(domain)/\(serviceName)"])
    }

    public func bootout(serviceName: String) throws {
        try runServiceCommand(["bootout", "\(domain)/\(serviceName)"])
    }

    public func bootstrap(plistURL: URL) throws {
        try runServiceCommand(["bootstrap", domain, plistURL.path])
    }

    private func runServiceCommand(_ arguments: [String]) throws {
        let result = Self.runLaunchctl(arguments: arguments)
        guard result.exitCode == 0 else { throw result.error }
    }

    // MARK: - Parsers (exposed internal/public for unit tests)

    public static func parseLaunchctlPrintOutput(_ output: String, serviceName: String) -> LaunchdServiceSnapshot {
        var pid: Int32?
        var lastExitStatus: Int32?
        var runsCount: Int?
        var stateDescription: String?
        var plistPath: String?
        var programPath: String?
        var workingDirectoryPath: String?

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("path = ") && plistPath == nil {
                plistPath = String(line.dropFirst("path = ".count))
            } else if line.hasPrefix("program = ") && programPath == nil {
                programPath = String(line.dropFirst("program = ".count))
            } else if line.hasPrefix("working directory = ") && workingDirectoryPath == nil {
                workingDirectoryPath = String(line.dropFirst("working directory = ".count))
            } else if line.hasPrefix("pid = ") {
                let val = line.dropFirst("pid = ".count).trimmingCharacters(in: .whitespaces)
                if let parsed = Int32(val), parsed > 0 {
                    pid = parsed
                }
            } else if line.hasPrefix("state = ") {
                stateDescription = String(line.dropFirst("state = ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("runs = ") {
                let val = line.dropFirst("runs = ".count).trimmingCharacters(in: .whitespaces)
                runsCount = Int(val)
            } else if line.hasPrefix("last exit code = ") {
                let val = line.dropFirst("last exit code = ".count).trimmingCharacters(in: .whitespaces)
                if let parsed = Int32(val) {
                    lastExitStatus = parsed
                }
            }
        }

        return LaunchdServiceSnapshot(
            serviceName: serviceName,
            isLoaded: true,
            pid: pid,
            lastExitStatus: lastExitStatus,
            runsCount: runsCount,
            stateDescription: stateDescription,
            processStartedAt: pid.flatMap(Self.processStart),
            plistPath: plistPath,
            programPath: programPath,
            workingDirectoryPath: workingDirectoryPath
        )
    }

    public static func parseLaunchctlListDetailOutput(_ output: String, serviceName: String) -> LaunchdServiceSnapshot {
        var pid: Int32?
        var lastExitStatus: Int32?

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\"PID\" = ") {
                let val = line.dropFirst("\"PID\" = ".count).trimmingCharacters(in: CharacterSet(charactersIn: "; "))
                if let parsed = Int32(val), parsed > 0 {
                    pid = parsed
                }
            } else if line.hasPrefix("\"LastExitStatus\" = ") {
                let val = line.dropFirst("\"LastExitStatus\" = ".count).trimmingCharacters(in: CharacterSet(charactersIn: "; "))
                if let parsed = Int32(val) {
                    // launchctl list LastExitStatus is often waitpid status (exitCode << 8) or raw status
                    lastExitStatus = parsed > 255 ? (parsed >> 8) : parsed
                }
            }
        }

        return LaunchdServiceSnapshot(
            serviceName: serviceName,
            isLoaded: true,
            pid: pid,
            lastExitStatus: lastExitStatus,
            runsCount: nil,
            stateDescription: pid != nil ? "running" : "waiting",
            querySucceeded: true
        )
    }

    // MARK: - Process Evidence

    private static func processStart(pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    // MARK: - Process Execution

    private struct CommandOutput {
        let exitCode: Int32
        let output: String

        var message: String {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "launchctl exited with status \(exitCode)."
                : SecretRedactor.redact(trimmed)
        }

        var error: NSError {
            NSError(domain: "LaunchdStatusReader", code: Int(exitCode), userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func runLaunchctl(arguments: [String]) -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments

        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return CommandOutput(exitCode: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        } catch {
            return CommandOutput(exitCode: -1, output: error.localizedDescription)
        }
    }
}
