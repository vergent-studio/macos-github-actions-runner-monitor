#if DEBUG
import SwiftUI

@MainActor
private func dashboardPreviewState(count: Int, mixed: Bool = false) -> AppState {
    let defaults = UserDefaults(suiteName: "RunnerMonitor.DashboardPreview.\(UUID().uuidString)")!
    let app = AppState(userDefaults: defaults, autoStartLoop: false)
    app.runners = (1...count).map { index in
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-preview-\(index)")
        let busy = mixed && index == 2
        let failed = mixed && index == 3
        return Runner(id: directory.path, directoryURL: directory, directoryName: "runner-\(index)", registration: .init(agentId: index, agentName: "development-runner-\(index)", gitHubUrl: "https://github.com/example-org", workFolder: "_work"), hasValidBinaries: true, hasCredentials: true, status: busy ? .busy : failed ? .failed : .idle, statusExplanation: failed ? "The listener exited unexpectedly. Inspect the diagnostics before restarting the service." : "Waiting for jobs", servicePID: Int32(500 + index), currentJob: busy ? .init(jobName: "Build and validate a long workflow job name with detailed target information", startedAt: Date().addingTimeInterval(-83), repository: "example-org/project-with-a-long-repository-name", pullRequestNumber: 198) : nil, restartCount: index)
    }
    return app
}

#Preview("Dashboard — four idle runners") {
    MenuBarView(appState: dashboardPreviewState(count: 4))
}

#Preview("Dashboard — five mixed runners") {
    MenuBarView(appState: dashboardPreviewState(count: 5, mixed: true))
}

#Preview("Runner card — long job and recovery messages") {
    let app = dashboardPreviewState(count: 2, mixed: true)
    RunnerRow(runner: app.runners[1], serviceActionResult: .failed("The previous restart failed because the listener could not reach GitHub. Inspect the network and registration diagnostics before retrying."), restartAllResult: .skipped("Another operation owns this runner; review its pending maintenance before starting a second action."), onRestart: {}, onSetup: {}, onSelect: {})
        .frame(width: 392)
        .padding(14)
}

@MainActor
private func recentActivityPreviewState() -> AppState {
    let app = dashboardPreviewState(count: 4)
    app.recentEvents = (0..<12).map { index -> RunnerEvent in
        let completed = index.isMultiple(of: 2)
        return RunnerEvent(timestamp: Date().addingTimeInterval(Double(-index * 30)), runnerId: "preview-\(index % 4)", runnerName: "development-runner-\(index % 4 + 1)", kind: completed ? .jobCompleted : .jobStarted, summary: completed ? "Job completed: build and validate" : "Job started: integration checks")
    }
    return app
}

#Preview("Dashboard — recent activity") {
    MenuBarView(appState: recentActivityPreviewState(), initialTab: .recentActivity)
}

#Preview("Dashboard — empty recent activity") {
    MenuBarView(appState: dashboardPreviewState(count: 4), initialTab: .recentActivity)
}
#endif
