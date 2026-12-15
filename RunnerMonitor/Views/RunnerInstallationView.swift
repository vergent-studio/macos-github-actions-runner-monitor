import SwiftUI

/// The add flow binds reviewed values to one account and target before it submits an operation.
public struct RunnerInstallationView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var installationPath = ""
    @State private var workDirectory = "_work"
    @State private var labels = ""
    @State private var group = ""
    @State private var includeDefaultLabels = true
    @State private var settings = RunnerSupervisionSettings(runAtLoad: true, keepAlive: true, throttleInterval: 30, shouldBeRunning: true)
    @State private var reviewed: RunnerInstallationRequest?
    @State private var operationID: UUID?
    @State private var validationMessage: String?
    @State private var isReviewing = false

    public init(appState: AppState) { self.appState = appState }

    private var operation: RunnerManagementOperation? { operationID.flatMap { appState.managementOperations[$0] } }
    private var isExecuting: Bool { operation.map { !$0.state.isFinished } ?? false }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Add Runner").font(.title.bold())
                Spacer()
                Button("Close") { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if reviewed == nil {
                        GitHubManagementView(state: appState.github, runner: nil)
                        GroupBox("Runner configuration") {
                            Form {
                                TextField("Runner name", text: $name)
                                TextField("Installation directory", text: $installationPath)
                                TextField("Work directory", text: $workDirectory)
                                TextField("Custom labels, separated by commas", text: $labels)
                                Toggle("Include standard self-hosted, macOS and architecture labels", isOn: $includeDefaultLabels)
                                if appState.github.selectedTarget?.scope == .organization {
                                    Picker("Runner group", selection: $group) {
                                        Text("Default group").tag("")
                                        ForEach(appState.github.inventory?.groups ?? []) { Text($0.name).tag($0.name) }
                                    }
                                }
                                Toggle("Start the runner service at login", isOn: $settings.runAtLoad)
                                Toggle("Keep the runner service running", isOn: $settings.keepAlive)
                                Stepper("Restart throttle · \(settings.throttleInterval) seconds", value: $settings.throttleInterval, in: 1...300)
                                Toggle("Run the service after installation", isOn: $settings.shouldBeRunning)
                            }.padding(10)
                        }
                        Text("Use a new runner-* directory directly inside the discovery root. A work directory can be relative to the installation or a dedicated absolute path.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button(isReviewing ? "Reviewing installation…" : "Review installation…") { Task { await review() } }
                            .disabled(isReviewing)
                            .buttonStyle(.borderedProminent)
                    } else if let reviewed {
                        reviewDetails(reviewed)
                        if operationID == nil {
                            HStack {
                                Button("Back to configuration") { self.reviewed = nil }
                                Button("Install reviewed runner") { submit(reviewed) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    if let message = validationMessage {
                        Text(message).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if let operation { operationDetails(operation) }
                }
                .disabled(isExecuting && operationID == nil)
            }
            Text("Installation runs while Runner Monitor is open. You can cancel before execution starts. After execution begins, closing this window keeps the operation running; its stages and result remain in runner management.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: RunnerWindowSizing.preferredContentWidth(760), height: RunnerWindowSizing.preferredContentHeight)
        .onAppear {
            if installationPath.isEmpty {
                installationPath = URL(fileURLWithPath: (appState.discoveryRootPath as NSString).expandingTildeInPath).appendingPathComponent("runner-new").path
            }
        }
    }

    private func reviewDetails(_ request: RunnerInstallationRequest) -> some View {
        GroupBox("Review installation") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Account · \(request.configuration.account.login) @ \(request.configuration.account.host)")
                Text("Target · \(request.configuration.target.displayName)")
                Text("Runner · \(request.configuration.name)")
                Text("Installation · \(request.directoryURL.path)")
                Text("Work directory · \(request.configuration.workDirectory)")
                Text("Custom labels · \(request.configuration.labels.joined(separator: ", "))")
                Text("Standard labels · \(request.configuration.includeDefaultLabels ? "Included" : "Omitted")")
                Text("Group · \(request.configuration.groupName ?? "Default")")
                Text("Architecture · \(request.architecture)")
                Text("Start at login · \(request.supervision.runAtLoad ? "On" : "Off")")
                Text("Keep running · \(request.supervision.keepAlive ? "On" : "Off")")
                Text("Throttle · \(request.supervision.throttleInterval) seconds")
                Text("Service after installation · \(request.supervision.shouldBeRunning ? "Running" : "Stopped")")
                Text("This downloads an official runner package, registers a new runner with the selected target, and installs its LaunchAgent. Partial installations and registrations are retained for inspection and retry.")
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
    }

    @ViewBuilder
    private func operationDetails(_ operation: RunnerManagementOperation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch operation.state {
            case .pending(let message):
                Text(message)
                Button("Cancel pending installation") { appState.cancelPendingManagementOperation(operation.id) }
            case .running(let stage):
                HStack { ProgressView().controlSize(.small); Text(stage) }
            case .completed(let result):
                Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                ForEach(result.completedSteps, id: \.self) { Text($0).font(.callout) }
                if let instructions = result.recoveryInstructions { Text(instructions).font(.callout) }
                if !result.succeeded, let reviewed { Button("Retry reviewed installation") { submit(reviewed) } }
            case .cancelled:
                Text("Installation cancelled before execution.")
                if let reviewed { Button("Retry reviewed installation") { submit(reviewed) } }
            }
        }
        .textSelection(.enabled)
    }

    private func review() async {
        isReviewing = true
        defer { isReviewing = false }
        guard let account = appState.github.selectedAccount, let target = appState.github.selectedTarget else {
            validationMessage = "Select a GitHub account and registration target first."
            return
        }
        let configuration = RunnerRegistrationConfiguration(account: account, target: target, name: name.trimmingCharacters(in: .whitespacesAndNewlines), workDirectory: workDirectory, labels: labels.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, groupName: target.scope == .organization && !group.isEmpty ? group : nil, includeDefaultLabels: includeDefaultLabels)
        let request = RunnerInstallationRequest(directoryURL: URL(fileURLWithPath: (installationPath as NSString).expandingTildeInPath), configuration: configuration, supervision: settings)
        do {
            let root = URL(fileURLWithPath: (appState.discoveryRootPath as NSString).expandingTildeInPath)
            try await Task.detached(priority: .userInitiated) { try RunnerInstallationOperation.validate(request, root: root) }.value
            validationMessage = nil
            reviewed = request
        } catch {
            validationMessage = SecretRedactor.redact(error.localizedDescription)
        }
    }

    private func submit(_ request: RunnerInstallationRequest) {
        operationID = appState.submitRunnerInstallation(request)
        validationMessage = operationID == nil ? "Another operation already owns this installation directory. Wait for it to finish and retry." : nil
    }
}

public struct RunnerInstallationHistoryView: View {
    @Bindable var appState: AppState
    public init(appState: AppState) { self.appState = appState }
    public var body: some View {
        let operations = appState.managementOperations.values.filter { !$0.plan.requiresExistingRunner }.sorted { $0.id.uuidString < $1.id.uuidString }
        if !operations.isEmpty {
            GroupBox("Runner installations") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(operations) { operation in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(operation.plan.title).fontWeight(.medium)
                            Text(operation.plan.directoryURL.path).font(.caption).textSelection(.enabled)
                            switch operation.state {
                            case .pending(let message):
                                Text(message)
                                Button("Cancel pending installation") { appState.cancelPendingManagementOperation(operation.id) }
                            case .running(let stage): HStack { ProgressView().controlSize(.small); Text(stage) }
                            case .completed(let result):
                                Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                                if let instructions = result.recoveryInstructions { Text(instructions).font(.callout) }
                            case .cancelled: Text("Installation cancelled before execution.")
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
        }
    }
}
