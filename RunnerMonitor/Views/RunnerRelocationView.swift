import SwiftUI

public struct RunnerRelocationView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var draftRunner: Runner
    @State private var destination = ""
    @State private var showReview = false
    @State private var deferUntilIdle = false
    @State private var validationMessage: String?

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
        _draftRunner = State(initialValue: runner)
    }

    private var operations: [RunnerManagementOperation] {
        appState.managementOperations.values.filter {
            $0.plan.title == "Relocate runner installation" && ($0.plan.runnerID == runner.id || resultID($0) == runner.id)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public var body: some View {
        GroupBox("Relocate installation") {
            VStack(alignment: .leading, spacing: 12) {
                TextField("New installation directory", text: $destination, prompt: Text(runner.directoryURL.deletingLastPathComponent().appendingPathComponent("runner-new-name").path))
                    .textFieldStyle(.roundedBorder)
                Text("Choose a new runner directory inside the current discovery root. Contained work files move with the installation; external work directories keep their current location.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Review relocation…") {
                    validationMessage = nil
                    let value = (destination as NSString).expandingTildeInPath
                    guard value.hasPrefix("/") else { validationMessage = "Enter an absolute destination path."; return }
                    showReview = true
                }
                .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                Button("Discard changes") { destination = ""; deferUntilIdle = false; validationMessage = nil }
                    .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                if let validationMessage { Text(validationMessage).foregroundStyle(.orange) }
                ForEach(operations) { operation in
                    VStack(alignment: .leading, spacing: 5) {
                        switch operation.state {
                        case .pending(let reason):
                            Text(reason)
                            Button("Cancel pending relocation") { appState.cancelPendingManagementOperation(operation.id) }
                        case .running(let stage):
                            HStack { ProgressView().controlSize(.small); Text(stage) }
                        case .completed(let result):
                            Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                            ForEach(result.completedSteps, id: \.self) { Text($0).font(.caption) }
                            if let recovery = result.recoveryInstructions { Text(recovery).font(.callout) }
                        case .cancelled:
                            Text("Pending relocation cancelled.")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }.padding(10)
        }
        .onAppear {
            if let draft = appState.managementDrafts.load(RelocationDraft.self, for: runner) {
                destination = draft.destination; deferUntilIdle = draft.deferUntilIdle
            }
        }
        .onDisappear { appState.managementDrafts.save(RelocationDraft(destination: destination, deferUntilIdle: deferUntilIdle), for: draftRunner) }
        .sheet(isPresented: $showReview) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Review runner relocation").font(.title2.bold())
                Text(runner.displayName).fontWeight(.semibold)
                Text("Current directory").foregroundStyle(.secondary)
                Text(runner.directoryURL.path).textSelection(.enabled)
                Text("Destination").foregroundStyle(.secondary)
                Text((destination as NSString).expandingTildeInPath).textSelection(.enabled)
                Text("Registration stays with the same GitHub target. The service is stopped before movement and restored to its prior running or stopped state. Configuration backups are retained.")
                Text("Work directory · \(runner.registration?.workFolder ?? "Unavailable")")
                Toggle("Apply after the current job finishes", isOn: $deferUntilIdle)
                HStack {
                    Button("Cancel") { showReview = false }
                    Spacer()
                    Button("Relocate runner") {
                        let url = URL(fileURLWithPath: (destination as NSString).expandingTildeInPath)
                        if appState.submitRunnerRelocation(for: runner.id, destinationURL: url, deferUntilIdle: deferUntilIdle) == nil {
                            validationMessage = "The source or destination is reserved by another service action. Try again when it finishes."
                        }
                        showReview = false
                    }.buttonStyle(.borderedProminent)
                }
            }
            .runnerManagementSheet(width: 560)
        }
    }

    private func resultID(_ operation: RunnerManagementOperation) -> String? {
        if case .completed(let result) = operation.state { return result.resultingRunnerID }
        return nil
    }
}
