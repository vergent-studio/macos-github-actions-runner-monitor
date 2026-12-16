import SwiftUI

public struct RunnerSupervisionEditorView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var draftRunner: Runner
    @State private var settings: RunnerSupervisionSettings
    @State private var showReview = false
    @State private var deferUntilIdle = false
    @State private var submissionFailure: String?

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
        _draftRunner = State(initialValue: runner)
        _settings = State(initialValue: RunnerSupervisionSettings(runner: runner))
    }

    private var operations: [RunnerManagementOperation] {
        appState.managementOperations.values
            .filter { $0.plan.runnerID == runner.id && $0.plan.title == "Update service supervision" }
            .sorted { $0.plan.createdAt > $1.plan.createdAt }
    }

    public var body: some View {
        GroupBox("Service supervision and startup") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Start the runner service at login", isOn: $settings.runAtLoad)
                Toggle("Keep the runner service running", isOn: $settings.keepAlive)
                Stepper("Restart throttle · \(settings.throttleInterval) seconds", value: $settings.throttleInterval, in: 1...300)
                Toggle("Run the service after applying", isOn: $settings.shouldBeRunning)
                HStack {
                    Button("Review changes…") { submissionFailure = nil; showReview = true }
                        .disabled(appState.serviceActionRunnerIDs.contains(runner.id))
                    Button("Discard changes") { settings = RunnerSupervisionSettings(runner: runner); deferUntilIdle = false }
                }
                if let submissionFailure { Text(submissionFailure).foregroundStyle(.orange) }
                ForEach(operations) { operation in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(operation.plan.title).fontWeight(.medium)
                        switch operation.state {
                        case .pending(let reason):
                            Text(reason).foregroundStyle(.secondary)
                            Button("Cancel pending change") { appState.cancelPendingManagementOperation(operation.id) }
                        case .running(let stage):
                            HStack { ProgressView().controlSize(.small); Text(stage) }
                        case .completed(let result):
                            Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                            ForEach(result.completedSteps, id: \.self) { Text($0).font(.caption) }
                            if let instructions = result.recoveryInstructions { Text(instructions).font(.callout) }
                        case .cancelled:
                            Text("Pending change cancelled.").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(10)
        }
        .onAppear {
            if let draft = appState.managementDrafts.load(SupervisionDraft.self, for: runner) {
                settings = draft.settings; deferUntilIdle = draft.deferUntilIdle
            }
        }
        .onDisappear { appState.managementDrafts.save(SupervisionDraft(settings: settings, deferUntilIdle: deferUntilIdle), for: draftRunner) }
        .sheet(isPresented: $showReview) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Review supervision changes").font(.title2.bold())
                Text(runner.displayName).fontWeight(.semibold)
                Text("LaunchAgent · \(runner.serviceConfig?.serviceName ?? "Unavailable")")
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 10) {
                    GridRow { Text("Setting"); Text("Current"); Text("Requested") }.fontWeight(.semibold)
                    row("Start at login", runner.serviceConfig?.runAtLoad == true, settings.runAtLoad)
                    row("Keep running", runner.serviceConfig?.keepAlive == true, settings.keepAlive)
                    GridRow { Text("Throttle"); Text("\(runner.serviceConfig?.throttleInterval ?? 30)s"); Text("\(settings.throttleInterval)s") }
                    row("Service running", runner.servicePID != nil, settings.shouldBeRunning)
                }
                Text("Applying changes may stop and reload this runner’s LaunchAgent. Existing configuration is backed up before editing.")
                    .foregroundStyle(.secondary)
                Toggle("Apply after the current job finishes", isOn: $deferUntilIdle)
                Text("Pending changes last while Runner Monitor is running and can be cancelled before they start.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel") { showReview = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Apply reviewed changes") {
                        let submitted = appState.submitSupervisionChange(for: runner.id, settings: settings, deferUntilIdle: deferUntilIdle)
                        if submitted == nil { submissionFailure = "Another service action is already in progress. Review and try again after it finishes." }
                        showReview = false
                    }.buttonStyle(.borderedProminent)
                }
            }
            .runnerManagementSheet(width: 540)
        }
    }

    private func row(_ title: String, _ before: Bool, _ after: Bool) -> some View {
        GridRow { Text(title); Text(before ? "On" : "Off"); Text(after ? "On" : "Off") }
    }
}
