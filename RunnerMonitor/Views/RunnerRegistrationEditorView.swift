import SwiftUI

public struct RunnerRegistrationEditorView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var draftRunner: Runner
    @State private var name = ""
    @State private var workDirectory = ""
    @State private var accountID = ""
    @State private var review: RunnerRegistrationTransitionRequest?
    @State private var recoveryRequest: RunnerRegistrationTransitionRequest?
    @State private var isRecoveryReview = false
    @State private var submittedRequest: RunnerRegistrationTransitionRequest?
    @State private var submittedOperationID: UUID?
    @State private var isPreparing = false
    @State private var error: String?
    @State private var deferUntilIdle = false
    @State private var keepOriginalWorkFiles = false

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
        _draftRunner = State(initialValue: runner)
    }

    private var accounts: [GitHubAccount] {
        appState.github.accounts.filter { $0.host == GitHubRunnerTarget.fromRegistrationURL(runner.registration?.gitHubUrl)?.host }
    }
    private var submittedState: RunnerManagementOperationState? {
        submittedOperationID.flatMap { appState.managementOperations[$0]?.state }
    }
    private var selectedAccount: GitHubAccount? { accounts.first { $0.id == accountID } }
    private var changesWorkDirectory: Bool {
        review?.destination.workDirectory != (review?.expectedSourceRegistration?.workFolder ?? runner.registration?.workFolder ?? "_work")
    }

    private var hasReviewedChanges: Bool {
        guard let review, let source = review.expectedSourceRegistration else { return true }
        return review.destination.name != source.agentName || review.destination.workDirectory != (source.workFolder ?? "_work")
    }

    public var body: some View {
        GroupBox("Runner name and work directory") {
            VStack(alignment: .leading, spacing: 12) {
                if runner.registration != nil {
                    Picker("Management account", selection: $accountID) {
                        Text("Choose a connected account").tag("")
                        ForEach(accounts) { Text("\($0.login) · \($0.host)").tag($0.id) }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Runner name").font(.callout)
                        TextField("Runner name", text: $name)
                            .labelsHidden().textFieldStyle(.roundedBorder).disabled(recoveryRequest != nil)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Work directory").font(.callout)
                        TextField("Work directory", text: $workDirectory)
                            .labelsHidden().textFieldStyle(.roundedBorder).disabled(recoveryRequest != nil)
                    }
                    Text("Use a dedicated work directory. A relative path is resolved inside this runner installation. Existing work files stay at their original path.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Review name and work changes…") { Task { await prepareReview() } }
                            .disabled(recoveryRequest != nil || selectedAccount == nil || isPreparing || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || workDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appState.serviceActionRunnerIDs.contains(runner.id))
                        Button("Discard changes") { populate() }.disabled(isPreparing)
                        if isPreparing { ProgressView().controlSize(.small) }
                    }
                } else {
                    Text("This installation has no local registration. Resume its recorded transition with the same settings or repair its registration before editing.")
                        .foregroundStyle(.secondary)
                }
                if let submittedState {
                    switch submittedState {
                    case .pending(let reason):
                        Text(reason).foregroundStyle(.secondary)
                        if let submittedOperationID {
                            Button("Cancel pending registration change") { appState.cancelPendingManagementOperation(submittedOperationID) }
                        }
                    case .running(let stage):
                        HStack { ProgressView().controlSize(.small); Text(stage) }
                    case .completed(let result):
                        Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                        if let recovery = result.recoveryInstructions { Text(recovery).font(.callout).textSelection(.enabled) }
                    case .cancelled:
                        Text("Pending registration change cancelled.").foregroundStyle(.secondary)
                    }
                }
                if let recoveryRequest {
                    Button("Review and resume saved registration change…") {
                        isRecoveryReview = true
                        keepOriginalWorkFiles = false
                        review = recoveryRequest
                    }
                    .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                }
                if let submittedRequest, let operationID = submittedOperationID,
                   case .completed(let result) = appState.managementOperations[operationID]?.state, !result.succeeded {
                    Button("Retry the same reviewed registration change") { submit(submittedRequest) }
                        .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                }
                if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .task(id: runner.id) {
            if let draft = appState.managementDrafts.load(RegistrationDraft.self, for: runner) {
                name = draft.name; workDirectory = draft.workDirectory; accountID = draft.accountID
                deferUntilIdle = draft.deferUntilIdle; submittedRequest = draft.submittedRequest; submittedOperationID = draft.submittedOperationID
            } else { populate() }
            if appState.github.accounts.isEmpty { await appState.github.refreshAccounts() }
            if accountID.isEmpty { accountID = accounts.first?.id ?? "" }
            do { recoveryRequest = try await appState.retainedRegistrationChange(for: runner.id) }
            catch { self.error = error.localizedDescription }
        }
        .onDisappear {
            appState.managementDrafts.save(RegistrationDraft(name: name, workDirectory: workDirectory, accountID: accountID, deferUntilIdle: deferUntilIdle, submittedRequest: submittedRequest, submittedOperationID: submittedOperationID), for: draftRunner)
        }
        .onChange(of: submittedState) { _, state in
            guard case .completed(let result) = state else { return }
            if result.succeeded {
                populate()
                submittedRequest = nil
            }
            Task {
                do { recoveryRequest = try await appState.retainedRegistrationChange(for: runner.id) }
                catch { self.error = error.localizedDescription }
            }
        }
        .sheet(isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
            if let review {
                VStack(alignment: .leading, spacing: 14) {
                    Text(isRecoveryReview ? "Resume saved registration change" : "Review runner name and work directory").font(.title2.bold())
                    if isRecoveryReview {
                        Text("Resume the saved destination and service policy. Current local and GitHub registration state will be checked before continuing; completed registration steps are not repeated.")
                            .foregroundStyle(.secondary)
                    }
                    Text("Registration target · \(review.destination.target.displayName)")
                    Text("Authorized account · \(review.sourceAccount.login) · \(review.sourceAccount.host)")
                    Text("Name · \(review.expectedSourceRegistration?.agentName ?? (isRecoveryReview ? "recorded source" : runner.displayName)) → \(review.destination.name)")
                    Text("Work directory · \(review.expectedSourceRegistration?.workFolder ?? (isRecoveryReview ? "recorded source" : "_work")) → \(review.destination.workDirectory)")
                    if review.sourceAccount.id != review.destination.account.id {
                        Text("Destination account · \(review.destination.account.login) · \(review.destination.account.host)")
                    }
                    Text("Custom labels · \(review.destination.labels.joined(separator: ", "))")
                    if let group = review.destination.groupName { Text("Preserved runner group · \(group)") }
                    Text("Preserved service policy · start at login: \(review.supervision.runAtLoad ? "yes" : "no"), automatic restart: \(review.supervision.keepAlive ? "yes" : "no"), throttle: \(review.supervision.throttleInterval)s")
                        .font(.callout)
                    if isRecoveryReview {
                        Text("Only the remaining steps of the saved registration and service transition will run. Existing work files remain in place.")
                            .foregroundStyle(.secondary)
                    } else if hasReviewedChanges {
                        Text("The current registration and LaunchAgent are removed and configured again using the official runner tools. The target, labels, group, and service policy are preserved. GitHub assigns a new registration identity.")
                            .foregroundStyle(.secondary)
                        Text(review.supervision.shouldBeRunning ? "The runner will restart and must report fresh readiness before success." : "The runner will remain intentionally stopped after configuration.")
                    } else {
                        Text("The name and work directory are unchanged. Saving unchanged settings does not interrupt the service or replace the registration.")
                            .foregroundStyle(.secondary)
                    }
                    if changesWorkDirectory {
                        Toggle("Keep all existing work files at their original path and use an empty new work directory", isOn: $keepOriginalWorkFiles)
                        Text("Files are not moved or deleted. A nonempty, shared, or unsafe new work path is refused.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Wait until the current job finishes", isOn: $deferUntilIdle)
                    Text("Local activity, GitHub access, name collisions, and registration identity are checked again before interruption. Recovery details appear in operation history if a step fails.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel") { self.review = nil }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("Apply reviewed changes") {
                            submit(review)
                            self.review = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(changesWorkDirectory && !keepOriginalWorkFiles)
                    }
                }
                .runnerManagementSheet(width: 600)
            }
        }
    }

    private func submit(_ request: RunnerRegistrationTransitionRequest) {
        if let operationID = appState.submitRegistrationChange(for: runner.id, request: request, deferUntilIdle: deferUntilIdle) {
            submittedRequest = request
            submittedOperationID = operationID
            error = nil
        } else {
            error = "The runner changed or another service action is in progress. Refresh and review again."
        }
    }

    private func populate() {
        draftRunner = runner
        name = runner.registration?.agentName ?? ""
        workDirectory = runner.registration?.workFolder ?? "_work"
        error = nil
    }

    private func prepareReview() async {
        guard let selectedAccount else { return }
        isPreparing = true
        error = nil
        defer { isPreparing = false }
        do {
            isRecoveryReview = false
            review = try await appState.prepareRegistrationChange(for: runner.id, account: selectedAccount, name: name, workDirectory: workDirectory)
            keepOriginalWorkFiles = false
            deferUntilIdle = false
        } catch { self.error = error.localizedDescription }
    }
}
