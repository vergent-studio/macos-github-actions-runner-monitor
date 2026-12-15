import Foundation
import Observation

public enum GitHubLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// Observable account and target inventory shared by management actions and views.
@MainActor
@Observable
public final class GitHubManagementState {
    public let provider: any GitHubManaging
    public private(set) var accounts: [GitHubAccount] = []
    public private(set) var selectedAccount: GitHubAccount?
    public private(set) var targets: [GitHubRunnerTarget] = []
    public private(set) var selectedTarget: GitHubRunnerTarget?
    public private(set) var inventory: GitHubRunnerInventory?
    public private(set) var accountState: GitHubLoadState = .idle
    public private(set) var targetState: GitHubLoadState = .idle
    public private(set) var inventoryState: GitHubLoadState = .idle
    public private(set) var connectionMessage: String?
    public private(set) var isConnecting = false
    private var accountGeneration = 0
    private var targetGeneration = 0
    private var inventoryGeneration = 0
    private var connectionGeneration = 0
    private var connectionTask: Task<Void, Never>?

    public init(provider: any GitHubManaging) { self.provider = provider }

    public func refreshAccounts() async {
        accountGeneration += 1
        let generation = accountGeneration
        let selectionGeneration = targetGeneration
        accountState = .loading
        do {
            let loaded = try await provider.accounts()
            guard generation == accountGeneration else { return }
            accounts = loaded
            accountState = .loaded
            guard selectionGeneration == targetGeneration else { return }
            let previous = selectedAccount
            let account = loaded.first { $0.id == previous?.id } ?? loaded.first { $0.isActive } ?? loaded.first
            if account?.id != selectedAccount?.id || targetState == .idle {
                await selectAccount(account)
            }
        } catch {
            guard generation == accountGeneration else { return }
            accountState = .failed(Self.message(error))
        }
    }

    public func selectAccount(_ account: GitHubAccount?) async {
        targetGeneration += 1
        inventoryGeneration += 1
        let generation = targetGeneration
        selectedAccount = account
        targets = []
        selectedTarget = nil
        inventory = nil
        inventoryState = .idle
        guard let account else { targetState = .idle; return }
        targetState = .loading
        do {
            let loaded = try await provider.targets(for: account)
            guard generation == targetGeneration, selectedAccount?.id == account.id else { return }
            targets = loaded
            targetState = .loaded
        } catch {
            guard generation == targetGeneration else { return }
            targetState = .failed(Self.message(error))
        }
    }

    public func selectTarget(_ target: GitHubRunnerTarget?) async {
        inventoryGeneration += 1
        let generation = inventoryGeneration
        selectedTarget = target
        inventory = nil
        guard let account = selectedAccount, let target else { inventoryState = .idle; return }
        inventoryState = .loading
        do {
            let loaded = try await provider.inventory(for: target, account: account)
            guard generation == inventoryGeneration, selectedAccount?.id == account.id, selectedTarget?.id == target.id else { return }
            inventory = loaded
            inventoryState = .loaded
        } catch {
            guard generation == inventoryGeneration else { return }
            inventoryState = .failed(Self.message(error))
        }
    }

    public func registration(for runner: Runner) -> GitHubRemoteRunner? {
        guard let registration = runner.registration,
              let target = GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl),
              target.id == selectedTarget?.id else { return nil }
        return inventory?.runners.first { $0.id == registration.agentId }
    }

    public func connectAccount(host: String = "github.com") {
        guard !isConnecting else { return }
        isConnecting = true
        connectionGeneration += 1
        let generation = connectionGeneration
        connectionMessage = "Starting GitHub browser sign-in…"
        let provider = self.provider
        connectionTask = Task { [self] in
            defer { isConnecting = false; connectionTask = nil }
            do {
                _ = try await provider.connectAccount(host: host) { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.isConnecting, self.connectionGeneration == generation else { return }
                        let existing = self.connectionMessage ?? ""
                        self.connectionMessage = String((existing + "\n" + SecretRedactor.redact(message)).suffix(4000))
                    }
                }
                try Task.checkCancellation()
                connectionMessage = "GitHub sign-in completed."
                await refreshAccounts()
            } catch is CancellationError {
                connectionMessage = "GitHub sign-in cancelled."
            } catch {
                connectionMessage = Self.message(error)
            }
        }
    }

    public func cancelConnection() { connectionTask?.cancel() }

    private static func message(_ error: any Error) -> String { SecretRedactor.redact(error.localizedDescription) }
}
