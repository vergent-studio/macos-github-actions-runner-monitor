import Foundation
import Observation

/// Session-only, token-free form state. Replaced registration/configuration invalidates its drafts.
@MainActor
@Observable
public final class RunnerManagementDrafts {
    private struct Entry {
        let registration: RunnerRegistration?
        let service: RunnerServiceConfig?
        let value: Any
    }
    private var entries: [String: Entry] = [:]
    public init() {}

    func load<Value: Sendable>(_ type: Value.Type, for runner: Runner) -> Value? {
        let key = key(type, runner: runner)
        guard let entry = entries[key] else { return nil }
        guard entry.registration == runner.registration, entry.service == runner.serviceConfig else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.value as? Value
    }
    func save<Value: Sendable>(_ value: Value, for runner: Runner) {
        entries[key(Value.self, runner: runner)] = Entry(registration: runner.registration, service: runner.serviceConfig, value: value)
    }
    private func key<Value>(_ type: Value.Type, runner: Runner) -> String { runner.id + "|" + String(reflecting: type) }
}

struct MetadataDraft: Sendable { let labels: String; let groupID: Int?; var accountID: String? = nil }
struct SupervisionDraft: Sendable { let settings: RunnerSupervisionSettings; let deferUntilIdle: Bool }
struct RelocationDraft: Sendable { let destination: String; let deferUntilIdle: Bool }
struct RegistrationDraft: Sendable {
    let name: String
    let workDirectory: String
    let accountID: String
    let deferUntilIdle: Bool
    let submittedRequest: RunnerRegistrationTransitionRequest?
    let submittedOperationID: UUID?
}
struct MigrationDraft: Sendable {
    let sourceAccountID: String
    let destinationGroupName: String
    let deferUntilIdle: Bool
    let review: RunnerRegistrationTransitionRequest?
    let operationID: UUID?
}
