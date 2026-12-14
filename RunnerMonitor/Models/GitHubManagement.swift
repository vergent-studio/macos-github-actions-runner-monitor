import Foundation

public struct GitHubAccount: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let host: String
    public let login: String
    public let isActive: Bool
    public var id: String { "\(host.lowercased())/\(login.lowercased())" }
    public init(host: String = "github.com", login: String, isActive: Bool = false) {
        self.host = host.lowercased()
        self.login = login
        self.isActive = isActive
    }
}

public enum GitHubRunnerScope: String, Codable, Sendable, CaseIterable {
    case organization
    case repository
}

public struct GitHubRunnerTarget: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let scope: GitHubRunnerScope
    public let owner: String
    public let repository: String?
    public let host: String
    public var id: String { "\(host.lowercased())/\(scope.rawValue)/\(displayName.lowercased())" }
    public var displayName: String { repository.map { "\(owner)/\($0)" } ?? owner }
    public var registrationURL: URL { URL(string: "https://\(host)/\(displayName)")! }
    public var apiPath: String { scope == .organization ? "orgs/\(owner)/actions" : "repos/\(owner)/\(repository ?? "")/actions" }
    public init(scope: GitHubRunnerScope, owner: String, repository: String? = nil, host: String = "github.com") {
        self.scope = scope
        self.owner = owner
        self.repository = repository
        self.host = host.lowercased()
    }
    public static func fromRegistrationURL(_ value: String?) -> Self? {
        guard let value, let url = URL(string: value), url.scheme == "https", let host = url.host else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let result = Self(scope: parts.count == 1 ? .organization : .repository, owner: parts[0], repository: parts.count == 2 ? parts[1] : nil, host: host)
        return result.isValid ? result : nil
    }
    public var isValid: Bool {
        let hostAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        func segment(_ value: String) -> Bool { !value.isEmpty && value != "." && value != ".." && value.unicodeScalars.allSatisfy(allowed.contains) }
        return !host.isEmpty && host.unicodeScalars.allSatisfy(hostAllowed.contains) && segment(owner) &&
            (scope == .organization ? repository == nil : repository.map(segment) == true)
    }
}

public struct GitHubRunnerLabel: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let name: String
    public let type: String
    public var isCustom: Bool { type == "custom" }
    public init(id: Int, name: String, type: String) { self.id = id; self.name = name; self.type = type }
}

public struct GitHubRemoteRunner: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let name: String
    public let status: String
    public let busy: Bool
    public let os: String
    public let labels: [GitHubRunnerLabel]
    public init(id: Int, name: String, status: String, busy: Bool, os: String = "osx", labels: [GitHubRunnerLabel] = []) {
        self.id = id
        self.name = name
        self.status = status
        self.busy = busy
        self.os = os
        self.labels = labels
    }
}

public struct GitHubRunnerGroup: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let name: String
    public let isDefault: Bool
    public let inherited: Bool
    public let runnerIDs: [Int]
    public init(id: Int, name: String, isDefault: Bool = false, inherited: Bool = false, runnerIDs: [Int] = []) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.inherited = inherited
        self.runnerIDs = runnerIDs
    }
}

public struct GitHubRunnerInventory: Sendable, Equatable {
    public let runners: [GitHubRemoteRunner]
    public let groups: [GitHubRunnerGroup]
    public let groupMessage: String?
    public init(runners: [GitHubRemoteRunner], groups: [GitHubRunnerGroup], groupMessage: String? = nil) {
        self.runners = runners
        self.groups = groups
        self.groupMessage = groupMessage
    }
}

public struct GitHubRunnerToken: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String
    public let expiresAt: Date
    public var description: String { "GitHub runner credential (redacted)" }
    public var debugDescription: String { description }
    public init(value: String, expiresAt: Date) { self.value = value; self.expiresAt = expiresAt }
}

public enum GitHubManagementError: LocalizedError, Sendable, Equatable {
    case cliUnavailable
    case authentication(String)
    case permission(String)
    case unavailable(String)
    case invalidTarget
    case identityMismatch
    public var errorDescription: String? {
        switch self {
        case .cliUnavailable: "GitHub CLI is unavailable. Install GitHub CLI, then refresh accounts."
        case .authentication(let message): "GitHub sign-in is required. \(message)"
        case .permission(let message): "GitHub access was denied. \(message)"
        case .unavailable(let message): "GitHub is unavailable. \(message)"
        case .invalidTarget: "Choose a valid GitHub account and registration target."
        case .identityMismatch: "GitHub returned a different account. Refresh accounts and select the intended identity."
        }
    }
}

public struct GitHubRunnerDownload: Codable, Sendable, Equatable {
    public let os: String
    public let architecture: String
    public let downloadURL: URL
    public let sha256Checksum: String?
    public init(os: String, architecture: String, downloadURL: URL, sha256Checksum: String?) {
        self.os = os
        self.architecture = architecture
        self.downloadURL = downloadURL
        self.sha256Checksum = sha256Checksum
    }
    enum CodingKeys: String, CodingKey {
        case os, architecture
        case downloadURL = "downloadUrl"
        case sha256Checksum
    }
}

public protocol GitHubManaging: Sendable {
    func accounts() async throws -> [GitHubAccount]
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount]
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget]
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner?
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload]
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken
    func setCustomLabels(_ labels: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel]
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws
}
