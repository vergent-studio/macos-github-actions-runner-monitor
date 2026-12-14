import Foundation

public struct GitHubCommand: Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    public let input: Data?
    public init(executableURL: URL, arguments: [String], environment: [String: String], input: Data? = nil) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.input = input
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
    public init() {}
    public func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) async throws -> GitHubCommandOutput {
        let execution = GitHubProcessExecution()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { try execution.run(command, onOutput: onOutput) }.value
        } onCancel: { execution.cancel() }
    }
}

/// Cancellation and pipe draining remain off the main actor.
private final class GitHubProcessExecution: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            if process?.isRunning == true { process?.terminate() }
        }
    }

    func run(_ command: GitHubCommand, onOutput: @escaping @Sendable (String) -> Void) throws -> GitHubCommandOutput {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.environment = command.environment
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin
        try lock.withLock {
            if cancelled { throw CancellationError() }
            self.process = process
            try process.run()
        }
        let output = GitHubOutputBuffer()
        let errors = GitHubOutputBuffer()
        let drains = DispatchGroup()
        for (pipe, buffer) in [(stdout, output), (stderr, errors)] {
            drains.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { drains.leave() }
                while let data = try? pipe.fileHandleForReading.read(upToCount: 8192), !data.isEmpty {
                    buffer.append(data)
                    onOutput(String(decoding: data, as: UTF8.self))
                }
            }
        }
        if let input = command.input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        drains.wait()
        if lock.withLock({ cancelled }) { throw CancellationError() }
        guard !output.exceededLimit && !errors.exceededLimit else {
            throw GitHubManagementError.unavailable("GitHub output exceeded the supported response size.")
        }
        return GitHubCommandOutput(exitCode: process.terminationStatus, stdout: output.data, stderr: errors.data)
    }
}

private final class GitHubOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    private var overflow = false
    private let limit = 32 * 1024 * 1024
    var data: Data { lock.withLock { storage } }
    var exceededLimit: Bool { lock.withLock { overflow } }
    func append(_ data: Data) {
        lock.withLock {
            let remaining = max(0, limit - storage.count)
            storage.append(data.prefix(remaining))
            if data.count > remaining { overflow = true }
        }
    }
}

/// Account-bound GitHub requests evolved from the live inventory prototype.
public struct GitHubCLIClient: GitHubManaging {
    public let executableURL: URL?
    private let runner: any GitHubCommandRunning
    private let environment: [String: String]

    public init(executableURL: URL? = nil, runner: any GitHubCommandRunning = GitHubProcessRunner(), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.executableURL = executableURL ?? Self.findExecutable(environment: environment)
        self.runner = runner
        self.environment = environment
    }

    public func accounts() async throws -> [GitHubAccount] {
        let result = try await command(["auth", "status", "--json", "hosts"])
        // JSON mode returns zero for invalid individual accounts; retain identities
        // so a request can explain which account needs reauthentication.
        try check(result)
        let status: AuthStatus = try decode(result.stdout)
        return status.hosts.flatMap { host, accounts in
            accounts.compactMap { account -> GitHubAccount? in
                guard let login = account.login, !login.isEmpty else { return nil }
                return GitHubAccount(host: host, login: login, isActive: account.active ?? false)
            }
        }.sorted { $0.id < $1.id }
    }

    public func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] {
        guard Self.validHost(host) else { throw GitHubManagementError.invalidTarget }
        var loginEnvironment = cleanEnvironment()
        loginEnvironment.removeValue(forKey: "GH_PROMPT_DISABLED")
        let output = try await command(["auth", "login", "--hostname", host, "--web", "--git-protocol", "https", "--skip-ssh-key"], environment: loginEnvironment, onOutput: { text in
            progress(SecretRedactor.redact(text))
        })
        try check(output)
        let status = try await command(["auth", "status", "--hostname", host, "--json", "hosts"])
        try check(status)
        let decoded: AuthStatus = try decode(status.stdout)
        if decoded.hosts[host]?.contains(where: { account in
            let source = account.tokenSource ?? ""
            return !source.contains("keyring") && !source.contains("keychain")
        }) == true {
            throw GitHubManagementError.authentication("GitHub CLI could not use secure credential storage. Review its credential storage before continuing.")
        }
        return try await accounts()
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
        let credential = try await command(["auth", "token", "--hostname", account.host, "--user", account.login])
        try check(credential)
        let value = String(decoding: credential.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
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
