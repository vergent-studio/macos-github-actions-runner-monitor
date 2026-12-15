import SwiftUI

/// Keeps outcomes available after an installation is removed or a different runner is selected.
public struct RunnerManagementHistoryView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) { self.appState = appState }

    private var operations: [RunnerManagementOperation] {
        appState.managementOperations.values.sorted { $0.plan.createdAt > $1.plan.createdAt }
    }

    public var body: some View {
        if !operations.isEmpty {
            GroupBox("Management operations") {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(operations) { operation in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(operation.plan.title).fontWeight(.semibold)
                            Text(operation.plan.directoryURL.path)
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            switch operation.state {
                            case .pending(let reason):
                                Text(reason).foregroundStyle(.secondary)
                                Button("Cancel pending operation") {
                                    appState.cancelPendingManagementOperation(operation.id)
                                }
                            case .running(let stage):
                                HStack { ProgressView().controlSize(.small); Text(stage) }
                            case .completed(let result):
                                Text(result.message).foregroundStyle(result.succeeded ? Color.secondary : Color.orange)
                                ForEach(result.completedSteps, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
                                if let recovery = result.recoveryInstructions {
                                    Text(recovery).font(.callout).textSelection(.enabled)
                                }
                            case .cancelled:
                                Text("Pending operation cancelled.").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                }
                .padding(10)
            }
        }
    }
}
