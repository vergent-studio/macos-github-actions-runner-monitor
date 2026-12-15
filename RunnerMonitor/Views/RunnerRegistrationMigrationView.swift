import SwiftUI

public struct RunnerRegistrationMigrationView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var draftRunner: Runner
    @State private var sourceAccountID = ""
    @State private var destinationGroupName = ""
    @State private var reviewing = false
    @State private var review: RunnerRegistrationTransitionRequest?
    @State private var showReview = false
    @State private var deferUntilIdle = false
    @State private var failure: String?
    @State private var operationID: UUID?

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
        _draftRunner = State(initialValue: runner)
    }

    private var sourceAccount: GitHubAccount? {
        appState.github.accounts.first { $0.id == sourceAccountID }
    }

    public var body: some View {
        GroupBox("Move GitHub registration") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Current target · \(runner.registration?.repositoryDisplayName ?? "Unavailable")")
                Picker("Source management account", selection: $sourceAccountID) {
                    Text("Choose source account").tag("")
                    ForEach(appState.github.accounts) { account in
                        Text("\(account.login) · \(account.host)").tag(account.id)
                    }
                }
                Text("Destination uses the account and registration target chosen in GitHub accounts above.")
                    .font(.callout).foregroundStyle(.secondary)
                if let account = appState.github.selectedAccount, let target = appState.github.selectedTarget {
                    Text("Destination · \(account.login) / \(target.displayName)").fontWeight(.medium)
                }
                if appState.github.selectedTarget?.scope == .organization {
                    Picker("Destination runner group", selection: $destinationGroupName) {
                        Text("Default group").tag("")
                        ForEach(appState.github.inventory?.groups.filter { !$0.inherited } ?? []) { group in
                            Text(group.name).tag(group.name)
                        }
                    }
                }
                HStack {
                    Button("Review registration move…") {
                        Task { await prepare() }
                    }
                    .disabled(reviewing || appState.serviceActionRunnerIDs.contains(runner.id) || sourceAccount == nil || appState.github.selectedAccount == nil || appState.github.selectedTarget == nil)
                    if reviewing { ProgressView().controlSize(.small) }
                }
                if let failure { Text(failure).foregroundStyle(.orange).textSelection(.enabled) }
                if let operationID, let operation = appState.managementOperations[operationID] {
                    switch operation.state {
                    case .pending(let message):
                        Text(message)
                        Button("Cancel pending move") { appState.cancelPendingManagementOperation(operationID) }
                    case .running(let message): HStack { ProgressView().controlSize(.small); Text(message) }
                    case .completed(let result):
                        Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                        if let instructions = result.recoveryInstructions { Text(instructions).font(.callout).textSelection(.enabled) }
                        if !result.succeeded, let review { Button("Retry reviewed registration move") { submit(review) } }
                    case .cancelled: Text("Registration move cancelled before execution.")
                    }
                }
            }
            .padding(10)
        }
        .task(id: runner.id) {
            if let draft = appState.managementDrafts.load(MigrationDraft.self, for: runner) {
                sourceAccountID = draft.sourceAccountID; destinationGroupName = draft.destinationGroupName
                deferUntilIdle = draft.deferUntilIdle; review = draft.review; operationID = draft.operationID
            }
            if sourceAccountID.isEmpty {
                sourceAccountID = appState.metadata.preferredAccountID(for: runner) ?? appState.github.selectedAccount?.id ?? ""
            }
        }
        .onDisappear {
            appState.managementDrafts.save(MigrationDraft(sourceAccountID: sourceAccountID, destinationGroupName: destinationGroupName, deferUntilIdle: deferUntilIdle, review: review, operationID: operationID), for: draftRunner)
        }
        .sheet(isPresented: $showReview) {
            if let review { reviewSheet(review) }
        }
    }

    private func prepare() async {
        guard let sourceAccount, let destinationAccount = appState.github.selectedAccount,
              let target = appState.github.selectedTarget else { return }
        reviewing = true
        failure = nil
        defer { reviewing = false }
        do {
            review = try await appState.prepareRegistrationMigration(
                for: runner.id, sourceAccount: sourceAccount,
                destinationAccount: destinationAccount, destinationTarget: target,
                destinationGroupName: destinationGroupName.isEmpty ? nil : destinationGroupName
            )
            showReview = true
        } catch {
            failure = SecretRedactor.redact(error.localizedDescription)
        }
    }

    private func reviewSheet(_ request: RunnerRegistrationTransitionRequest) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review registration move").font(.title2.bold())
            Text(runner.displayName).fontWeight(.semibold)
            Text("From · \(runner.registration?.repositoryDisplayName ?? "Unavailable") using \(request.sourceAccount.login)")
            Text("To · \(request.destination.target.displayName) using \(request.destination.account.login)")
            Text("Installation · \(runner.directoryURL.path)").textSelection(.enabled)
            Text("Work directory · \(request.destination.workDirectory)")
            Text("Custom labels · \(request.destination.labels.joined(separator: ", "))")
            Text("The service will stop while registration is removed from the source and created at the destination. Local files and the reviewed service policy are retained. A failed move reports recovery steps.")
                .foregroundStyle(.secondary)
            Toggle("Apply after the current job finishes", isOn: $deferUntilIdle)
            HStack {
                Button("Cancel") { showReview = false }
                Spacer()
                Button("Apply registration move") {
                    submit(request)
                    showReview = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .runnerManagementSheet(width: 580)
    }
    private func submit(_ request: RunnerRegistrationTransitionRequest) {
        operationID = appState.submitRegistrationMigration(for: runner.id, request: request, deferUntilIdle: deferUntilIdle)
        failure = operationID == nil ? "Another operation owns this runner, or the target changed. Refresh and review the move again." : nil
    }

}
