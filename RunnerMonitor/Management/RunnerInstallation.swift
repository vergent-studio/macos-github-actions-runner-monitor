import Foundation

public struct RunnerRegistrationConfiguration: Codable, Sendable, Equatable {
    public let account: GitHubAccount
    public let target: GitHubRunnerTarget
    public let name: String
    public let workDirectory: String
    public let labels: [String]
    public let groupName: String?
    public let includeDefaultLabels: Bool

    public init(account: GitHubAccount, target: GitHubRunnerTarget, name: String, workDirectory: String, labels: [String] = [], groupName: String? = nil, includeDefaultLabels: Bool = true) {
        self.account = account
        self.target = target
        self.name = name
        self.workDirectory = workDirectory
        self.labels = labels
        self.groupName = groupName
        self.includeDefaultLabels = includeDefaultLabels
    }
}

public struct RunnerInstallationRequest: Sendable, Equatable {
    public let directoryURL: URL
    public let configuration: RunnerRegistrationConfiguration
    public let supervision: RunnerSupervisionSettings
    public let architecture: String

    public init(directoryURL: URL, configuration: RunnerRegistrationConfiguration, supervision: RunnerSupervisionSettings, architecture: String = RunnerInstaller.hostArchitecture) {
        self.directoryURL = directoryURL.standardizedFileURL
        self.configuration = configuration
        self.supervision = supervision
        self.architecture = architecture
    }
}

public protocol RunnerInstalling: Sendable {
    func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws
    func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration
    func removeConfiguration(at directory: URL, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws
}

/// A token-free receipt distinguishes an owned partial installation from an unrelated directory.
struct RunnerInstallationReceipt: Codable {
    let configuration: RunnerRegistrationConfiguration
    let package: GitHubRunnerDownload
    var configurationStarted: Bool
    var registrationID: Int?
    static let filename = ".runner-monitor-installation.json"

    static func read(at directory: URL) throws -> Self? {
        let url = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let type = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard type.isRegularFile == true, type.isSymbolicLink != true else {
            throw RunnerInstallationError.invalid("The installation receipt is not a regular local file.")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func save(at directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.filename), options: .atomic)
    }
}

public enum RunnerInstallationError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? { switch self { case .invalid(let message): message } }
}

extension AppState {
    @discardableResult
    public func submitRunnerInstallation(_ request: RunnerInstallationRequest, installer: any RunnerInstalling = RunnerInstaller()) -> UUID? {
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath, isDirectory: true)
        let plan = RunnerManagementPlan(title: "Install runner \(request.configuration.name)", directoryURL: request.directoryURL, discoveryRootURL: root)
        let provider = github.provider
        return submitManagementOperation(plan, shouldBeRunningAfterSuccess: request.supervision.shouldBeRunning) { context in
            await RunnerInstallationOperation.apply(request, installer: installer, provider: provider, context: context)
        }
    }
}

struct RunnerInstallationOperation {
    static func apply(_ reviewedRequest: RunnerInstallationRequest, installer: any RunnerInstalling, provider: any GitHubManaging, context: RunnerManagementContext) async -> RunnerManagementResult {
        // Resolve the existing parent before creating the leaf, so platform path aliases
        // retain one identity before and after package extraction.
        let directory = reviewedRequest.directoryURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(reviewedRequest.directoryURL.lastPathComponent, isDirectory: true)
        let request = RunnerInstallationRequest(directoryURL: directory, configuration: reviewedRequest.configuration, supervision: reviewedRequest.supervision, architecture: reviewedRequest.architecture)
        var steps: [String] = []
        var stage = "Validation"
        do {
            try validate(request, root: context.discoveryRootURL)
            let config = request.configuration
            let directory = request.directoryURL
            let fm = FileManager.default
            var receipt = try RunnerInstallationReceipt.read(at: directory)
            if let receipt {
                guard receipt.configuration == config else { throw RunnerInstallationError.invalid("This directory belongs to a different reviewed installation. Inspect its registration and retained files before continuing.") }
            } else if (try? fm.attributesOfItem(atPath: directory.path)) != nil {
                throw RunnerInstallationError.invalid("The installation destination already exists. Choose a new directory or resume its original installation plan.")
            }
            try validateWorkDirectory(request, context: context, requiresEmpty: receipt == nil)
            stage = "GitHub access"
            await context.reportProgress("Validating the selected GitHub account and target…")
            let inventory = try await provider.inventory(for: config.target, account: config.account)
            let candidate = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL)
            let localRegistration = candidate?.registration
            if let localRegistration {
                guard receipt != nil, localRegistration.gitHubUrl?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == config.target.registrationURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")), localRegistration.agentName == config.name, localRegistration.workFolder == config.workDirectory else {
                    throw RunnerInstallationError.invalid("The local registration differs from this installation plan. Inspect it before retrying.")
                }
            }
            let matchingNames = inventory.runners.filter { $0.name.caseInsensitiveCompare(config.name) == .orderedSame }
            guard matchingNames.allSatisfy({ $0.id == localRegistration?.agentId }) else {
                throw RunnerInstallationError.invalid("A runner with this name already exists in the selected target. Inspect any partial registration before retrying; this action will not replace it.")
            }
            if let group = config.groupName {
                guard config.target.scope == .organization, inventory.groups.contains(where: { $0.name == group }) else { throw RunnerInstallationError.invalid("Choose an available organization runner group.") }
            }
            let registration: RunnerRegistration
            if let localRegistration {
                registration = localRegistration
                steps.append("Resumed the existing local registration")
            } else {
                if receipt == nil {
                    stage = "Runner package"
                    await context.reportProgress("Selecting the runner package offered by this target…")
                    let packages = try await provider.downloads(target: config.target, account: config.account)
                    guard let package = packages.first(where: { $0.os == "osx" && $0.architecture == request.architecture }) else { throw RunnerInstallationError.invalid("This GitHub target did not offer a macOS runner package for \(request.architecture).") }
                    try await installer.prepareDistribution(package, at: directory, progress: context.reportProgress)
                    receipt = RunnerInstallationReceipt(configuration: config, package: package, configurationStarted: false, registrationID: nil)
                    try receipt?.save(at: directory)
                    steps.append("Installed the verified macOS runner package")
                } else {
                    steps.append("Resumed the installed runner package")
                }
                stage = "Registration"
                await context.reportProgress("Registering the runner with \(config.target.displayName)…")
                let token = try await provider.registrationToken(target: config.target, account: config.account)
                guard token.expiresAt > Date() else { throw RunnerInstallationError.invalid("GitHub returned an expired registration credential. Refresh account access and retry.") }
                receipt?.configurationStarted = true
                try receipt?.save(at: directory)
                try validateWorkDirectory(request, context: context, requiresEmpty: true)
                registration = try await installer.configure(at: directory, configuration: config, token: token, progress: context.reportProgress)
                receipt?.registrationID = registration.agentId
                try receipt?.save(at: directory)
                steps.append("Registered the runner with GitHub")
            }
            stage = "Registration verification"
            try await RunnerRegistrationVerification.verify(registration, configuration: config, provider: provider, architecture: request.architecture)
            guard let registered = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL), registered.registration?.agentId == registration.agentId, registered.hasCredentials, registered.hasValidBinaries, registered.configurationErrors.isEmpty else {
                throw RunnerInstallationError.invalid("The registration command left an incomplete installation. Inspect its diagnostics before retrying.")
            }
            steps.append("Verified the local and GitHub registration identity")
            stage = "Service configuration"
            await context.reportProgress("Preparing the runner LaunchAgent…")
            let setup = ServiceSetupManager(discovery: context.discovery, launchdReader: context.launchdReader, logReader: context.logReader, launchAgentsDirectoryURL: context.discovery.launchAgentsDirectoryURL, logsRootDirectoryURL: context.discovery.launchAgentsDirectoryURL.deletingLastPathComponent().appendingPathComponent("Logs"))
            guard let item = setup.buildSetupPlan(in: context.discoveryRootURL).first(where: { $0.id == directory.path }), item.action != .skipNotConfigured else { throw RunnerInstallationError.invalid("The registered installation has no usable service setup plan.") }
            let existingService = registered.serviceConfig.map { context.launchdReader.readStatus(for: $0.serviceName) }
            if let config = registered.serviceConfig, config.isPlistPresent,
               config.workingDirectoryURL?.resolvingSymlinksInPath().path != directory.path {
                throw RunnerInstallationError.invalid("An existing LaunchAgent belongs to another installation. Choose a different name and inspect the conflicting service.")
            }
            let logs = context.logReader.readSnapshot(for: registered)
            if logs.hasPendingJob || logs.currentJob != nil || (logs.isManualSession && !logs.sessionExited) {
                throw RunnerInstallationError.invalid("This resumed runner has an active or manual listener. Wait for its job or session to finish before retrying installation.")
            }
            if let existingService, !existingService.querySucceeded { throw RunnerInstallationError.invalid("The existing LaunchAgent state could not be checked. Retry after inspecting service status.") }
            if existingService?.isLoaded == true, let local = registered.serviceConfig {
                if !local.isInstalled { throw RunnerInstallationError.invalid("A loaded service conflicts with this incomplete installation. Inspect Service Supervision Setup before retrying.") }
            } else if item.action != .none {
                _ = try setup.applyConfiguration(for: item, backupRootURL: context.backupRootURL)
                steps.append("Prepared the LaunchAgent and service reference")
            }
            guard let prepared = context.discovery.inspectCandidate(at: directory, canonicalRootURL: context.discoveryRootURL) else { throw RunnerInstallationError.invalid("The prepared runner disappeared. Inspect its installation directory.") }
            let policyContext = RunnerManagementContext(candidate: prepared, discoveryRootURL: context.discoveryRootURL, backupRootURL: context.backupRootURL, reportProgress: context.reportProgress, discovery: context.discovery, launchdReader: context.launchdReader, logReader: context.logReader, lifecycle: context.lifecycle)
            stage = "Service activation"
            let activation = await RunnerSupervisionEditor.apply(request.supervision, context: policyContext)
            steps += activation.completedSteps
            return .init(outcome: activation.outcome, message: activation.succeeded ? "Runner installed. \(activation.message)" : activation.message, completedSteps: steps, recoveryInstructions: activation.succeeded ? activation.recoveryInstructions : "The runner registration and installation are retained. Retry the same reviewed settings to resume service configuration. \(activation.recoveryInstructions ?? "")")
        } catch {
            return .init(outcome: .failed, message: "\(stage) failed. \(error.localizedDescription)", completedSteps: steps, recoveryInstructions: "Retained files at \(request.directoryURL.path). Retry the same account, target, name, and directory to resume. If a remote registration exists without matching local configuration, inspect it before cleanup or a new registration.")
        }
    }

    static func validateWorkDirectory(_ request: RunnerInstallationRequest, context: RunnerManagementContext, requiresEmpty: Bool) throws {
        let directory = request.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let configured = request.configuration.workDirectory
        let work = (configured.hasPrefix("/") ? URL(fileURLWithPath: configured) : directory.appendingPathComponent(configured)).standardizedFileURL
        guard work.resolvingSymlinksInPath() == work, work != directory, !directory.path.hasPrefix(work.path + "/") else {
            throw RunnerInstallationError.invalid("Choose a dedicated work directory that does not contain the installation or pass through symbolic links.")
        }
        for other in context.discovery.discoverRunners(in: context.discoveryRootURL) {
            let otherDirectory = other.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
            guard otherDirectory.path != directory.path else { continue }
            let configuredWork = other.registration?.workFolder ?? "_work"
            let otherWork = (configuredWork.hasPrefix("/") ? URL(fileURLWithPath: configuredWork) : otherDirectory.appendingPathComponent(configuredWork)).standardizedFileURL.resolvingSymlinksInPath()
            for resource in [otherDirectory, otherWork] {
                guard work != resource, !work.path.hasPrefix(resource.path + "/"), !resource.path.hasPrefix(work.path + "/") else {
                    throw RunnerInstallationError.invalid("The selected work directory overlaps another runner's installation or work files.")
                }
            }
        }
        if requiresEmpty, FileManager.default.fileExists(atPath: work.path) {
            guard try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty else {
                throw RunnerInstallationError.invalid("Choose an empty work directory. Existing work files are retained.")
            }
        }
    }

    static func validate(_ request: RunnerInstallationRequest, root: URL) throws {
        let directory = request.directoryURL
        let config = request.configuration
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        guard directory.deletingLastPathComponent().resolvingSymlinksInPath().path == canonicalRoot.path, directory.resolvingSymlinksInPath().path == directory.path, directory.lastPathComponent.hasPrefix("runner-"), directory.lastPathComponent != "runner-", config.target.isValid, config.account.host == config.target.host else { throw RunnerInstallationError.invalid("Choose a runner-* directory directly inside the discovery root and a target belonging to the selected account host.") }
        guard !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !config.name.contains("\n"), config.name.count <= 100 else { throw RunnerInstallationError.invalid("Enter a runner name of at most 100 characters.") }
        guard !config.workDirectory.isEmpty, !config.workDirectory.contains("\n"), !config.workDirectory.split(separator: "/").contains(".."), config.labels.allSatisfy({ !$0.isEmpty && !$0.contains(",") && !$0.contains("\n") }), config.includeDefaultLabels || !config.labels.isEmpty else { throw RunnerInstallationError.invalid("Choose a valid work directory and custom labels. An isolated runner requires at least one custom label.") }
        guard (1...300).contains(request.supervision.throttleInterval), ["arm64", "x64"].contains(request.architecture) else { throw RunnerInstallationError.invalid("Choose a supported macOS architecture and a restart throttle between 1 and 300 seconds.") }
        if !config.workDirectory.hasPrefix("/") {
            let work = directory.appendingPathComponent(config.workDirectory).standardizedFileURL.resolvingSymlinksInPath()
            guard work.path.hasPrefix(directory.path + "/") else { throw RunnerInstallationError.invalid("The relative work directory must stay within the installation.") }
        } else {
            let work = URL(fileURLWithPath: config.workDirectory).standardizedFileURL
            guard work.resolvingSymlinksInPath() == work, work.path != "/", work != canonicalRoot, work != directory else { throw RunnerInstallationError.invalid("Choose a dedicated work directory that does not replace the discovery root or installation.") }
        }
    }
}

/// Verify workflow routing before activating a new or resumed registration.
enum RunnerRegistrationVerification {
    static func verify(_ registration: RunnerRegistration, configuration: RunnerRegistrationConfiguration, provider: any GitHubManaging, architecture: String? = nil) async throws {
        guard let remote = try await provider.runner(id: registration.agentId, target: configuration.target, account: configuration.account), remote.id == registration.agentId, remote.name == configuration.name else {
            throw RunnerInstallationError.invalid("The configured GitHub registration could not be verified. Retained local files require inspection before retrying.")
        }
        let custom = Set(remote.labels.filter(\.isCustom).map { $0.name.lowercased() })
        guard custom == Set(configuration.labels.map { $0.lowercased() }) else {
            throw RunnerInstallationError.invalid("The GitHub registration has different custom labels from the reviewed settings. The registration is retained; inspect routing metadata and retry after correcting it.")
        }
        let defaults = Set(remote.labels.filter { !$0.isCustom }.map { $0.name.lowercased() })
        if configuration.includeDefaultLabels {
            let architectures = architecture.map { Set([$0.lowercased()]) } ?? Set(["arm64", "x64"])
            guard defaults.contains("self-hosted"), defaults.contains("macos"), !defaults.isDisjoint(with: architectures) else {
                throw RunnerInstallationError.invalid("The requested standard runner labels could not be verified. The registration is retained for inspection and retry.")
            }
        } else if !defaults.isEmpty {
            throw RunnerInstallationError.invalid("Standard labels are present on the runner although their omission was requested. The registration is retained; inspect workflow routing before retrying.")
        }
        if let group = configuration.groupName {
            let inventory = try await provider.inventory(for: configuration.target, account: configuration.account)
            guard configuration.target.scope == .organization, inventory.groupMessage == nil,
                  inventory.groups.contains(where: { $0.name == group && $0.runnerIDs.contains(registration.agentId) }) else {
                throw RunnerInstallationError.invalid("Membership in the reviewed runner group could not be verified. The registration is retained; inspect group access and membership before retrying.")
            }
        }
    }
}
