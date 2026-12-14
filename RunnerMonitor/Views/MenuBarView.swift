import AppKit
import SwiftUI

public struct MenuBarView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var dashboardContentHeight: CGFloat = 120

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        Group {
            if let selectedRunner = appState.selectedRunner {
                RunnerDetailView(
                    runner: selectedRunner,
                    events: appState.recentEvents.filter { $0.runnerId == selectedRunner.id },
                    logEntries: appState.selectedRunnerLogs,
                    onRefreshLogs: { appState.reloadLogsForSelectedRunner() },
                    onBack: { appState.selectRunner(nil) }
                )
            } else {
                dashboardView
            }
        }
        .frame(width: 420)
    }

    private var dashboardView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Runner Monitor")
                        .font(.headline)
                    Text(appState.summarySubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await appState.restartAllRunners() }
                } label: {
                    HStack(spacing: 4) {
                        if appState.isRestartingAll {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(appState.isRestartingAll ? "Restarting All…" : "Restart All")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(appState.isRestartingAll || appState.runners.isEmpty)
                .help("Start stopped runners and restart idle runners")

                Button {
                    appState.triggerImmediateRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .rotationEffect(.degrees(appState.isRefreshing ? 360 : 0))
                }
                .buttonStyle(.borderless)
                .help("Refresh runner status now")
                .accessibilityLabel("Refresh runner status")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                dashboardBodyContent
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: DashboardHeightKey.self, value: geometry.size.height)
                        }
                    }
            }
            .frame(height: min(max(120, dashboardContentHeight), RunnerWindowSizing.preferredContentHeight))
            .onPreferenceChange(DashboardHeightKey.self) { dashboardContentHeight = $0 }

            Divider()

            // Footer
            HStack {
                Button {
                    showManagement(.settings)
                } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.caption)
                }
                .buttonStyle(.borderless)

                Button {
                    showManagement(.runners)
                } label: {
                    Label("Manage Runners", systemImage: "server.rack")
                        .font(.caption)
                }
                .buttonStyle(.borderless)

                Spacer()

                if let refreshed = appState.lastRefreshedAt {
                    Text("Updated \(Self.timeFormatter.string(from: refreshed))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("Quit")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("q", modifiers: [.command])
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var dashboardBodyContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Runners Section
            if appState.runners.isEmpty {
                emptyStateView
            } else {
                VStack(spacing: 8) {
                    ForEach(appState.runners) { runner in
                        RunnerRow(
                            runner: runner,
                            isRestarting: appState.serviceActionRunnerIDs.contains(runner.id),
                            serviceActionResult: appState.serviceActionResults[runner.id],
                            restartAllResult: appState.restartAllResults[runner.id],
                            onRestart: {
                                Task { await appState.restartRunner(runner.id) }
                            },
                            onSetup: { showManagement(.runners, runnerID: runner.id) },
                            onSelect: { appState.selectRunner(runner) }
                        )
                    }
                }
            }

            // Recent Activity Section
            Divider()
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                Text("Recent activity")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if appState.recentEvents.isEmpty {
                    Text("No lifecycle transitions observed during this session yet.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(appState.recentEvents.prefix(6)) { event in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Self.timeFormatter.string(from: event.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)

                            Image(systemName: event.kind.symbolName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            Text(event.runnerName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)

                            Text(event.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer()
                        }
                    }
                }
            }
        }
        .padding(14)
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("No runners discovered", systemImage: "externaldrive.badge.questionmark")
                .font(.subheadline.weight(.medium))
            Text("Checked discovery root: \(appState.discoveryRootPath)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Place registered official GitHub runner directories matching 'runner-*' inside the configured root.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func showManagement(_ destination: ManagementDestination, runnerID: String? = nil) {
        appState.showManagement(destination, runnerID: runnerID)
        openWindow(id: RunnerManagementView.windowID)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

private struct DashboardHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 120
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
