import SwiftUI

public struct RunnerRow: View {
    public static let cardHeight: CGFloat = DashboardLayout.cardHeight
    public let runner: Runner
    public let onSelect: () -> Void
    private let isRestarting: Bool
    private let serviceActionResult: RunnerServiceActionResult?
    private let restartAllResult: RunnerServiceActionResult?
    private let onRestart: (() -> Void)?
    private let automaticRecoveryMessage: String?
    private let onSetup: (() -> Void)?
    @State private var showingFeedback = false

    public init(runner: Runner, isRestarting: Bool = false, serviceActionResult: RunnerServiceActionResult? = nil, restartAllResult: RunnerServiceActionResult? = nil, automaticRecoveryMessage: String? = nil, onRestart: (() -> Void)? = nil, onSetup: (() -> Void)? = nil, onSelect: @escaping () -> Void) {
        self.runner = runner
        self.isRestarting = isRestarting
        self.serviceActionResult = serviceActionResult
        self.restartAllResult = restartAllResult
        self.onRestart = onRestart
        self.onSetup = onSetup
        self.automaticRecoveryMessage = automaticRecoveryMessage
        self.onSelect = onSelect
    }

    private var needsSetup: Bool {
        serviceActionResult?.requiresSetup == true ||
        (runner.registration != nil && runner.serviceConfig?.hasAutomaticSupervision != true)
    }
    private var feedback: String {
        var messages: [String] = []
        if runner.registration != nil && runner.serviceConfig?.hasAutomaticSupervision != true {
            messages.append("Automatic supervision is missing")
        }
        if let automaticRecoveryMessage { messages.append(automaticRecoveryMessage) }
        if let serviceActionResult { messages.append(serviceActionResult.message) }
        if let restartAllResult, restartAllResult != serviceActionResult { messages.append("Restart All · \(restartAllResult.message)") }
        return messages.joined(separator: "\n")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            summaryButton.frame(height: 68)
            Group {
                if !feedback.isEmpty {
                    Button { showingFeedback = true } label: {
                        HStack(alignment: .top, spacing: 6) {
                            Text(feedback).lineLimit(2).frame(maxWidth: .infinity, alignment: .topLeading)
                            Image(systemName: "info.circle").accessibilityHidden(true)
                        }
                        .font(.caption).foregroundStyle(needsSetup ? Color.orange : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(feedback + "\nClick to read the full feedback.")
                    .accessibilityLabel("Runner feedback: \(feedback)")
                    .popover(isPresented: $showingFeedback) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Runner feedback").font(.headline)
                            ScrollView { Text(feedback).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            Button("Close") { showingFeedback = false }.keyboardShortcut(.cancelAction)
                        }.padding(16).frame(width: 340, height: 220)
                    }
                } else { Color.clear.accessibilityHidden(true) }
            }.frame(height: 28, alignment: .topLeading)
            HStack(spacing: 10) {
                if isRestarting { ProgressView().controlSize(.mini); Text("Restarting…").font(.caption) }
                Spacer(minLength: 0)
                if (needsSetup || runner.status == .stopped || automaticRecoveryMessage != nil), let onSetup { Button("Maintenance", action: onSetup).buttonStyle(.borderless).font(.caption) }
                if let onRestart {
                    Button("Restart", action: onRestart).buttonStyle(.borderless).font(.caption)
                        .accessibilityLabel("Restart \(runner.displayName)").disabled(isRestarting)
                }
            }.frame(height: 18)
        }
        .frame(maxWidth: .infinity, minHeight: Self.cardHeight - 20, maxHeight: Self.cardHeight - 20, alignment: .topLeading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private var summaryButton: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: runner.status.symbolName).foregroundStyle(statusColor(for: runner.status)).accessibilityHidden(true)
                    Text(runner.displayName).font(.system(.subheadline, weight: .semibold)).lineLimit(1).help(runner.displayName)
                    if runner.displayName != runner.directoryName {
                        Text("(\(runner.directoryName))").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    StatusBadgeView(status: runner.status).fixedSize()
                }.frame(height: 18)
                Group {
                    if runner.status == .busy, let job = runner.currentJob {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 4) {
                                    Image(systemName: "hammer.fill").foregroundStyle(.blue)
                                    Text(job.jobName).lineLimit(1).help(job.jobName)
                                    if let elapsed = job.elapsedDuration(at: context.date) {
                                        Text("· \(RunnerJobInfo.formatDuration(elapsed))").monospacedDigit().foregroundStyle(.secondary).fixedSize()
                                    }
                                }
                                if let repository = job.repository {
                                    let context = job.pullRequestNumber.map { "\(repository) · PR #\($0)" } ?? repository
                                    Label(context, systemImage: "arrow.triangle.branch").foregroundStyle(.secondary).lineLimit(1).help(context)
                                }
                            }.font(.caption)
                        }
                    } else {
                        Text(runner.statusExplanation).font(.caption).foregroundStyle(runner.status == .failed ? Color.red : Color.secondary)
                            .lineLimit(2).help(runner.statusExplanation)
                    }
                }.frame(height: 28, alignment: .topLeading)
                HStack(spacing: 8) {
                    if let repo = runner.registration?.repositoryDisplayName {
                        Label("Registration: \(repo)", systemImage: "folder.badge.gearshape").lineLimit(1).help("Registration: \(repo)")
                    }
                    if let pid = runner.displayPID { Text("PID \(pid)").monospacedDigit().fixedSize() }
                    if runner.restartCount > 0 { Label("\(runner.restartCount) restart\(runner.restartCount == 1 ? "" : "s")", systemImage: "arrow.clockwise").foregroundStyle(.orange).fixedSize() }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }.font(.caption2).foregroundStyle(.secondary).frame(height: 14)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
    }
}

public struct StatusBadgeView: View {
    public let status: RunnerStatusState

    public init(status: RunnerStatusState) {
        self.status = status
    }

    public var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.symbolName)
                .font(.system(size: 9, weight: .bold))
            Text(status.badgeText)
                .font(.system(size: 10, weight: .bold, design: .rounded))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(statusColor(for: status))
        .background(
            Capsule(style: .continuous)
                .fill(statusColor(for: status).opacity(0.14))
        )
    }
}

public func statusColor(for status: RunnerStatusState) -> Color {
    switch status {
    case .idle:
        return .green
    case .busy:
        return .blue
    case .starting, .restarting:
        return .orange
    case .stopped:
        return .secondary
    case .notInstalled, .notConfigured:
        return .orange
    case .failed:
        return .red
    case .unknown:
        return .purple
    }
}
