import SwiftUI

/// Live account and registration inventory shared by the add/edit flows.
public struct GitHubManagementView: View {
    @Bindable private var state: GitHubManagementState
    private let runner: Runner?
    @State private var hostname = "github.com"
    @State private var showConnectConfirmation = false

    public init(state: GitHubManagementState, runner: Runner?) {
        self.state = state
        self.runner = runner
    }

    public var body: some View {
        GroupBox("GitHub accounts and registration") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Account", selection: Binding(
                        get: { state.selectedAccount?.id ?? "" },
                        set: { id in Task { await state.selectAccount(state.accounts.first { $0.id == id }) } }
                    )) {
                        Text("Choose an account").tag("")
                        ForEach(state.accounts) { account in
                            Text("\(account.login) · \(account.host)").tag(account.id)
                        }
                    }
                    .disabled(state.isConnecting)
                    Button("Refresh accounts") { Task { await state.refreshAccounts() } }
                        .disabled(state.isConnecting || state.accountState == .loading)
                }
                loadFeedback(state.accountState, emptyMessage: state.accounts.isEmpty ? "No GitHub accounts connected. Connect an account to manage registrations." : nil)

                HStack {
                    TextField("GitHub hostname", text: $hostname)
                        .textFieldStyle(.roundedBorder)
                    if state.isConnecting {
                        ProgressView().controlSize(.small)
                        Button("Cancel sign-in") { state.cancelConnection() }
                    } else {
                        Button("Connect account…") { showConnectConfirmation = true }
                    }
                }
                Text("Organization runner management requires organization administration permission. Account sign-in requests the admin:org OAuth scope and stores the connected credential in macOS Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = state.connectionMessage {
                    Text(message).font(.callout).textSelection(.enabled)
                    if state.isConnecting {
                        Text("Complete the GitHub sign-in using the browser and one-time code shown above.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if state.selectedAccount != nil {
                    Picker("Registration target", selection: Binding(
                        get: { state.selectedTarget?.id ?? "" },
                        set: { id in Task { await state.selectTarget(state.targets.first { $0.id == id }) } }
                    )) {
                        Text("Choose an organization or repository").tag("")
                        ForEach(state.targets) { target in
                            Text("\(target.displayName) · \(target.scope.rawValue)").tag(target.id)
                        }
                    }
                    .disabled(state.targetState == .loading)
                    loadFeedback(state.targetState, emptyMessage: state.targets.isEmpty ? "No accessible organizations or administrable repositories were returned for this account." : nil)
                    loadFeedback(state.inventoryState, emptyMessage: nil)
                    if state.selectedTarget != nil {
                        Button("Refresh registration inventory") {
                            Task { await state.selectTarget(state.selectedTarget) }
                        }
                        .disabled(state.inventoryState == .loading)
                    }
                    if let inventory = state.inventory {
                        if let runner {
                            if let remote = state.registration(for: runner) {
                                registrationDetails(remote, inventory: inventory)
                            } else {
                                Text("This local runner has no matching registration in the selected target. Its target and runner ID must both match.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Text("\(inventory.runners.count) registered runners")
                            .font(.callout).fontWeight(.medium)
                        ForEach(inventory.runners) { remote in
                            HStack {
                                Text(remote.name)
                                Spacer()
                                Text(remote.busy ? "Busy" : remote.status.capitalized).foregroundStyle(.secondary)
                                Text("ID \(remote.id)").font(.caption.monospaced())
                            }
                        }
                        if let message = inventory.groupMessage {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Runner groups · \(inventory.groups.map(\.name).joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .confirmationDialog("Connect a GitHub account?", isPresented: $showConnectConfirmation) {
            Button("Continue to GitHub Sign-In") { state.connectAccount(host: hostname) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("GitHub will ask you to authorize repository access and the admin:org scope needed to manage organization runners. The credential is stored securely in macOS Keychain.")
        }
        .task {
            if state.accountState == .idle { await state.refreshAccounts() }
            await selectRunnerTarget()
        }
        .onChange(of: runner?.id) { _, _ in Task { await selectRunnerTarget() } }
    }

    @ViewBuilder
    private func loadFeedback(_ load: GitHubLoadState, emptyMessage: String?) -> some View {
        switch load {
        case .idle: EmptyView()
        case .loading: HStack { ProgressView().controlSize(.small); Text("Loading GitHub data…") }
        case .loaded:
            if let emptyMessage { Text(emptyMessage).font(.callout).foregroundStyle(.secondary) }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    private func registrationDetails(_ remote: GitHubRemoteRunner, inventory: GitHubRunnerInventory) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Matching registration · \(remote.name)").fontWeight(.semibold)
            Text("System labels · \(remote.labels.filter { !$0.isCustom }.map(\.name).joined(separator: ", "))")
            Text("Custom labels · \(remote.labels.filter(\.isCustom).map(\.name).joined(separator: ", "))")
            if let group = inventory.groups.first(where: { $0.runnerIDs.contains(remote.id) }) {
                Text("Runner group · \(group.name)")
            }
        }
        .font(.callout)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func selectRunnerTarget() async {
        guard let target = GitHubRunnerTarget.fromRegistrationURL(runner?.registration?.gitHubUrl),
              let available = state.targets.first(where: { $0.id == target.id }),
              state.selectedTarget?.id != available.id else { return }
        await state.selectTarget(available)
    }
}
