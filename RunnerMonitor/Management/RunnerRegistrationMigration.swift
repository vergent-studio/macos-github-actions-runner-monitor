import Foundation

extension AppState {
    /// Build a credential-free migration review using the current source registration metadata.
    public func prepareRegistrationMigration(
        for runnerID: String,
        sourceAccount: GitHubAccount,
        destinationAccount: GitHubAccount,
        destinationTarget: GitHubRunnerTarget,
        destinationGroupName: String? = nil
    ) async throws -> RunnerRegistrationTransitionRequest {
        guard let runner = runners.first(where: { $0.id == runnerID }),
              let local = runner.registration,
              let sourceTarget = GitHubRunnerTarget.fromRegistrationURL(local.gitHubUrl),
              sourceTarget.id != destinationTarget.id else {
            throw GitHubManagementError.invalidTarget
        }
        let inventory = try await github.provider.inventory(for: sourceTarget, account: sourceAccount)
        guard let remote = inventory.runners.first(where: { $0.id == local.agentId }) else {
            throw GitHubManagementError.unavailable("The source registration is missing. Refresh and inspect this runner before migration.")
        }
        let destination = RunnerRegistrationConfiguration(
            account: destinationAccount,
            target: destinationTarget,
            name: local.agentName,
            workDirectory: local.workFolder ?? "_work",
            labels: remote.labels.filter(\.isCustom).map(\.name),
            groupName: destinationGroupName,
            includeDefaultLabels: remote.labels.contains { !$0.isCustom && $0.name.lowercased() == "self-hosted" }
        )
        guard runners.first(where: { $0.id == runnerID })?.registration == local else {
            throw GitHubManagementError.unavailable("The source runner changed during review. Refresh and review migration again.")
        }
        return RunnerRegistrationTransitionRequest(
            sourceAccount: sourceAccount,
            destination: destination,
            supervision: RunnerSupervisionSettings(runner: runner),
            expectedSourceRegistration: local
        )
    }

    @discardableResult
    public func submitRegistrationMigration(
        for runnerID: String,
        request: RunnerRegistrationTransitionRequest,
        deferUntilIdle: Bool = false,
        installer: any RunnerInstalling = RunnerInstaller()
    ) -> UUID? {
        guard let runner = runners.first(where: { $0.id == runnerID }) else { return nil }
        let root = URL(fileURLWithPath: (discoveryRootPath as NSString).expandingTildeInPath)
        let plan = RunnerManagementPlan(title: "Move runner registration to \(request.destination.target.displayName)", runner: runner, discoveryRootURL: root)
        let provider = github.provider
        return submitManagementOperation(plan, deferUntilIdle: deferUntilIdle,
            shouldBeRunningAfterSuccess: request.supervision.shouldBeRunning) { context in
            await RunnerRegistrationTransition.apply(request, context: context, provider: provider, installer: installer)
        }
    }
}
