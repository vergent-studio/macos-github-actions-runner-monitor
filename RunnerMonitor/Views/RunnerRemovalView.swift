import SwiftUI

public struct RunnerRemovalView: View {
    @Bindable var appState: AppState
    let runner: Runner
    @State private var removeRegistration = false
    @State private var uninstallService = true
    @State private var deleteInstallation = false
    @State private var deleteWork = false
    @State private var deferUntilIdle = false
    @State private var retainedWork: URL?
    @State private var showReview = false
    @State private var submissionError: String?
    @State private var reviewedWorkDirectory: URL?
    @State private var isReviewing = false

    public init(appState: AppState, runner: Runner) {
        self.appState = appState
        self.runner = runner
    }

    public var body: some View {
        GroupBox("Remove runner resources") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Remove GitHub registration", isOn: $removeRegistration)
                Toggle("Uninstall local LaunchAgent service", isOn: $uninstallService)
                Toggle("Delete runner installation files", isOn: $deleteInstallation)
                Toggle("Delete work files", isOn: $deleteWork)
                Text("File deletion requires confirmation. Retained work inside a deleted installation is moved to the reviewed retention directory.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Review removal…", role: .destructive) {
                    Task {
                        isReviewing = true
                        let directory = runner.directoryURL
                        let configuredWork = runner.registration?.workFolder ?? "_work"
                        let work = await Task.detached(priority: .userInitiated) {
                            (configuredWork.hasPrefix("/") ? URL(fileURLWithPath: configuredWork) : directory.appendingPathComponent(configuredWork)).standardizedFileURL.resolvingSymlinksInPath()
                        }.value
                        reviewedWorkDirectory = work
                        retainedWork = directory.deletingLastPathComponent()
                            .appendingPathComponent(".runner-monitor-retained-work")
                            .appendingPathComponent("\(runner.directoryName)-\(UUID().uuidString)")
                        submissionError = nil
                        isReviewing = false
                        showReview = true
                    }
                }
                .disabled(isReviewing || appState.serviceActionRunnerIDs.contains(runner.id))
                if let submissionError { Text(submissionError).foregroundStyle(.orange) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .sheet(isPresented: $showReview) { review }
    }

    private var workDirectory: URL {
        if let reviewedWorkDirectory { return reviewedWorkDirectory }
        let value = runner.registration?.workFolder ?? "_work"
        return (value.hasPrefix("/") ? URL(fileURLWithPath: value) : runner.directoryURL.appendingPathComponent(value))
            .standardizedFileURL
    }

    private var workIsInsideInstallation: Bool {
        workDirectory.path.hasPrefix(runner.directoryURL.path + "/")
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review runner removal").font(.title2.bold())
            Text(runner.displayName).fontWeight(.semibold)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                GridRow { Text("GitHub account"); Text(appState.github.selectedAccount?.login ?? "Choose an account for deregistration") }
                GridRow { Text("Registration target"); Text(runner.registration?.repositoryDisplayName ?? "Unregistered") }
                GridRow { Text("Service"); Text(runner.serviceConfig?.serviceName ?? "Uninstalled") }
                GridRow { Text("Installation"); Text(runner.directoryURL.path).textSelection(.enabled) }
                GridRow { Text("Work files"); Text(workDirectory.path).textSelection(.enabled) }
                GridRow { Text("Registration"); Text(removeRegistration ? "Remove" : "Retain") }
                GridRow { Text("Local service"); Text(uninstallService ? "Uninstall" : "Retain") }
                GridRow { Text("Installation files"); Text(deleteInstallation ? "Delete" : "Retain") }
                GridRow { Text("Work files"); Text(deleteWork ? "Delete" : "Retain") }
            }
            if deleteInstallation, !deleteWork, workIsInsideInstallation, let retainedWork {
                Text("Retained work destination · \(retainedWork.path)").textSelection(.enabled)
            }
            if deleteInstallation || deleteWork {
                Text("Selected file deletion permanently removes the listed data. Confirm the paths and retention choices before proceeding.")
                    .foregroundStyle(.orange)
            }
            Toggle("Apply after the current job finishes", isOn: $deferUntilIdle)
            HStack {
                Button("Cancel") { showReview = false }
                Spacer()
                Button("Confirm removal", role: .destructive) {
                    let request = RunnerRemovalRequest(
                        account: appState.github.selectedAccount,
                        removeRegistration: removeRegistration, uninstallService: uninstallService,
                        deleteInstallation: deleteInstallation, deleteWorkFiles: deleteWork,
                        retainedWorkDestination: retainedWork
                    )
                    if appState.submitRunnerRemoval(for: runner.id, request: request, deferUntilIdle: deferUntilIdle) == nil {
                        submissionError = "Another action owns this runner. Review removal again when it finishes."
                    }
                    showReview = false
                }
                .disabled(removeRegistration && runner.registration != nil && appState.github.selectedAccount == nil)
            }
        }
        .runnerManagementSheet(width: 600)
    }
}
