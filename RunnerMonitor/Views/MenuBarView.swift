import AppKit
import SwiftUI

enum DashboardTab: String, CaseIterable {
    case runners = "Runners"
    case recentActivity = "Recent Activity"
}

public struct MenuBarView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var dashboardTab: DashboardTab = .runners
    @State private var windowPresentation = ManagementWindowPresentation()
    @State private var dragStartHeight: CGFloat?
    @State private var draggedViewportHeight: CGFloat?
    @State private var availableScreenHeight = NSScreen.main?.visibleFrame.height ?? 760
    @State private var resizeCursorActive = false
    @State private var nonScrollingHeight: CGFloat = 104
    @State private var windowChromeHeight: CGFloat = 32

    public init(appState: AppState) {
        self.appState = appState
    }

    init(appState: AppState, initialTab: DashboardTab) {
        self.appState = appState
        _dashboardTab = State(initialValue: initialTab)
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
        .frame(maxHeight: max(0, availableScreenHeight - windowChromeHeight))
        .background {
            DashboardWindowObserver(onWindowChange: { windowPresentation.popupWindow = $0 }) { height, chrome in
                if availableScreenHeight != height { availableScreenHeight = height }
                if windowChromeHeight != chrome { windowChromeHeight = chrome }
            }.frame(width: 0, height: 0)
        }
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
            .background(DashboardChromeMeasurement())

            Divider().background(DashboardChromeMeasurement())

            Picker("Dashboard section", selection: $dashboardTab) {
                ForEach(DashboardTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(DashboardChromeMeasurement())

            ScrollView {
                Group {
                    switch dashboardTab {
                    case .runners: runnersContent
                    case .recentActivity: recentActivityContent
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(dashboardTab)
            .frame(height: dashboardLayout.viewportHeight)

            Divider().background(DashboardChromeMeasurement())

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
            .background(DashboardChromeMeasurement())

            resizeHandle.background(DashboardChromeMeasurement())
        }
        .onPreferenceChange(DashboardChromeHeightKey.self) { height in
            if height > 0, abs(nonScrollingHeight - height) > 0.5 { nonScrollingHeight = height }
        }
        .onChange(of: appState.dashboardVisibleRunnerCount) { _, _ in
            dragStartHeight = nil
            draggedViewportHeight = nil
        }
    }

    private var dashboardLayout: DashboardLayout {
        return DashboardLayout(
            runnerCount: appState.runners.count,
            targetCount: appState.dashboardVisibleRunnerCount,
            availableScreenHeight: availableScreenHeight,
            manualViewportHeight: draggedViewportHeight ?? appState.dashboardManualViewportHeight,
            nonScrollingHeight: nonScrollingHeight,
            windowChromeHeight: windowChromeHeight
        )
    }

    private var resizeHandle: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.5))
            .frame(width: 32, height: 3)
            .frame(maxWidth: .infinity)
            .frame(height: 16)
            .contentShape(Rectangle())
            .onHover { hovering in
                guard hovering != resizeCursorActive else { return }
                resizeCursorActive = hovering
                if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if resizeCursorActive { NSCursor.pop(); resizeCursorActive = false }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil { dragStartHeight = dashboardLayout.viewportHeight }
                        let layout = dashboardLayout
                        draggedViewportHeight = min(layout.maximumViewportHeight, max(layout.minimumViewportHeight, (dragStartHeight ?? layout.viewportHeight) + value.translation.height))
                    }
                    .onEnded { _ in
                        if let draggedViewportHeight { appState.dashboardManualViewportHeight = Double(draggedViewportHeight) }
                        dragStartHeight = nil
                        draggedViewportHeight = nil
                    }
            )
            .onTapGesture(count: 2) {
                appState.dashboardManualViewportHeight = 0
                draggedViewportHeight = nil
                dragStartHeight = nil
            }
            .accessibilityElement()
            .accessibilityLabel("Dashboard height")
            .accessibilityValue("\(Int(dashboardLayout.viewportHeight)) points")
            .accessibilityHint("Adjust to resize. Double-click the handle to restore Comfort sizing.")
            .accessibilityAdjustableAction { direction in
                let layout = dashboardLayout
                switch direction {
                case .increment: appState.dashboardManualViewportHeight = Double(min(layout.maximumViewportHeight, layout.viewportHeight + 36))
                case .decrement: appState.dashboardManualViewportHeight = Double(max(layout.minimumViewportHeight, layout.viewportHeight - 36))
                @unknown default: break
                }
            }
            .help("Drag to resize the dashboard. Double-click to restore Comfort sizing.")
    }

    private var runnersContent: some View {
        Group {
            if appState.runners.isEmpty {
                emptyStateView
            } else {
                VStack(spacing: DashboardLayout.cardSpacing) {
                    ForEach(appState.runners) { runner in
                        RunnerRow(
                            runner: runner,
                            isRestarting: appState.serviceActionRunnerIDs.contains(runner.id),
                            serviceActionResult: appState.serviceActionResults[runner.id],
                            restartAllResult: appState.restartAllResults[runner.id],
                            automaticRecoveryMessage: appState.automaticRecoveryMessages[runner.id],
                            onRestart: {
                                Task { await appState.restartRunner(runner.id) }
                            },
                            onSetup: { showManagement(.runners, runnerID: runner.id) },
                            onSelect: { appState.selectRunner(runner) }
                        )
                    }
                }
            }
        }
    }

    private var recentActivityContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if appState.recentEvents.isEmpty {
                Label("No recent activity", systemImage: "clock")
                    .font(.subheadline.weight(.medium))
                Text("Job and service transitions will appear here as they are observed during this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(appState.recentEvents) { event in
                    HStack(alignment: .top, spacing: 8) {
                        Text(Self.timeFormatter.string(from: event.timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: event.kind.symbolName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(event.runnerName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .help(event.runnerName)
                            Text(event.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .help(event.summary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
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
        windowPresentation.open {
            openWindow(id: RunnerManagementView.windowID)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// Tracks the host window instead of whichever display currently contains the mouse.
private struct DashboardWindowObserver: NSViewRepresentable {
    let onWindowChange: @MainActor (NSWindow?) -> Void
    let onChange: @MainActor (CGFloat, CGFloat) -> Void
    func makeNSView(context: Context) -> DashboardScreenView {
        let view = DashboardScreenView()
        view.onChange = onChange
        view.onWindowChange = onWindowChange
        return view
    }
    func updateNSView(_ view: DashboardScreenView, context: Context) {
        view.onChange = onChange
        view.onWindowChange = onWindowChange
        view.publishHeight()
    }
    static func dismantleNSView(_ view: DashboardScreenView, coordinator: ()) {
        view.stopObserving()
    }
}

private final class DashboardScreenView: NSView {
    var onWindowChange: (@MainActor (NSWindow?) -> Void)?
    var onChange: (@MainActor (CGFloat, CGFloat) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObserving()
        onWindowChange?(window)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSWindow.didChangeScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSWindow.didMoveNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        publishHeight()
    }
    func stopObserving() { NotificationCenter.default.removeObserver(self) }
    @objc private func screenChanged() { publishHeight() }
    func publishHeight() {
        Task { @MainActor [weak self] in
            guard let self, let window, let screen = window.screen else { return }
            let visible = screen.visibleFrame.insetBy(dx: 0, dy: 6)
            let chrome = max(0, window.frame.height - (window.contentView?.frame.height ?? window.frame.height))
            onChange?(visible.height, chrome)
            // Final native safety bound covers the full frame, including titlebar/shadow insets.
            var frame = window.frame
            frame.size.height = min(frame.height, visible.height)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            if abs(frame.height - window.frame.height) > 0.5 || abs(frame.minY - window.frame.minY) > 0.5 {
                window.setFrame(frame, display: true)
            }
        }
    }
    deinit { NotificationCenter.default.removeObserver(self) }
}

private struct DashboardChromeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private struct DashboardChromeMeasurement: View {
    var body: some View {
        GeometryReader { geometry in
            Color.clear.preference(key: DashboardChromeHeightKey.self, value: geometry.size.height)
        }
    }
}

/// Presents configuration from the specific menu-bar popup that initiated the action.
@MainActor
final class ManagementWindowPresentation {
    weak var popupWindow: NSWindow?

    func open(_ openWindow: () -> Void) {
        // MenuBarExtra uses a higher window level than ordinary configuration windows.
        // Dismiss only the originating popup before SwiftUI creates or focuses the window.
        popupWindow?.orderOut(nil)
        openWindow()
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
