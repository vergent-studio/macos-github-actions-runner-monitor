import SwiftUI

public struct RunnerMetadataEditorView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var draftRunner: Runner
    @State private var labels = ""
    @State private var groupID: Int?
    @State private var review: RunnerMetadataReview?
    @State private var submissionError: String?

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
        _draftRunner = State(initialValue: runner)
    }

    private var snapshot: RunnerMetadataSnapshot? { appState.metadata.snapshots[runner.id] }
    private var accountID: String { snapshot?.account.id ?? "" }
    private var operations: [RunnerManagementOperation] {
        appState.managementOperations.values.filter { $0.plan.runnerID == runner.id && $0.plan.title == "Update runner labels, group, and management account" }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public var body: some View {
        GroupBox("Runner labels, group, and management account") {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Management account", selection: Binding(
                    get: { accountID },
                    set: { id in
                        guard let account = appState.github.accounts.first(where: { $0.id == id }) else { return }
                        Task { await load(account: account) }
                    }
                )) {
                    Text("Choose a connected account").tag("")
                    ForEach(appState.github.accounts.filter { $0.host == GitHubRunnerTarget.fromRegistrationURL(runner.registration?.gitHubUrl)?.host }) { account in
                        Text("\(account.login) · \(account.host)").tag(account.id)
                    }
                }
                .disabled(appState.metadata.loadStates[runner.id] == .loading)
                switch appState.metadata.loadStates[runner.id] ?? .idle {
                case .idle: Text("Load the runner’s current registration to edit its metadata.").foregroundStyle(.secondary)
                case .loading: HStack { ProgressView().controlSize(.small); Text("Reading current GitHub metadata…") }
                case .failed(let message): Text(message).foregroundStyle(.orange).textSelection(.enabled)
                case .loaded:
                    if let snapshot {
                        Text("Registration · \(snapshot.target.displayName) · ID \(snapshot.runner.id)").foregroundStyle(.secondary)
                        Text("System labels · \(snapshot.runner.labels.filter { !$0.isCustom }.map(\.name).joined(separator: ", "))")
                            .font(.callout).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Custom labels").font(.callout)
                            TextField("Labels separated by commas", text: $labels)
                                .labelsHidden().textFieldStyle(.roundedBorder)
                            Text("Separate labels with commas. System labels are preserved.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if snapshot.target.scope == .organization && snapshot.groupMessage == nil {
                            Picker("Runner group", selection: $groupID) {
                                Text("Keep existing group").tag(snapshot.groupID)
                                ForEach(snapshot.groups.filter { !$0.inherited }) { group in Text(group.name).tag(Optional(group.id)) }
                            }
                        } else {
                            Text(snapshot.groupMessage ?? "This target does not support editable runner groups.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Label, group, and management-account updates use GitHub metadata operations. The runner service continues running while they are applied.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Review metadata changes…") {
                                submissionError = nil
                                review = RunnerMetadataReview(snapshot: snapshot, customLabels: labels.split(separator: ",", omittingEmptySubsequences: true).map(String.init), groupID: groupID)
                            }
                            .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                            Button("Discard changes") { populate(snapshot) }
                        }
                    }
                }
                Button("Reload current metadata") { Task { await load(account: snapshot?.account) } }
                    .disabled(appState.metadata.loadStates[runner.id] == .loading)
                if let submissionError { Text(submissionError).foregroundStyle(.orange) }
                ForEach(operations) { operation in
                    VStack(alignment: .leading, spacing: 5) {
                        switch operation.state {
                        case .pending(let message): Text(message)
                        case .running(let message): HStack { ProgressView().controlSize(.small); Text(message) }
                        case .completed(let result):
                            Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                            ForEach(result.completedSteps, id: \.self) { Text($0).font(.caption) }
                            if let instructions = result.recoveryInstructions { Text(instructions).font(.callout) }
                        case .cancelled: Text("Metadata change cancelled.")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .task(id: runner.id) {
            if appState.github.accounts.isEmpty { await appState.github.refreshAccounts() }
            let draft = appState.managementDrafts.load(MetadataDraft.self, for: runner)
            await load(account: appState.github.accounts.first { $0.id == draft?.accountID })
            guard !Task.isCancelled else { return }
            if let draft { labels = draft.labels; groupID = draft.groupID }
        }
        .onDisappear { appState.managementDrafts.save(MetadataDraft(labels: labels, groupID: groupID, accountID: snapshot?.account.id), for: draftRunner) }
        .sheet(isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } })) {
            if let review {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Review runner metadata").font(.title2.bold())
                    Text(runner.displayName).fontWeight(.semibold)
                    Text("Target · \(review.snapshot.target.displayName)")
                    Text("Account · \(review.snapshot.savedAccountID ?? review.snapshot.account.id) → \(review.snapshot.account.id)")
                    Text("Custom labels · \(review.snapshot.customLabels.joined(separator: ", ")) → \(review.customLabels.joined(separator: ", "))")
                    if review.groupID != review.snapshot.groupID {
                        Text("Group · \(groupName(review.snapshot.groupID, in: review.snapshot)) → \(groupName(review.groupID, in: review.snapshot))")
                    }
                    Text("GitHub access and current metadata are rechecked before applying. The result is verified before the selected management account is saved.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Cancel") { self.review = nil }.keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("Apply reviewed metadata") {
                            if appState.submitMetadataChange(for: runner.id, review: review) == nil {
                                submissionError = "The runner changed or another service action is in progress. Reload metadata and try again."
                            }
                            self.review = nil
                        }.buttonStyle(.borderedProminent)
                    }
                }
                .runnerManagementSheet(width: 560)
            }
        }
    }

    private func load(account: GitHubAccount? = nil) async {
        if appState.github.accounts.isEmpty { await appState.github.refreshAccounts() }
        await appState.loadRunnerMetadata(for: runner.id, account: account)
        if let snapshot { populate(snapshot) }
    }

    private func populate(_ snapshot: RunnerMetadataSnapshot) {
        labels = snapshot.customLabels.joined(separator: ", ")
        groupID = snapshot.groupID
    }

    private func groupName(_ id: Int?, in snapshot: RunnerMetadataSnapshot) -> String {
        snapshot.groups.first { $0.id == id }?.name ?? "Current group"
    }
}
