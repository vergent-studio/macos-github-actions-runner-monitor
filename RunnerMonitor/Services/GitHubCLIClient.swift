import Darwin
import Foundation
import Security

public struct GitHubCommand: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let input: Data?
    public let workingDirectoryURL: URL?
    public init(executableURL: URL, arguments: [String], environment: [String: String], input: Data? = nil, workingDirectoryURL: URL? = nil) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.input = input
        self.workingDirectoryURL = workingDirectoryURL
    }
}

public struct GitHubCommandOutput: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public init(exitCode: Int32, stdout: Data, stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol GitHubCommandRunning: Sendable {
    func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) async throws -> GitHubCommandOutput
}

public struct GitHubProcessRunner: GitHubCommandRunning {
    private let timeoutSeconds: TimeInterval?
    private let outputLimit: Int
    public init(timeoutSeconds: TimeInterval? = nil, outputLimit: Int = 32 * 1024 * 1024) {
        self.timeoutSeconds = timeoutSeconds
        self.outputLimit = max(1, outputLimit)
    }
    public func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) async throws -> GitHubCommandOutput {
        let timeout = timeoutSeconds ?? (command.arguments.prefix(2) == ["auth", "login"] ? 300 : 60)
        let execution = GitHubProcessExecution(timeoutSeconds: timeout, outputLimit: outputLimit)
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { try execution.run(command, onOutput: onOutput) }.value
        } onCancel: { execution.cancel() }
    }
}

/// One nonblocking I/O loop bounds child lifetime and retained pipe descriptors.
private final class GitHubProcessExecution: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let timeoutSeconds: TimeInterval
    private let outputLimit: Int

    init(timeoutSeconds: TimeInterval, outputLimit: Int) {
        self.timeoutSeconds = timeoutSeconds
        self.outputLimit = outputLimit
    }

    func cancel() { lock.withLock { cancelled = true } }

    func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) throws -> GitHubCommandOutput {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.environment = command.environment
        process.currentDirectoryURL = command.workingDirectoryURL
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin
        let handles = [stdout.fileHandleForReading, stdout.fileHandleForWriting,
                       stderr.fileHandleForReading, stderr.fileHandleForWriting,
                       stdin.fileHandleForReading, stdin.fileHandleForWriting]
        defer { for handle in handles { try? handle.close() } }
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        try process.run()
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        try stdin.fileHandleForReading.close()
        for handle in [stdout.fileHandleForReading, stderr.fileHandleForReading, stdin.fileHandleForWriting] {
            let fd = handle.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, timeoutSeconds)
        var output = Data()
        var errors = Data()
        var inputOffset = 0
        var inputClosed = false
        var stopAt: TimeInterval?
        var exitAt: TimeInterval?
        var failure: String?
        var wasCancelled = false
        var killed = false
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if lock.withLock({ cancelled }) { wasCancelled = true }
            if process.isRunning && now >= deadline && failure == nil { failure = "GitHub command timed out. Check the connection and try again." }
            if (wasCancelled || failure != nil) && stopAt == nil {
                stopAt = now
                if process.isRunning { kill(process.processIdentifier, SIGTERM) }
            }
            if let stopAt, (now - stopAt) >= 0.2, !killed {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                killed = true
            }
            readAvailable(stdout.fileHandleForReading.fileDescriptor, into: &output, onOutput: onOutput, failure: &failure)
            readAvailable(stderr.fileHandleForReading.fileDescriptor, into: &errors, onOutput: onOutput, failure: &failure)
            if !inputClosed {
                if let input = command.input, inputOffset < input.count, stopAt == nil {
                    let count = input.withUnsafeBytes { bytes in
                        Darwin.write(stdin.fileHandleForWriting.fileDescriptor, bytes.baseAddress!.advanced(by: inputOffset), min(8192, input.count - inputOffset))
                    }
                    if count > 0 { inputOffset += count }
                    if count < 0 && errno != EAGAIN && errno != EINTR { inputOffset = input.count }
                }
                if inputOffset >= (command.input?.count ?? 0) || stopAt != nil {
                    try? stdin.fileHandleForWriting.close()
                    inputClosed = true
                }
            }
            if !process.isRunning {
                if exitAt == nil { exitAt = now }
                // A descendant can retain stdout/stderr. Close our readers after bounded drain.
                if (now - exitAt!) >= 0.1 { break }
            }
            if let stopAt, (now - stopAt) >= 1 { break }
            usleep(10_000)
        }
        if wasCancelled { throw CancellationError() }
        if let failure { throw GitHubManagementError.unavailable(failure) }
        guard !process.isRunning else { throw GitHubManagementError.unavailable("GitHub command could not be stopped.") }
        return GitHubCommandOutput(exitCode: process.terminationStatus, stdout: output, stderr: errors)
    }

    private func readAvailable(_ fd: Int32, into storage: inout Data,
                               onOutput: @escaping @Sendable (String) -> Void, failure: inout String?) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        // Bound work per iteration so a continuous writer cannot starve cancellation.
        for _ in 0..<8 {
            let count = Darwin.read(fd, &bytes, bytes.count)
            guard count > 0 else { return }
            let remaining = max(0, outputLimit - storage.count)
            let data = Data(bytes.prefix(min(count, remaining)))
            storage.append(data)
            if !data.isEmpty { onOutput(String(decoding: data, as: UTF8.self)) }
            if count > remaining {
                failure = "GitHub output exceeded the supported response size."
                return
            }
        }
    }
}

public protocol GitHubCredentialStoring: Sendable {
    func accounts() throws -> [GitHubAccount]
    func token(for account: GitHubAccount) throws -> String?
    func store(_ token: String, for account: GitHubAccount) throws
}

/// New account connections are stored only in the app's secure credential store.
public struct GitHubKeychainCredentialStore: GitHubCredentialStoring {
    private let service = "studio.vergent.RunnerMonitor.GitHub"
    public init() {}

    public func accounts() throws -> [GitHubAccount] {
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service, kSecReturnAttributes as String: true,
                                  kSecMatchLimit as String: kSecMatchLimitAll]
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let entries = result as? [[String: Any]] else { throw storageError() }
        return entries.compactMap { entry in
            guard let key = entry[kSecAttrAccount as String] as? String else { return nil }
            let parts = key.split(separator: "/", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return GitHubAccount(host: String(parts[0]), login: String(parts[1]))
        }
    }

    public func token(for account: GitHubAccount) throws -> String? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw storageError() }
        return String(data: data, encoding: .utf8)
    }

    public func store(_ token: String, for account: GitHubAccount) throws {
        let data = Data(token.utf8)
        let query = baseQuery(account)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw storageError() }
        } else if update != errSecSuccess { throw storageError() }
    }

    private func baseQuery(_ account: GitHubAccount) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account.id]
    }
    private func storageError() -> GitHubManagementError {
        .authentication("Secure credential storage is unavailable. Unlock the login keychain and connect the account again.")
    }
}

/// Account-bound GitHub requests evolved from the live inventory prototype.
public struct GitHubCLIClient: GitHubManaging {
    public let executableURL: URL?
    private let runner: any GitHubCommandRunning
    private let environment: [String: String]
    private let credentialStore: any GitHubCredentialStoring

    public init(executableURL: URL? = nil, runner: any GitHubCommandRunning = GitHubProcessRunner(), environment: [String: String] = ProcessInfo.processInfo.environment, credentialStore: any GitHubCredentialStoring = GitHubKeychainCredentialStore()) {
        self.executableURL = executableURL ?? Self.findExecutable(environment: environment)
        self.runner = runner
        self.environment = environment
        self.credentialStore = credentialStore
    }

    public func accounts() async throws -> [GitHubAccount] {
        let stored = try credentialStore.accounts()
        guard executableURL != nil else { return stored }
        let result = try await command(["auth", "status", "--json", "hosts"])
        if result.exitCode != 0 && !stored.isEmpty { return stored }
        try check(result)
        let status: AuthStatus = try decode(result.stdout)
        var accounts = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        for (host, identities) in status.hosts {
            for identity in identities {
                guard let login = identity.login, !login.isEmpty else { continue }
                let account = GitHubAccount(host: host, login: login, isActive: identity.active ?? false)
                if accounts[account.id] == nil { accounts[account.id] = account }
            }
        }
        return accounts.values.sorted { $0.id < $1.id }
    }

    public func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] {
        guard Self.validHost(host) else { throw GitHubManagementError.invalidTarget }
        let configuration = FileManager.default.temporaryDirectory.appendingPathComponent("RunnerMonitor-sign-in-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: configuration) }
        var loginEnvironment = cleanEnvironment()
        loginEnvironment["GH_CONFIG_DIR"] = configuration.path
        loginEnvironment.removeValue(forKey: "GH_PROMPT_DISABLED")
        let output = try await command(["auth", "login", "--hostname", host, "--web", "--git-protocol", "https", "--skip-ssh-key", "--scopes", "admin:org"], environment: loginEnvironment, onOutput: { text in
            progress(SecretRedactor.redact(text))
        })
        try check(output)
        let status = try await command(["auth", "status", "--hostname", host, "--json", "hosts"], environment: loginEnvironment)
        try check(status)
        let decoded: AuthStatus = try decode(status.stdout)
        guard let connected = decoded.hosts[host]?.first(where: { $0.active == true }), let login = connected.login else {
            throw GitHubManagementError.authentication("GitHub sign-in did not identify the connected account.")
        }
        let account = GitHubAccount(host: host, login: login)
        let token = try await command(["auth", "token", "--hostname", host, "--user", login], environment: loginEnvironment)
        try check(token)
        let value = String(decoding: token.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw GitHubManagementError.authentication("GitHub sign-in returned no usable credential.") }
        var identityEnvironment = cleanEnvironment()
        identityEnvironment[host == "github.com" ? "GH_TOKEN" : "GH_ENTERPRISE_TOKEN"] = value
        let identity = try await command(["api", "--hostname", host, "user", "--jq", ".login"], environment: identityEnvironment)
        try check(identity, credential: value)
        guard String(decoding: identity.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == login.lowercased() else {
            throw GitHubManagementError.identityMismatch
        }
        // Any gh plaintext fallback exists only in this private temporary directory.
        // Publish the identity only after the app-owned Keychain write succeeds.
        try FileManager.default.removeItem(at: configuration)
        try credentialStore.store(value, for: account)
        return try credentialStore.accounts()
    }

    public func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] {
        let orgPages: [[Organization]] = try decode(try await request("user/orgs?per_page=100", account: account, paginated: true))
        let repoPages: [[Repository]] = try decode(try await request("user/repos?per_page=100", account: account, paginated: true))
        let orgs = orgPages.flatMap { $0 }.map { GitHubRunnerTarget(scope: .organization, owner: $0.login, host: account.host) }
        let repos = repoPages.flatMap { $0 }.filter { $0.permissions?.admin == true }.compactMap { repo -> GitHubRunnerTarget? in
            let parts = repo.fullName.split(separator: "/")
            guard parts.count == 2 else { return nil }
            return GitHubRunnerTarget(scope: .repository, owner: String(parts[0]), repository: String(parts[1]), host: account.host)
        }
        return (orgs + repos).filter(\.isValid).sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    public func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory {
        try validate(target, account: account)
        let pages: [RunnerPage] = try decode(try await request("\(target.apiPath)/runners?per_page=100", account: account, paginated: true))
        let runners = pages.flatMap(\.runners)
        guard target.scope == .organization else {
            return GitHubRunnerInventory(runners: runners, groups: [], groupMessage: "Runner groups are available for organization registrations.")
        }
        do {
            let pages: [GroupPage] = try decode(try await request("orgs/\(target.owner)/actions/runner-groups?per_page=100", account: account, paginated: true))
            var groups: [GitHubRunnerGroup] = []
            for group in pages.flatMap(\.runnerGroups) {
                let members: [RunnerPage] = try decode(try await request("orgs/\(target.owner)/actions/runner-groups/\(group.id)/runners?per_page=100", account: account, paginated: true))
                groups.append(GitHubRunnerGroup(id: group.id, name: group.name, isDefault: group.isDefault, inherited: group.inherited ?? false, runnerIDs: members.flatMap(\.runners).map(\.id)))
            }
            return GitHubRunnerInventory(runners: runners, groups: groups)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return GitHubRunnerInventory(runners: runners, groups: [], groupMessage: SecretRedactor.redact(error.localizedDescription))
        }
    }

    public func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? {
        try validate(target, account: account)
        guard id > 0 else { throw GitHubManagementError.invalidTarget }
        // Establish target access before treating absence as a missing registration.
        return try await inventory(for: target, account: account).runners.first { $0.id == id }
    }

    public func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] {
        try validate(target, account: account)
        return try decode(try await request("\(target.apiPath)/runners/downloads", account: account))
    }

    public func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken {
        try await token("registration-token", target: target, account: account)
    }

    public func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken {
        try await token("remove-token", target: target, account: account)
    }

    public func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] {
        try validate(target, account: account)
        guard runnerID > 0 else { throw GitHubManagementError.invalidTarget }
        let body = try JSONEncoder().encode(LabelInput(labels: labels))
        let response: LabelPage = try decode(try await request("\(target.apiPath)/runners/\(runnerID)/labels", account: account, method: "PUT", input: body))
        return response.labels
    }

    public func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {
        try validate(target, account: account)
        guard target.scope == .organization, runnerID > 0, toGroupID > 0 else { throw GitHubManagementError.invalidTarget }
        _ = try await request("orgs/\(target.owner)/actions/runner-groups/\(toGroupID)/runners/\(runnerID)", account: account, method: "PUT")
    }

    public func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {
        try validate(target, account: account)
        guard runnerID > 0 else { throw GitHubManagementError.invalidTarget }
        _ = try await request("\(target.apiPath)/runners/\(runnerID)", account: account, method: "DELETE")
    }

    private func token(_ kind: String, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken {
        try validate(target, account: account)
        let token: TokenResponse = try decode(try await request("\(target.apiPath)/runners/\(kind)", account: account, method: "POST"))
        return GitHubRunnerToken(value: token.token, expiresAt: token.expiresAt)
    }

    private func request(_ endpoint: String, account: GitHubAccount, method: String = "GET", paginated: Bool = false, input: Data? = nil) async throws -> Data {
        guard Self.validHost(account.host), !account.login.isEmpty else { throw GitHubManagementError.invalidTarget }
        let value: String
        if let stored = try credentialStore.token(for: account) {
            value = stored
        } else {
            let status = try await command(["auth", "status", "--hostname", account.host, "--json", "hosts"])
            try check(status)
            let decoded: AuthStatus = try decode(status.stdout)
            guard let identity = decoded.hosts[account.host]?.first(where: { $0.login?.lowercased() == account.login.lowercased() }),
                  let source = identity.tokenSource?.lowercased(), source.contains("keyring") || source.contains("keychain") else {
                throw GitHubManagementError.authentication("The selected GitHub CLI credential uses insecure or unavailable storage. Connect this account again to store it securely in Runner Monitor.")
            }
            let credential = try await command(["auth", "token", "--hostname", account.host, "--user", account.login])
            try check(credential)
            value = String(decoding: credential.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !value.isEmpty else { throw GitHubManagementError.authentication("The selected account has no usable credential.") }
        var boundEnvironment = cleanEnvironment()
        boundEnvironment[account.host == "github.com" ? "GH_TOKEN" : "GH_ENTERPRISE_TOKEN"] = value
        let identity = try await command(["api", "--hostname", account.host, "user", "--jq", ".login"], environment: boundEnvironment)
        try check(identity, credential: value)
        guard String(decoding: identity.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == account.login.lowercased() else {
            throw GitHubManagementError.identityMismatch
        }
        var arguments = ["api", "--hostname", account.host, "--method", method, "-H", "Accept: application/vnd.github+json"]
        if paginated { arguments += ["--paginate", "--slurp"] }
        if input != nil { arguments += ["--input", "-"] }
        arguments.append(endpoint)
        let response = try await command(arguments, environment: boundEnvironment, input: input)
        try check(response, credential: value)
        return response.stdout
    }

    private func command(_ arguments: [String], environment: [String: String]? = nil, input: Data? = nil, onOutput: @escaping @Sendable (String) -> Void = { _ in }) async throws -> GitHubCommandOutput {
        guard let executableURL else { throw GitHubManagementError.cliUnavailable }
        do {
            return try await runner.run(GitHubCommand(executableURL: executableURL, arguments: arguments, environment: environment ?? cleanEnvironment(), input: input), onOutput: onOutput)
        } catch is CancellationError { throw CancellationError() }
        catch { throw GitHubManagementError.unavailable(SecretRedactor.redact(error.localizedDescription)) }
    }

    private func cleanEnvironment() -> [String: String] {
        var result = environment
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_HOST", "GH_DEBUG"] { result.removeValue(forKey: key) }
        result["GH_PROMPT_DISABLED"] = "1"
        result["GH_NO_UPDATE_NOTIFIER"] = "1"
        return result
    }

    private func check(_ result: GitHubCommandOutput, credential: String? = nil) throws {
        guard result.exitCode != 0 else { return }
        var message = String(decoding: result.stderr.isEmpty ? result.stdout : result.stderr, as: UTF8.self)
        if let credential { message = message.replacingOccurrences(of: credential, with: "<REDACTED>") }
        message = String(SecretRedactor.redact(message).prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        if message.contains("HTTP 401") || message.contains("not logged") || message.contains("authentication") || message.contains("no oauth token") {
            throw GitHubManagementError.authentication(message)
        }
        if message.contains("HTTP 403") || message.contains("HTTP 404") {
            throw GitHubManagementError.permission(message)
        }
        throw GitHubManagementError.unavailable(message)
    }

    private func validate(_ target: GitHubRunnerTarget, account: GitHubAccount) throws {
        guard target.isValid, target.host == account.host else { throw GitHubManagementError.invalidTarget }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid GitHub expiry")
            }
            return date
        }
        do { return try decoder.decode(T.self, from: data) }
        catch { throw GitHubManagementError.unavailable("GitHub returned an unexpected response. Refresh and try again.") }
    }

    private static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-").contains)
    }

    private static func findExecutable(environment: [String: String]) -> URL? {
        let directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return directories.map { URL(fileURLWithPath: $0).appendingPathComponent("gh") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private struct AuthStatus: Decodable { let hosts: [String: [AuthAccount]] }
    private struct AuthAccount: Decodable { let login: String?; let active: Bool?; let state: String?; let tokenSource: String? }
    private struct Organization: Decodable { let login: String }
    private struct Repository: Decodable { let fullName: String; let permissions: Permissions? }
    private struct Permissions: Decodable { let admin: Bool? }
    private struct RunnerPage: Decodable { let runners: [GitHubRemoteRunner] }
    private struct GroupPage: Decodable { let runnerGroups: [GroupResponse] }
    private struct GroupResponse: Decodable { let id: Int; let name: String; let `default`: Bool; let inherited: Bool?; var isDefault: Bool { `default` } }
    private struct LabelInput: Encodable { let labels: [String] }
    private struct LabelPage: Decodable { let labels: [GitHubRunnerLabel] }
    private struct TokenResponse: Decodable { let token: String; let expiresAt: Date }
}
