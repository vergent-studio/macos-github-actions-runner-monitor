import Foundation
import Testing
@testable import RunnerMonitor

@Suite("GitHub credential and process safety")
struct GitHubSecurityTests {
    @MainActor
    @Test("Connection isolates plaintext fallback and preserves prior accounts")
    func isolatedConnection() async throws {
        let transport = SecurityTransport()
        let store = MemoryCredentials()
        let provider = GitHubCLIClient(executableURL: URL(fileURLWithPath: "/fixture/gh"), runner: transport, environment: [:], credentialStore: store)
        let app = AppState(autoStartLoop: false, githubProvider: provider)
        app.github.connectAccount()
        while app.github.isConnecting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.storedAccount?.login == "new-operator")
        #expect(store.savedToken == "connection-secret")
        let directory = try #require(await transport.loginDirectory)
        #expect(!FileManager.default.fileExists(atPath: directory))
        #expect(await transport.logoutCalls == 0)
        #expect(await transport.requestedOrganizationScope)
    }

    @MainActor
    @Test("Secure-store failure removes temporary plaintext and leaves the account unpublished")
    func rejectedStorage() async throws {
        let transport = SecurityTransport()
        let store = MemoryCredentials(rejectWrites: true)
        let app = AppState(autoStartLoop: false, githubProvider: GitHubCLIClient(executableURL: URL(fileURLWithPath: "/fixture/gh"), runner: transport, environment: [:], credentialStore: store))
        app.github.connectAccount()
        while app.github.isConnecting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.storedAccount == nil)
        #expect(store.savedToken == nil)
        let directory = try #require(await transport.loginDirectory)
        #expect(!FileManager.default.fileExists(atPath: directory))
        #expect(app.github.connectionMessage?.contains("connection-secret") == false)
    }

    @Test("A plaintext pre-existing account cannot issue API requests")
    func rejectsPlaintextAccount() async throws {
        let transport = SecurityTransport()
        let provider = GitHubCLIClient(executableURL: URL(fileURLWithPath: "/fixture/gh"), runner: transport, environment: [:], credentialStore: MemoryCredentials())
        do {
            _ = try await provider.targets(for: .init(host: "github.com", login: "old-operator"))
            Issue.record("An insecure account was accepted")
        } catch {
            #expect(error.localizedDescription.contains("insecure"))
        }
        #expect(await transport.tokenCalls == 0)
    }

    @Test("A hung child ignoring termination is bounded by its deadline")
    func processDeadline() async throws {
        let script = try executable("trap '' TERM\nwhile :; do :; done\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let start = ContinuousClock.now
        do {
            _ = try await GitHubProcessRunner(timeoutSeconds: 0.08).run(.init(executableURL: script, arguments: [], environment: [:])) { _ in }
            Issue.record("Hung process succeeded")
        } catch { #expect(error.localizedDescription.contains("timed out")) }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test("Cancellation escalates termination and finishes promptly")
    func processCancellation() async throws {
        let script = try executable("trap '' TERM\nwhile :; do :; done\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let runner = GitHubProcessRunner(timeoutSeconds: 10)
        let task = Task { try await runner.run(.init(executableURL: script, arguments: [], environment: [:])) { _ in } }
        try await Task.sleep(for: .milliseconds(60))
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled process succeeded") }
        catch { #expect(error is CancellationError) }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test("Continuous output stops at the retained output limit")
    func outputOverflow() async throws {
        let script = try executable("while :; do printf '0123456789012345678901234567890123456789'; done\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let start = ContinuousClock.now
        do {
            _ = try await GitHubProcessRunner(timeoutSeconds: 10, outputLimit: 1024).run(.init(executableURL: script, arguments: [], environment: [:])) { _ in }
            Issue.record("Unlimited writer succeeded")
        } catch { #expect(error.localizedDescription.contains("response size")) }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test("A descendant retaining the output pipe cannot block completion")
    func descendantPipe() async throws {
        let script = try executable("/bin/sleep 10 &\nprintf 'complete'\nexit 0\n")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        let start = ContinuousClock.now
        let output = try await GitHubProcessRunner(timeoutSeconds: 5).run(.init(executableURL: script, arguments: [], environment: [:])) { _ in }
        #expect(output.exitCode == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "complete")
        #expect(start.duration(to: .now) < .seconds(3))
    }

    private func executable(_ body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fixture")
        try ("#!/bin/sh\n" + body).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}

private final class MemoryCredentials: GitHubCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let rejectWrites: Bool
    private var account: GitHubAccount?
    private var value: String?
    init(rejectWrites: Bool = false) { self.rejectWrites = rejectWrites }
    var storedAccount: GitHubAccount? { lock.withLock { account } }
    var savedToken: String? { lock.withLock { value } }
    func accounts() throws -> [GitHubAccount] { lock.withLock { account.map { [$0] } ?? [] } }
    func token(for account: GitHubAccount) throws -> String? { lock.withLock { self.account?.id == account.id ? value : nil } }
    func store(_ token: String, for account: GitHubAccount) throws {
        if rejectWrites { throw GitHubManagementError.authentication("Secure storage unavailable") }
        lock.withLock { self.account = account; value = token }
    }
}

private actor SecurityTransport: GitHubCommandRunning {
    var loginDirectory: String?
    var logoutCalls = 0
    var tokenCalls = 0
    var requestedOrganizationScope = false
    func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) async throws -> GitHubCommandOutput {
        func output(_ text: String) -> GitHubCommandOutput { .init(exitCode: 0, stdout: Data(text.utf8)) }
        if command.arguments.prefix(2) == ["auth", "login"] {
            loginDirectory = command.environment["GH_CONFIG_DIR"]
            requestedOrganizationScope = command.arguments.contains("admin:org")
            if let loginDirectory {
                try Data("oauth_token: connection-secret".utf8).write(to: URL(fileURLWithPath: loginDirectory).appendingPathComponent("hosts.yml"))
            }
            return output("")
        }
        if command.arguments.prefix(2) == ["auth", "logout"] { logoutCalls += 1; return output("") }
        if command.arguments.prefix(2) == ["auth", "status"] {
            if command.environment["GH_CONFIG_DIR"] == loginDirectory, loginDirectory != nil {
                return output(#"{"hosts":{"github.com":[{"login":"new-operator","active":true,"state":"success","token_source":"file"}]}}"#)
            }
            return output(#"{"hosts":{"github.com":[{"login":"old-operator","active":true,"state":"success","token_source":"file"}]}}"#)
        }
        if command.arguments.prefix(2) == ["auth", "token"] { tokenCalls += 1; return output("connection-secret") }
        if command.arguments.contains("user") && command.environment["GH_TOKEN"] == "connection-secret" { return output("new-operator") }
        return output("[]")
    }
}
