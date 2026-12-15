import AppKit
import SwiftUI

@MainActor
enum RunnerWindowSizing {
    static var preferredContentHeight: CGFloat {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return min(600, max(180, (screen?.visibleFrame.height ?? 760) - 160))
    }
}

/// Uses the prototype's split-view runner list with shared production app state.
public struct RunnerManagementView: View {
    public static let windowID = "runner-management"
    @Bindable var appState: AppState
    @State private var showingInstallation = false

    public init(appState: AppState) { self.appState = appState }

    private var selectedRunner: Runner? {
        appState.runners.first { $0.id == appState.selectedManagementRunnerID }
    }

    public var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Runner Monitor")
                    .font(.title2.bold())
                Picker("Destination", selection: $appState.managementDestination) {
                    Text("Manage Runners").tag(ManagementDestination.runners)
                    Text("App Settings").tag(ManagementDestination.settings)
                }
                .pickerStyle(.segmented)

                if appState.managementDestination == .runners {
                    List(appState.runners, selection: $appState.selectedManagementRunnerID) { runner in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(runner.displayName).fontWeight(.medium)
                            Label(runner.status.displayTitle, systemImage: runner.status.symbolName)
                                .foregroundStyle(statusColor(for: runner.status))
                            Text(runner.registration?.repositoryDisplayName ?? runner.directoryName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 7)
                        .tag(runner.id)
                    }
                    .accessibilityLabel("Local runners")
                    Button("Add Runner…") { showingInstallation = true }
                    Button("Refresh runner status") { appState.triggerImmediateRefresh() }
                } else {
                    Text("Preferences apply across all local runners.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding(16)
            .frame(minWidth: 270, idealWidth: 300, maxWidth: 380)

            Group {
                if appState.managementDestination == .settings {
                    SettingsView(appState: appState)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if let runner = selectedRunner {
                                Text(runner.displayName).font(.largeTitle.bold())
                                Label(runner.status.displayTitle, systemImage: runner.status.symbolName)
                                    .foregroundStyle(statusColor(for: runner.status))
                                Text(runner.statusExplanation).foregroundStyle(.secondary)
                                GroupBox("Runner installation") {
                                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                                        detail("Registration", runner.registration?.repositoryDisplayName ?? "Incomplete")
                                        detail("Directory", runner.directoryURL.path)
                                        detail("Work directory", runner.registration?.workFolder ?? "Unavailable")
                                        if let pid = runner.displayPID { detail("Process ID", String(pid)) }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                }
                                RunnerRegistrationMigrationView(appState: appState, runner: runner)
                                    .id("migration-" + runner.id)
                                RunnerMetadataEditorView(appState: appState, runner: runner).id("metadata-\(runner.id)")
                                RunnerRelocationView(appState: appState, runner: runner)
                                    .id("relocation-" + runner.id)
                                RunnerRemovalView(appState: appState, runner: runner)
                                    .id("removal-" + runner.id)
                                RunnerRegistrationEditorView(appState: appState, runner: runner)
                                    .id("registration-" + runner.id)
                                RunnerSupervisionEditorView(appState: appState, runner: runner)
                                    .id(runner.id)
                                RunnerRow(
                                    runner: runner,
                                    isRestarting: appState.serviceActionRunnerIDs.contains(runner.id),
                                    serviceActionResult: appState.serviceActionResults[runner.id],
                                    restartAllResult: appState.restartAllResults[runner.id],
                                    onRestart: { Task { await appState.restartRunner(runner.id) } },
                                    onSelect: {}
                                )
                            } else {
                                Text("Manage Runners").font(.largeTitle.bold())
                                Text(appState.runners.isEmpty ? "No local runners discovered. Choose the discovery root in App Settings." : "Select a runner to inspect its installation and service health.")
                                    .foregroundStyle(.secondary)
                            }
                            RunnerInstallationHistoryView(appState: appState)
                            GitHubManagementView(state: appState.github, runner: selectedRunner)
                            ServiceSupervisionView(appState: appState)
                            RunnerManagementHistoryView(appState: appState)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 480)
        .task {
            if appState.runners.isEmpty { await appState.performRefresh() }
            reconcileSelection()
        }
        .sheet(isPresented: $showingInstallation) { RunnerInstallationView(appState: appState) }
        .onChange(of: appState.runners.map(\.id)) { _, _ in reconcileSelection() }
    }

    private func detail(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func reconcileSelection() {
        if selectedRunner == nil { appState.selectedManagementRunnerID = appState.runners.first?.id }
    }
}

public struct ServiceSupervisionView: View {
    @Bindable var appState: AppState
    @State private var showConfirmation = false

    public init(appState: AppState) { self.appState = appState }

    public var body: some View {
        GroupBox("Service Supervision Setup") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Review automatic recovery for all discovered runners.")
                    .foregroundStyle(.secondary)
                switch appState.setupPlanScanState {
                case .idle:
                    Text("Refresh the setup plan to inspect service supervision.")
                case .scanning:
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Inspecting runner services…")
                    }
                case .completed:
                    if let date = appState.lastSetupPlanRefreshAt {
                        Text("Plan refreshed \(date.formatted(date: .omitted, time: .standard)) · \(appState.setupPlanItems.count) runners")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if appState.setupPlanItems.isEmpty { Text("No runner directories discovered for service supervision.") }
                case .failed(let reason):
                    Label("Setup inspection failed", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(reason).textSelection(.enabled)
                }
                ForEach(appState.setupPlanItems) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.runnerName).fontWeight(.semibold)
                        Text(item.action.rawValue).foregroundStyle(item.action == .none ? .green : .orange)
                        Text(item.explanation).font(.callout).foregroundStyle(.secondary)
                        if let result = appState.setupActionResults[item.id] {
                            Text(result.message).font(.callout).fontWeight(.medium)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                HStack {
                    Button("Refresh Setup Plan") { appState.refreshSetupPlan() }
                        .disabled(appState.isApplyingSupervisionSetup)
                    Button("Configure & Start LaunchAgents…") { showConfirmation = true }
                        .disabled(appState.isApplyingSupervisionSetup || appState.setupPlanScanState != .completed || appState.setupPlanItems.isEmpty || appState.setupPlanItems.allSatisfy { $0.action == .skipNotConfigured })
                    if appState.isApplyingSupervisionSetup {
                        ProgressView().controlSize(.small)
                        Text("Configuring supervision…")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .task(id: appState.discoveryRootPath) { await appState.performSetupPlanRefresh() }
        .alert("Configure LaunchAgent Supervision?", isPresented: $showConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Apply & Start Services") { Task { await appState.applyServiceSupervisionSetup() } }
        } message: {
            Text("This backs up existing LaunchAgent files, configures RunAtLoad, KeepAlive, and a 30-second throttle, and starts eligible services. launchd can then recover them when Runner Monitor is closed.")
        }
    }
}
