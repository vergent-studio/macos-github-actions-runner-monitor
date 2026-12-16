import SwiftUI
import AppKit

/// Application-wide preferences hosted in the standalone management window.
public struct SettingsView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("App Settings")
                    .font(.largeTitle.bold())
                discoverySection
                comfortSection
                pollingSection
                startupSection
                notificationsSection
                diagnosticsSection
            }
            .frame(maxWidth: 760)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var discoverySection: some View {
        settingsCard(title: "Runner Discovery") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Root Directory")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    TextField("~/actions-runners", text: $appState.discoveryRootPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))

                    Button("Choose…") {
                        chooseRunnerRootFolder()
                    }
                    .controlSize(.small)
                }

                Text("Runner Monitor scans child directories matching runner-* in read-only mode.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var comfortSection: some View {
        settingsCard(title: "Comfort") {
            VStack(alignment: .leading, spacing: 10) {
                Stepper("Default visible runners · \(appState.dashboardVisibleRunnerCount)", value: $appState.dashboardVisibleRunnerCount, in: 1...10)
                    .font(.system(size: 12))
                Text("Show up to this many runner cards before scrolling, limited by available screen space. Drag the bottom edge of the dashboard to make it taller or shorter.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button("Reset dashboard size") { appState.dashboardManualViewportHeight = 0 }
                    .controlSize(.small)
                    .disabled(appState.dashboardManualViewportHeight == 0)
                Text("Changing the default returns the dashboard to automatic sizing.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var pollingSection: some View {
        settingsCard(title: "Monitoring & Logs") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Refresh interval")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $appState.refreshIntervalSeconds) {
                        Text("2 seconds").tag(2.0)
                        Text("5 seconds").tag(5.0)
                        Text("10 seconds").tag(10.0)
                        Text("30 seconds").tag(30.0)
                    }
                    .frame(width: 120)
                }

                HStack {
                    Text("Displayed log lines")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $appState.maxDisplayedLogLines) {
                        Text("150 lines").tag(150)
                        Text("300 lines").tag(300)
                        Text("500 lines").tag(500)
                        Text("1000 lines").tag(1000)
                    }
                    .frame(width: 120)
                }
            }
        }
    }

    private var startupSection: some View {
        settingsCard(title: "Startup") {
            Toggle("Launch Runner Monitor at login", isOn: $appState.launchAtLogin)
                .font(.system(size: 12))
        }
    }

    private var notificationsSection: some View {
        settingsCard(title: "Notifications") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Runner failure", isOn: $appState.notifyOnFailures)
                    .font(.system(size: 12))
                Toggle("Notify when a runner service restarts", isOn: $appState.notifyOnRestarts)
                    .font(.system(size: 12))
                Toggle("Job start & completion", isOn: $appState.notifyOnJobs)
                    .font(.system(size: 12))
            }
        }
    }

    private var diagnosticsSection: some View {
        settingsCard(title: "Diagnostics") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Discovered runners")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(appState.runners.count)")
                        .font(.system(size: 11, design: .monospaced))
                }
                if let duration = appState.lastRefreshDurationMs {
                    HStack {
                        Text("Last refresh duration")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.1f ms", duration))
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
                HStack {
                    Text("Bundle ID")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("studio.vergent.runnermonitor")
                        .font(.system(size: 11, design: .monospaced))
                }
            }
        }
    }

    private func settingsCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func chooseRunnerRootFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Runner Root"
        if panel.runModal() == .OK, let url = panel.url {
            appState.discoveryRootPath = url.path
        }
    }
}
