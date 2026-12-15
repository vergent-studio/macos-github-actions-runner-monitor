import Foundation
import Observation

public struct RunnerMetadataSnapshot: Sendable, Equatable {
    public let runnerID: String
    public let account: GitHubAccount
    public let target: GitHubRunnerTarget
    public let runner: GitHubRemoteRunner
    public let groups: [GitHubRunnerGroup]
    public let groupMessage: String?
    public let savedAccountID: String?
    public var groupID: Int? { groups.first { $0.runnerIDs.contains(runner.id) }?.id }
    public var customLabels: [String] { runner.labels.filter(\.isCustom).map(\.name) }
}

public struct RunnerMetadataReview: Sendable, Equatable {
    public let snapshot: RunnerMetadataSnapshot
    public let customLabels: [String]
    public let groupID: Int?
    public init(snapshot: RunnerMetadataSnapshot, customLabels: [String], groupID: Int?) {
        self.snapshot = snapshot
        self.customLabels = Array(Set(customLabels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        self.groupID = groupID
    }
}

@MainActor
@Observable
public final class RunnerMetadataState {
    public private(set) var snapshots: [String: RunnerMetadataSnapshot] = [:]
    public private(set) var loadStates: [String: GitHubLoadState] = [:]
    private var generations: [String: Int] = [:]
    private let defaults: UserDefaults
    private let preferenceKey = "RunnerMonitor.runnerManagementAccounts"

    public init(userDefaults: UserDefaults) { defaults = userDefaults }

    public func preferredAccountID(for runner: Runner) -> String? {
        (defaults.dictionary(forKey: preferenceKey) as? [String: String])?[preferenceID(for: runner)]
    }

    func begin(_ runnerID: String) -> Int {
        let generation = (generations[runnerID] ?? 0) + 1
        generations[runnerID] = generation
        snapshots.removeValue(forKey: runnerID)
        loadStates[runnerID] = .loading
        return generation
    }

    func finish(_ runnerID: String, generation: Int, snapshot: RunnerMetadataSnapshot?, error: String? = nil) {
        guard generations[runnerID] == generation else { return }
        snapshots[runnerID] = snapshot
        loadStates[runnerID] = error.map { .failed(SecretRedactor.redact($0)) } ?? .loaded
    }

    func generation(for runnerID: String) -> Int { generations[runnerID] ?? 0 }

    func record(_ snapshot: RunnerMetadataSnapshot, localRunner: Runner, generation: Int) {
        var values = (defaults.dictionary(forKey: preferenceKey) as? [String: String]) ?? [:]
        values[preferenceID(for: localRunner)] = snapshot.account.id
        defaults.set(values, forKey: preferenceKey)
        guard generations[localRunner.id] == generation else { return }
        snapshots[localRunner.id] = snapshot
        loadStates[localRunner.id] = .loaded
    }

    private func preferenceID(for runner: Runner) -> String {
        "\(runner.directoryURL.standardizedFileURL.path)|\(runner.registration?.agentId ?? 0)|\(runner.registration?.gitHubUrl?.lowercased() ?? "")"
    }
}

extension AppState {
    public func loadRunnerMetadata(for runnerID: String, account requestedAccount: GitHubAccount? = nil) async {
        let generation = metadata.begin(runnerID)
        guard let runner = runners.first(where: { $0.id == runnerID }), let registration = runner.registration,
              let target = GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl) else {
            metadata.finish(runnerID, generation: generation, snapshot: nil, error: "The local runner has no supported GitHub registration target.")
            return
        }
        do {
            let accounts = try await github.provider.accounts()
            let preferred = metadata.preferredAccountID(for: runner)
            let defaultAccount = accounts.first { $0.id == preferred } ?? github.selectedAccount.flatMap { selected in accounts.first { $0.id == selected.id && $0.host == target.host } } ?? accounts.first { $0.host == target.host && $0.isActive } ?? accounts.first { $0.host == target.host }
            let account = requestedAccount ?? defaultAccount
            guard let account, account.host == target.host, accounts.contains(where: { $0.id == account.id }) else {
                throw GitHubManagementError.authentication("Choose a connected account with access to this runner’s registration target.")
            }
            let inventory = try await github.provider.inventory(for: target, account: account)
            guard let remote = inventory.runners.first(where: { $0.id == registration.agentId }) else {
                throw GitHubManagementError.unavailable("The runner registration no longer exists in this target. Refresh or repair its registration.")
            }
            guard let current = runners.first(where: { $0.id == runnerID }), current.registration == registration else {
                throw GitHubManagementError.unavailable("The local runner changed during the lookup. Refresh its configuration.")
            }
            metadata.finish(runnerID, generation: generation, snapshot: .init(runnerID: runnerID, account: account, target: target, runner: remote, groups: inventory.groups, groupMessage: inventory.groupMessage, savedAccountID: preferred ?? defaultAccount?.id))
        } catch {
            metadata.finish(runnerID, generation: generation, snapshot: nil, error: error.localizedDescription)
        }
    }

    @discardableResult
    public func submitMetadataChange(for runnerID: String, review: RunnerMetadataReview) -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }),
              runner.id == review.snapshot.runnerID,
              runner.registration?.agentId == review.snapshot.runner.id,
              GitHubRunnerTarget.fromRegistrationURL(runner.registration?.gitHubUrl)?.id == review.snapshot.target.id else { return nil }
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath, isDirectory: true)
        let plan = RunnerManagementPlan(title: "Update runner labels, group, and management account", runner: runner, discoveryRootURL: root, requiresIdle: false)
        let provider = github.provider
        let metadata = self.metadata
        let generation = metadata.generation(for: runnerID)
        return submitManagementOperation(plan) { context in
            await RunnerMetadataEditor.apply(review, provider: provider, localRunner: runner, state: metadata, generation: generation, context: context)
        }
    }
}

private enum RunnerMetadataEditor {
    static func apply(_ review: RunnerMetadataReview, provider: any GitHubManaging, localRunner: Runner, state: RunnerMetadataState, generation: Int, context: RunnerManagementContext) async -> RunnerManagementResult {
        let before = review.snapshot
        var completed: [String] = []
        do {
            guard review.customLabels.count <= 100,
                  review.customLabels.allSatisfy({ !$0.isEmpty && $0.count <= 256 && !$0.contains(",") && !$0.contains(where: \.isNewline) }) else {
                return .init(outcome: .failed, message: "Use up to 100 custom labels, each containing 1–256 characters without commas or line breaks.")
            }
            await context.reportProgress("Checking the selected GitHub identity and registration…")
            let inventory = try await provider.inventory(for: before.target, account: before.account)
            guard let current = inventory.runners.first(where: { $0.id == before.runner.id }) else {
                return .init(outcome: .failed, message: "The GitHub registration is missing. Refresh and review this runner again.")
            }
            let currentLabels = current.labels.filter(\.isCustom).map(\.name)
            let currentGroup = inventory.groups.first { $0.runnerIDs.contains(current.id) }?.id
            let labelsChanged = normalized(review.customLabels) != normalized(before.customLabels)
            let groupChanged = review.groupID != before.groupID
            guard normalized(currentLabels) == normalized(before.customLabels) || normalized(currentLabels) == normalized(review.customLabels),
                  !groupChanged || currentGroup == before.groupID || currentGroup == review.groupID else {
                return .init(outcome: .skipped, message: "The remote labels or group changed after review. Reload metadata before applying.")
            }
            if groupChanged {
                guard before.target.scope == .organization, let groupID = review.groupID,
                      inventory.groupMessage == nil, inventory.groups.contains(where: { $0.id == groupID && !$0.inherited }) else {
                    return .init(outcome: .failed, message: "The requested runner group is unavailable or cannot be edited. Reload metadata and choose an available group.")
                }
            }
            if labelsChanged && normalized(currentLabels) != normalized(review.customLabels) {
                await context.reportProgress("Updating custom labels…")
                try validateLocalRunner(localRunner, context: context)
                _ = try await provider.setCustomLabels(review.customLabels, runnerID: current.id, target: before.target, account: before.account)
                completed.append("Custom labels updated.")
            }
            if groupChanged, let groupID = review.groupID, currentGroup != groupID {
                await context.reportProgress("Updating runner group…")
                try validateLocalRunner(localRunner, context: context)
                try await provider.moveRunner(current.id, toGroupID: groupID, target: before.target, account: before.account)
                completed.append("Runner group updated.")
            }
            await context.reportProgress("Verifying remote runner metadata…")
            let verified = try await provider.inventory(for: before.target, account: before.account)
            guard let remote = verified.runners.first(where: { $0.id == current.id }),
                  normalized(remote.labels.filter(\.isCustom).map(\.name)) == normalized(review.customLabels),
                  normalized(remote.labels.filter { !$0.isCustom }.map(\.name)) == normalized(current.labels.filter { !$0.isCustom }.map(\.name)),
                  !groupChanged || verified.groups.first(where: { $0.runnerIDs.contains(remote.id) })?.id == review.groupID else {
                return .init(outcome: .failed, message: "GitHub accepted an update, but the requested metadata could not be verified.", completedSteps: completed, recoveryInstructions: "Reload metadata, inspect the current values, and retry the remaining changes.")
            }
            let accountChanged = before.savedAccountID != nil && before.savedAccountID != before.account.id
            let snapshot = RunnerMetadataSnapshot(runnerID: before.runnerID, account: before.account, target: before.target, runner: remote, groups: verified.groups, groupMessage: verified.groupMessage, savedAccountID: before.account.id)
            try validateLocalRunner(localRunner, context: context)
            await state.record(snapshot, localRunner: localRunner, generation: generation)
            if accountChanged { completed.append("Management account saved.") }
            completed.append("Remote runner metadata verified.")
            let message = labelsChanged || groupChanged || accountChanged ? "Runner metadata updated." : "No changes required. Management account verified."
            return .init(outcome: .succeeded, message: message, completedSteps: completed)
        } catch {
            return .init(outcome: .failed, message: error.localizedDescription, completedSteps: completed,
                         recoveryInstructions: "Reload metadata to inspect completed updates. Retry the remaining reviewed changes with an account that has runner-management access.")
        }
    }

    private static func validateLocalRunner(_ runner: Runner, context: RunnerManagementContext) throws {
        guard let current = context.discovery.inspectCandidate(at: runner.directoryURL, canonicalRootURL: context.discoveryRootURL),
              !current.escapedRootBoundary, current.registration == runner.registration,
              current.serviceConfig == runner.serviceConfig else {
            throw GitHubManagementError.unavailable("The local runner changed during this operation. Refresh and review its metadata again.")
        }
    }

    private static func normalized(_ values: [String]) -> Set<String> { Set(values.map { $0.lowercased() }) }
}
