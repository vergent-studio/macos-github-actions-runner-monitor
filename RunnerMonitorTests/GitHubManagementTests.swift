import Foundation
import Testing
@testable import RunnerMonitor

@Suite("GitHub runner management")
struct GitHubManagementTests {
    @MainActor
    @Test("Management lists accounts and loads targets with an explicit identity")
    func loadsAccountsAndTargets() async throws {
        let provider = GitHubFixtureProvider()
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        await app.github.refreshAccounts()
        #expect(app.github.accounts.map(\.login) == ["operator", "second-operator"])
        try #require(app.github.selectedAccount?.login == "operator")
        #expect(app.github.targets.map(\.displayName) == ["example-org", "operator/project"])
        await app.github.selectAccount(app.github.accounts[1])
        #expect(app.github.selectedAccount?.login == "second-operator")
        #expect(app.github.targets.map(\.displayName) == ["other-org"])
    }
}

private actor GitHubFixtureProvider: GitHubManaging {
    let delayFirst: Bool
    init(delayFirst: Bool = false) { self.delayFirst = delayFirst }
    private var delayAccounts = false
    func delayAccountReads() { delayAccounts = true }
    let first = GitHubAccount(host: "github.com", login: "operator")
    let second = GitHubAccount(host: "github.com", login: "second-operator")
    func accounts() async throws -> [GitHubAccount] {
        if delayAccounts { try await Task.sleep(for: .milliseconds(100)) }
        return [first, second]
    }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] {
        if account == first && delayFirst { try await Task.sleep(for: .milliseconds(100)) }
        return account == first ? [
            GitHubRunnerTarget(scope: .organization, owner: "example-org"),
            GitHubRunnerTarget(scope: .repository, owner: "operator", repository: "project")
        ] : [GitHubRunnerTarget(scope: .organization, owner: "other-org")]
    }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] {
        progress("Enter device code in the GitHub browser window")
        try await Task.sleep(for: .seconds(30))
        return [first, second]
    }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory { .init(runners: [GitHubRemoteRunner(id: 41, name: "remote-runner", status: "online", busy: false)], groups: []) }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? { nil }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] { [] }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {}
}

extension GitHubManagementTests {
    @MainActor
    @Test("Refreshing accounts preserves a target chosen while the request is pending")
    func refreshingAccountsPreservesTarget() async throws {
        let provider = GitHubFixtureProvider()
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        await app.github.refreshAccounts()
        await provider.delayAccountReads()
        let refreshing = Task { await app.github.refreshAccounts() }
        while app.github.accountState != .loading { await Task.yield() }
        let target = try #require(app.github.targets.first)
        await app.github.selectTarget(target)
        await refreshing.value
        #expect(app.github.selectedTarget == target)
        #expect(app.github.inventory?.runners.first?.id == 41)
    }

    @MainActor
    @Test("CLI account binding ignores inherited credentials and decodes every inventory page")
    func identityAndPagination() async throws {
        let transport = GitHubTransportFixture()
        let provider = GitHubCLIClient(executableURL: URL(fileURLWithPath: "/test/gh"), runner: transport, environment: [
            "GH_TOKEN": "wrong-account", "GITHUB_TOKEN": "wrong-account", "GH_ENTERPRISE_TOKEN": "wrong-account",
            "GITHUB_ENTERPRISE_TOKEN": "wrong-account", "GH_HOST": "wrong-host", "GH_DEBUG": "api"
        ], credentialStore: EmptyFixtureCredentials())
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        await app.github.refreshAccounts()
        #expect(app.github.accounts.map(\.login) == ["operator"])
        #expect(app.github.targets.map(\.displayName) == ["example-org", "operator/first", "operator/second"])
        let target = try #require(app.github.targets.first)
        await app.github.selectTarget(target)
        #expect(app.github.inventory?.runners.map(\.id) == [41, 42])
        #expect(app.github.inventory?.groups.first?.runnerIDs == [41, 42])
        #expect(app.github.inventory?.runners.first?.labels.first?.name == "self-hosted")
        #expect(app.github.inventoryState == .loaded)
    }

    @MainActor
    @Test("An account mismatch blocks target requests and leaves local observation usable")
    func mismatchedIdentity() async {
        let provider = GitHubCLIClient(executableURL: URL(fileURLWithPath: "/test/gh"), runner: GitHubTransportFixture(mismatch: true), environment: [:], credentialStore: EmptyFixtureCredentials())
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        await app.github.refreshAccounts()
        #expect(app.github.targets.isEmpty)
        #expect(app.github.targetState == .failed(GitHubManagementError.identityMismatch.localizedDescription))
        await app.performRefresh()
        #expect(app.lastRefreshedAt != nil)
    }

    @MainActor
    @Test("Denied inventory exposes a safe error and never becomes an empty success")
    func deniedInventory() async throws {
        let provider = GitHubCLIClient(executableURL: URL(fileURLWithPath: "/test/gh"), runner: GitHubTransportFixture(denied: true), environment: [:], credentialStore: EmptyFixtureCredentials())
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        await app.github.refreshAccounts()
        let target = try #require(app.github.targets.first)
        await app.github.selectTarget(target)
        #expect(app.github.inventory == nil)
        guard case .failed(let message) = app.github.inventoryState else { Issue.record("Expected permission failure"); return }
        #expect(message.contains("access was denied"))
        #expect(!message.contains("opaque-test-credential"))
    }

    @MainActor
    @Test("The latest account selection wins over an earlier slow response")
    func staleAccountResponse() async throws {
        let provider = GitHubFixtureProvider(delayFirst: true)
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        let loading = Task { await app.github.refreshAccounts() }
        while app.github.accounts.isEmpty { await Task.yield() }
        await app.github.selectAccount(app.github.accounts[1])
        await loading.value
        #expect(app.github.selectedAccount?.login == "second-operator")
        #expect(app.github.targets.map(\.displayName) == ["other-org"])
    }

    @MainActor
    @Test("An existing registration matches remote ID and target rather than its name")
    func registrationMatching() async throws {
        let app = AppState(autoStartLoop: false, githubProvider: GitHubFixtureProvider())
        await app.github.refreshAccounts()
        let target = try #require(app.github.targets.first)
        await app.github.selectTarget(target)
        let local = Runner(
            id: "local-runner", directoryURL: URL(fileURLWithPath: "/fixture/runner-1"), directoryName: "runner-1",
            registration: RunnerRegistration(agentId: 41, agentName: "different-name", gitHubUrl: "https://github.com/example-org"),
            status: .stopped, statusExplanation: "Fixture"
        )
        #expect(app.github.registration(for: local)?.name == "remote-runner")
        await app.github.selectTarget(app.github.targets[1])
        #expect(app.github.registration(for: local) == nil)
    }

    @MainActor
    @Test("Connection exposes browser instructions and reports cancellation")
    func connectAndCancel() async {
        let app = AppState(autoStartLoop: false, githubProvider: GitHubFixtureProvider())
        app.github.connectAccount()
        while app.github.connectionMessage?.contains("device") != true { await Task.yield() }
        #expect(app.github.isConnecting)
        app.github.cancelConnection()
        while app.github.isConnecting { await Task.yield() }
        #expect(app.github.connectionMessage == "GitHub sign-in cancelled.")
    }
}

private actor GitHubTransportFixture: GitHubCommandRunning {
    let mismatch: Bool
    let denied: Bool
    init(mismatch: Bool = false, denied: Bool = false) { self.mismatch = mismatch; self.denied = denied }
    func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) async throws -> GitHubCommandOutput {
        let arguments = command.arguments
        func output(_ text: String) -> GitHubCommandOutput { .init(exitCode: 0, stdout: Data(text.utf8)) }
        if arguments.prefix(2) == ["auth", "status"] {
            if command.environment["GH_TOKEN"] != nil || command.environment["GH_HOST"] != nil { return output("{}") }
            return output(#"{"hosts":{"github.com":[{"login":"operator","active":true,"state":"success","token_source":"keyring"}]}}"#)
        }
        if arguments.prefix(2) == ["auth", "token"] {
            guard command.environment["GH_TOKEN"] == nil, command.environment["GITHUB_TOKEN"] == nil,
                  command.environment["GH_ENTERPRISE_TOKEN"] == nil, command.environment["GITHUB_ENTERPRISE_TOKEN"] == nil,
                  command.environment["GH_HOST"] == nil, command.environment["GH_DEBUG"] == nil,
                  arguments.last == "operator" else { return output("wrong-account") }
            return output("opaque-test-credential")
        }
        guard command.environment["GH_TOKEN"] == "opaque-test-credential" else { return output("wrong-account") }
        if arguments.contains("user") { return output(mismatch ? "another-operator" : "operator") }
        guard arguments.contains("--paginate"), arguments.contains("--slurp"), !arguments.contains("--jq") else { return output("[]") }
        switch arguments.last {
        case "user/orgs?per_page=100": return output(#"[[{"login":"example-org"}]]"#)
        case "user/repos?per_page=100": return output(#"[[{"full_name":"operator/first","permissions":{"admin":true}}],[{"full_name":"operator/second","permissions":{"admin":true}},{"full_name":"operator/read-only","permissions":{"admin":false}}]]"#)
        case "orgs/example-org/actions/runners?per_page=100":
            if denied { return .init(exitCode: 1, stdout: Data(), stderr: Data("HTTP 403 opaque-test-credential".utf8)) }
            return output(Self.runnerPages)
        case "orgs/example-org/actions/runner-groups?per_page=100": return output(#"[{"runner_groups":[{"id":1,"name":"Default","default":true,"inherited":false}]}]"#)
        case "orgs/example-org/actions/runner-groups/1/runners?per_page=100": return output(Self.runnerPages)
        default: return output("[]")
        }
    }
    private static let runnerPages = #"[{"runners":[{"id":41,"name":"remote-runner","status":"online","busy":false,"os":"osx","labels":[{"id":1,"name":"self-hosted","type":"read-only"}]}]},{"runners":[{"id":42,"name":"second-runner","status":"offline","busy":false,"os":"osx","labels":[]}]}]"#
}

private struct EmptyFixtureCredentials: GitHubCredentialStoring {
    func accounts() throws -> [GitHubAccount] { [] }
    func token(for account: GitHubAccount) throws -> String? { nil }
    func store(_ token: String, for account: GitHubAccount) throws {}
}
