import Foundation

extension AppState {
    /// Recover the token-free, previously reviewed transition after a restart.
    public func retainedRegistrationChange(for runnerID: String) async throws -> RunnerRegistrationTransitionRequest? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let directory = runner.directoryURL
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath)
        return try await Task.detached {
            guard directory.standardizedFileURL == directory.resolvingSymlinksInPath(),
                  directory.deletingLastPathComponent().resolvingSymlinksInPath() == root.standardizedFileURL.resolvingSymlinksInPath() else {
                throw RunnerInstallationError.invalid("The retained transition is outside the current discovery root.")
            }
            return try RunnerRegistrationTransition.retainedRequest(at: directory)
        }.value
    }

    /// A token-free review. Tokens and current eligibility are checked again at execution.
    public func prepareRegistrationChange(for runnerID: String, account: GitHubAccount, name: String, workDirectory: String) async throws -> RunnerRegistrationTransitionRequest {
        guard let runner = runners.first(where: { $0.id == runnerID }), let registration = runner.registration,
              let target = GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl), target.host == account.host else {
            throw RunnerInstallationError.invalid("Choose a connected account for this runner’s registration target.")
        }
        let inventory = try await github.provider.inventory(for: target, account: account)
        guard let remote = inventory.runners.first(where: { $0.id == registration.agentId }) else {
            throw RunnerInstallationError.invalid("The current registration is missing or this account cannot access it. Refresh before editing.")
        }
        if target.scope == .organization, let message = inventory.groupMessage {
            throw RunnerInstallationError.invalid("Current group membership could not be verified. \(message)")
        }
        guard runners.first(where: { $0.id == runnerID })?.registration == registration else {
            throw RunnerInstallationError.invalid("The runner changed while preparing the review. Refresh and review again.")
        }
        let request = RunnerRegistrationTransitionRequest(sourceAccount: account, destination: .init(account: account, target: target,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), workDirectory: workDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
            labels: remote.labels.filter(\.isCustom).map(\.name),
            groupName: inventory.groups.first(where: { $0.runnerIDs.contains(registration.agentId) })?.name,
            includeDefaultLabels: remote.labels.contains { !$0.isCustom && $0.name.lowercased() == "self-hosted" }),
            supervision: .init(runner: runner), expectedSourceRegistration: registration)
        let directory = runner.directoryURL
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath)
        try await Task.detached {
            try RunnerInstallationOperation.validate(.init(directoryURL: directory, configuration: request.destination, supervision: request.supervision), root: root)
        }.value
        guard runners.first(where: { $0.id == runnerID })?.registration == registration else {
            throw RunnerInstallationError.invalid("The runner changed while validating the review. Refresh and review again.")
        }
        return request
    }

}
