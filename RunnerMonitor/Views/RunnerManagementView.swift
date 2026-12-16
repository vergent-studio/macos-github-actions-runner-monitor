import AppKit
import SwiftUI

@MainActor
enum RunnerWindowSizing {
    static var preferredContentHeight: CGFloat {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return min(600, max(180, (screen?.visibleFrame.height ?? 760) - 160))
    }
    static func preferredContentWidth(_ proposed: CGFloat) -> CGFloat {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return min(proposed, max(280, (screen?.visibleFrame.width ?? 1040) - 80))
    }

}

/// Uses the prototype's split-view runner list with shared production app state.
public struct RunnerManagementView: View {
    public static let windowID = "runner-management"
    @Bindable var appState: AppState
    @State private var showingInstallation = false
    @State private var configurationPanel = ConfigurationPanel.identity

    private enum ConfigurationPanel: String, CaseIterable {
        case identity = "Name & Work"
        case metadata = "Labels & Group"
        case supervision = "Supervision"
    }

    public init(appState: AppState) { self.appState = appState }

    private var selectedRunner: Runner? {
        appState.runners.first { $0.id == appState.selectedManagementRunnerID }
    }

    public var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Runner Monitor")
                        .font(.title2.bold())
                    Picker("Destination", selection: $appState.managementDestination) {
                        Text("Manage Runners").tag(ManagementDestination.runners)
                        Text("App Settings").tag(ManagementDestination.settings)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                if appState.managementDestination == .runners {
                    List(appState.runners, selection: Binding(get: { appState.selectedManagementRunnerID }, set: {
                        appState.selectedManagementRunnerID = $0
                        if $0 != nil { appState.isFleetMaintenanceSelected = false }
                    })) { runner in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(runner.displayName).fontWeight(.medium)
                            Label(runner.status.displayTitle, systemImage: runner.status.symbolName)
                                .foregroundStyle(statusColor(for: runner.status))
                            Text(runner.registration?.repositoryDisplayName ?? runner.directoryName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .tag(runner.id)
                        .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .contentMargins(.horizontal, 0, for: .scrollContent)
                    .accessibilityLabel("Local runners")
                    Button("Fleet Maintenance") {
                        appState.selectedManagementRunnerID = nil
                        appState.isFleetMaintenanceSelected = true
                    }
                    .fontWeight(appState.isFleetMaintenanceSelected ? .semibold : .regular)
                    Button("Add Runner…") { showingInstallation = true }
                    Button("Refresh runner status") { appState.triggerImmediateRefresh() }
                } else {
                    Text("Preferences apply across all local runners.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(16)
            .frame(minWidth: 270, idealWidth: 300, maxWidth: 380, maxHeight: .infinity, alignment: .topLeading)

            Group {
                if appState.managementDestination == .settings {
                    SettingsView(appState: appState)
                } else if appState.isFleetMaintenanceSelected {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text("Fleet Maintenance").font(.largeTitle.bold())
                            Text("Actions here apply to all discovered runners. Select a runner in the sidebar to maintain only that installation.")
                                .foregroundStyle(.secondary)
                            ServiceSupervisionView(appState: appState)
                        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        Picker("Runner details", selection: $appState.managementSection) {
                            ForEach(ManagementSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding([.horizontal, .top], 24)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                if let runner = selectedRunner {
                                    Text(runner.displayName).font(.largeTitle.bold())
                                    Label(runner.status.displayTitle, systemImage: runner.status.symbolName)
                                        .foregroundStyle(statusColor(for: runner.status))
                                    Text(runner.statusExplanation).foregroundStyle(.secondary)
                                    if appState.managementSection == .configuration {
                                        DisclosureGroup("Installation details") {
                                            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                                                detail("Registration", runner.registration?.repositoryDisplayName ?? "Incomplete")
                                                detail("Directory", runner.directoryURL.path)
                                                detail("Work directory", runner.registration?.workFolder ?? "Unavailable")
                                                if let pid = runner.displayPID { detail("Process ID", String(pid)) }
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(8)
                                        }
                                        Picker("Configuration panel", selection: $configurationPanel) {
                                            ForEach(ConfigurationPanel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                        }
                                        .pickerStyle(.segmented)
                                        .labelsHidden()
                                        switch configurationPanel {
                                        case .identity:
                                            RunnerRegistrationEditorView(appState: appState, runner: runner).id("registration-" + runner.id)
                                        case .metadata:
                                            RunnerMetadataEditorView(appState: appState, runner: runner).id("metadata-\(runner.id)-\(runner.registration?.agentId ?? 0)")
                                        case .supervision:
                                            RunnerSupervisionEditorView(appState: appState, runner: runner).id(runner.id)
                                        }
                                    } else if appState.managementSection == .registration {
                                        GitHubManagementView(state: appState.github, runner: runner)
                                        RunnerRegistrationMigrationView(appState: appState, runner: runner).id("migration-" + runner.id)
                                    } else if appState.managementSection == .maintenance {
                                        ServiceSupervisionView(appState: appState, runnerID: runner.id).id("health-" + runner.id)
                                        RunnerRelocationView(appState: appState, runner: runner).id("relocation-" + runner.id)
                                        DisclosureGroup("Remove this runner") {
                                            RunnerRemovalView(appState: appState, runner: runner).id("removal-" + runner.id)
                                        }
                                    }
                                } else {
                                    Text("Manage Runners").font(.largeTitle.bold())
                                    Text(appState.runners.isEmpty ? "No local runners discovered. Choose the discovery root in App Settings." : "Select a runner to inspect its installation and service health.")
                                        .foregroundStyle(.secondary)
                                }
                                if appState.managementSection == .registration && selectedRunner == nil {
                                    GitHubManagementView(state: appState.github, runner: nil)
                                } else if appState.managementSection == .activity {
                                    RunnerManagementHistoryView(appState: appState)
                                }
                            }
                            .padding(24)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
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
        if selectedRunner == nil && !appState.isFleetMaintenanceSelected { appState.selectedManagementRunnerID = appState.runners.first?.id }
    }
}

public struct ServiceSupervisionView: View {
    @Bindable var appState: AppState
    @State private var showConfirmation = false
    let runnerID: String?
    private var items: [RunnerServiceSetupPlanItem] {
        appState.setupPlanItems.filter { runnerID == nil || $0.id == runnerID }
    }

    public init(appState: AppState, runnerID: String? = nil) {
        self.appState = appState
        self.runnerID = runnerID
    }

    public var body: some View {
        GroupBox("Service Health & Recovery") {
            VStack(alignment: .leading, spacing: 12) {
                Text(runnerID == nil ? "Review and repair services across the fleet." : "Inspect and repair only this runner’s service.")
                    .foregroundStyle(.secondary)
                if let runnerID, let runner = appState.runners.first(where: { $0.id == runnerID }) {
                    Toggle("Automatic recovery for this runner", isOn: Binding(
                        get: { !appState.isAutomaticRecoveryPaused(for: runner) },
                        set: { appState.setAutomaticRecoveryPaused(!$0, for: runner) }))
                    if !appState.automaticRecoveryEnabled {
                        Text("Automatic recovery is paused globally in Fleet Maintenance.").foregroundStyle(.orange)
                    }
                } else if runnerID == nil {
                    Toggle("Automatic recovery for the fleet", isOn: $appState.automaticRecoveryEnabled)
                }
                Text("Stopped runners are repaired automatically while the app is open. Running and disabled services are left alone. After three failed attempts, review the guidance here.")
                    .font(.callout).foregroundStyle(.secondary)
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
                        Text("Plan refreshed \(date.formatted(date: .omitted, time: .standard)) · \(items.count) runners")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if items.isEmpty { Text("No runner directories discovered for service supervision.") }
                case .failed(let reason):
                    Label("Setup inspection failed", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(reason).textSelection(.enabled)
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.runnerName).fontWeight(.semibold)
                        if let runner = appState.runners.first(where: { $0.id == item.id }) {
                            Label(runner.status.displayTitle, systemImage: runner.status.symbolName)
                                .foregroundStyle(statusColor(for: runner.status))
                            Text(runner.statusExplanation).font(.callout)
                        } else {
                            Text("Live status unavailable — refresh runner status.").foregroundStyle(.orange)
                        }
                        if let message = appState.automaticRecoveryMessages[item.id] {
                            Text(message).font(.callout).foregroundStyle(.orange)
                        }
                        Text(item.action.rawValue).foregroundStyle(.secondary)
                        Text(item.explanation).font(.callout).foregroundStyle(.secondary)
                        if let result = appState.setupActionResults[item.id] {
                            Text("Last setup attempt: " + result.message).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button(runnerID == nil ? "Check All Services" : "Check This Service") {
                        Task { await appState.performRefresh(); await appState.performSetupPlanRefresh() }
                    }
                        .disabled(appState.isApplyingSupervisionSetup)
                    Button(runnerID == nil ? "Repair & Start All…" : "Repair & Start This Runner…") { showConfirmation = true }
                        .disabled(appState.isApplyingSupervisionSetup || appState.setupPlanScanState != .completed || items.isEmpty || items.allSatisfy { $0.action == .skipNotConfigured })
                    if appState.isApplyingSupervisionSetup {
                        ProgressView().controlSize(.small)
                        Text("Configuring supervision…")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .task(id: appState.discoveryRootPath) {
            await appState.performRefresh()
            await appState.performSetupPlanRefresh()
        }
        .alert(runnerID == nil ? "Repair All Runner Services?" : "Repair This Runner’s Service?", isPresented: $showConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button(runnerID == nil ? "Repair & Start All" : "Repair & Start Runner") {
                Task { await appState.applyServiceSupervisionSetup(for: runnerID) }
            }
        } message: {
            Text("Applies to " + (runnerID == nil ? "all discovered runners" : "this runner only") + ". Backs up changed LaunchAgent files, configures automatic supervision where needed, and starts eligible services after checking activity. Existing valid supervision policies are preserved.")
        }
    }
}

/// Review forms keep their confirmation controls reachable on constrained displays.
extension View {
    func runnerManagementSheet(width: CGFloat) -> some View {
        ScrollView {
            self.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: RunnerWindowSizing.preferredContentWidth(width), height: RunnerWindowSizing.preferredContentHeight)
    }
}

#if DEBUG
@MainActor
private func managementPreviewState(settings: Bool = false) -> AppState {
    let defaults = UserDefaults(suiteName: "RunnerMonitor.LayoutPreview")!
    let state = AppState(userDefaults: defaults, autoStartLoop: false, githubProvider: ManagementPreviewGitHub())
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-preview")
    state.runners = (1...4).map { index in
        let path = directory.appendingPathComponent("runner-\(index)")
        return Runner(id: path.path, directoryURL: path, directoryName: "runner-\(index)", registration: .init(agentId: 100 + index, agentName: "development-runner-\(index)", gitHubUrl: "https://github.com/example-org", workFolder: "_work"), status: .idle, statusExplanation: "Waiting for jobs")
    }
    state.selectedManagementRunnerID = state.runners.first?.id
    state.managementDestination = settings ? .settings : .runners
    return state
}

#Preview("Management — constrained window") {
    RunnerManagementView(appState: managementPreviewState()).frame(width: 760, height: 480)
}

#Preview("Settings — constrained window") {
    RunnerManagementView(appState: managementPreviewState(settings: true)).frame(width: 760, height: 480)
}

#Preview("Settings — larger window") {
    RunnerManagementView(appState: managementPreviewState(settings: true)).frame(width: 1040, height: 760)
}

/// Preview inventory never connects to a real GitHub account or mutates a runner.
private struct ManagementPreviewGitHub: GitHubManaging {
    func accounts() async throws -> [GitHubAccount] { [.init(login: "preview-operator")] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { try await accounts() }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [.init(scope: .organization, owner: "example-org")] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory { .init(runners: [.init(id: 101, name: "preview-runner", status: "offline", busy: false)], groups: []) }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? { try await inventory(for: target, account: account).runners.first }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { throw CancellationError() }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws { throw CancellationError() }
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws { throw CancellationError() }
}
#endif
