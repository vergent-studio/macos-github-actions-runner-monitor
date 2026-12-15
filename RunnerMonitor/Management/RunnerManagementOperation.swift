import Foundation

/// A reviewed, credential-free description of an operation and its original local state.
public struct RunnerManagementPlan: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let title: String
    public let runnerID: String
    public let directoryURL: URL
    public let discoveryRootURL: URL
    public let expectedRegistration: RunnerRegistration?
    public let expectedServiceConfig: RunnerServiceConfig?
    public let requiresExistingRunner: Bool
    public let requiresIdle: Bool

    public init(title: String, runner: Runner, discoveryRootURL: URL, requiresIdle: Bool = true) {
        id = UUID()
        createdAt = Date()
        self.title = title
        runnerID = runner.id
        directoryURL = runner.directoryURL
        self.discoveryRootURL = discoveryRootURL.standardizedFileURL
        expectedRegistration = runner.registration
        expectedServiceConfig = runner.serviceConfig
        requiresExistingRunner = true
        self.requiresIdle = requiresIdle
    }

    public init(title: String, directoryURL: URL, discoveryRootURL: URL) {
        id = UUID()
        createdAt = Date()
        self.title = title
        self.directoryURL = directoryURL.standardizedFileURL
        runnerID = self.directoryURL.path
        self.discoveryRootURL = discoveryRootURL.standardizedFileURL
        expectedRegistration = nil
        expectedServiceConfig = nil
        requiresExistingRunner = false
        requiresIdle = false
    }
    /// Filesystem inspection: call only from a detached operation. Foundation does
    /// not reliably resolve an alias when its final child does not exist yet.
    static func canonicalURL(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        return suffix.reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.standardizedFileURL
    }

}

public struct RunnerManagementResult: Sendable, Equatable {
    public enum Outcome: Sendable { case succeeded, failed, skipped }
    public let outcome: Outcome
    public let message: String
    public let completedSteps: [String]
    public let recoveryInstructions: String?
    public let resultingRunnerID: String?
    public var succeeded: Bool { outcome == .succeeded }

    public init(outcome: Outcome, message: String, completedSteps: [String] = [], recoveryInstructions: String? = nil, resultingRunnerID: String? = nil) {
        self.outcome = outcome
        self.message = SecretRedactor.redact(message)
        self.completedSteps = completedSteps.map(SecretRedactor.redact)
        self.recoveryInstructions = recoveryInstructions.map(SecretRedactor.redact)
        self.resultingRunnerID = resultingRunnerID
    }
}

public enum RunnerManagementOperationState: Sendable, Equatable {
    case pending(String)
    case running(String)
    case completed(RunnerManagementResult)
    case cancelled

    public var isPending: Bool { if case .pending = self { true } else { false } }
    public var isFinished: Bool {
        switch self {
        case .pending, .running: false
        case .completed, .cancelled: true
        }
    }
}

public struct RunnerManagementOperation: Identifiable, Sendable, Equatable {
    public var id: UUID { plan.id }
    public let plan: RunnerManagementPlan
    public var state: RunnerManagementOperationState
}

/// Fresh local evidence plus the existing system boundaries available to an executor.
public struct RunnerManagementContext: Sendable {
    public let candidate: DiscoveredRunnerCandidate?
    public let discoveryRootURL: URL
    public let backupRootURL: URL
    public let reportProgress: @Sendable (String) async -> Void
    let discovery: RunnerDiscovery
    let launchdReader: any LaunchdStatusReading
    let logReader: RunnerLogReader
    let lifecycle: RunnerServiceLifecycle
}

public struct RunnerSupervisionSettings: Sendable, Equatable {
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var throttleInterval: Int
    public var shouldBeRunning: Bool

    public init(runAtLoad: Bool, keepAlive: Bool, throttleInterval: Int, shouldBeRunning: Bool) {
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.throttleInterval = throttleInterval
        self.shouldBeRunning = shouldBeRunning
    }

    public init(runner: Runner) {
        runAtLoad = runner.serviceConfig?.runAtLoad ?? false
        keepAlive = runner.serviceConfig?.keepAlive ?? false
        throttleInterval = runner.serviceConfig?.throttleInterval ?? 30
        shouldBeRunning = runner.servicePID != nil
    }
}
