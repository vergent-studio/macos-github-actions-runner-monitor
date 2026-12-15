import CryptoKit
import Foundation

public struct RunnerInstaller: RunnerInstalling {
    public static var hostArchitecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x64"
        #endif
    }

    private let download: @Sendable (URL) async throws -> (URL, URLResponse)
    public init(download: @escaping @Sendable (URL) async throws -> (URL, URLResponse) = { try await URLSession.shared.download(from: $0) }) {
        self.download = download
    }

    public func prepareDistribution(_ package: GitHubRunnerDownload, at directory: URL, progress: @escaping @Sendable (String) async -> Void) async throws {
        guard package.os == "osx", ["arm64", "x64"].contains(package.architecture), package.downloadURL.scheme == "https", package.downloadURL.host == "github.com", package.downloadURL.user == nil, package.downloadURL.password == nil, package.downloadURL.path.hasPrefix("/actions/runner/releases/download/"), package.downloadURL.lastPathComponent.hasPrefix("actions-runner-osx-\(package.architecture)-"), package.downloadURL.path.hasSuffix(".tar.gz"), let expected = package.sha256Checksum?.lowercased(), expected.count == 64, expected.allSatisfy({ $0.isHexDigit }) else {
            throw RunnerInstallationError.invalid("GitHub did not return a verified official macOS runner package.")
        }
        let fm = FileManager.default
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        let staging = parent.appendingPathComponent(".runner-monitor-stage-\(UUID().uuidString)")
        guard (try? fm.attributesOfItem(atPath: directory.path)) == nil else { throw RunnerInstallationError.invalid("The runner installation destination already exists.") }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        await progress("Downloading the official macOS runner package…")
        let (download, response) = try await download(package.downloadURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else { throw RunnerInstallationError.invalid("The runner package download failed. Retry after checking the GitHub connection.") }
        let archive = staging.appendingPathComponent("runner.tar.gz")
        try fm.moveItem(at: download, to: archive)
        await progress("Verifying the runner package checksum…")
        try await Task.detached {
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() }
            var digest = SHA256()
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
            let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw RunnerInstallationError.invalid("The runner package checksum did not match GitHub. The package was discarded; retry the download.") }
        }.value
        try Task.checkCancellation()
        await progress("Extracting the verified runner package…")
        let extracted = staging.appendingPathComponent("installation")
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
        let listing = try await Self.run(executable: URL(fileURLWithPath: "/usr/bin/tar"), arguments: ["-tzf", archive.path], directory: staging, failOnTruncation: true)
        guard listing.split(separator: "\n").allSatisfy({ path in
            !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
        }) else { throw RunnerInstallationError.invalid("The runner archive contains an unsafe path.") }
        _ = try await Self.run(executable: URL(fileURLWithPath: "/usr/bin/tar"), arguments: ["-xzf", archive.path, "--no-same-owner", "--no-same-permissions", "--safe-writes", "-C", extracted.path], directory: staging)
        try Self.validateExtractedInstallation(extracted)
        try Task.checkCancellation()
        guard directory.deletingLastPathComponent().resolvingSymlinksInPath() == parent.resolvingSymlinksInPath(), (try? fm.attributesOfItem(atPath: directory.path)) == nil else { throw RunnerInstallationError.invalid("The destination changed during download. Review the installation directory again.") }
        try fm.moveItem(at: extracted, to: directory)
    }

    public func configure(at directory: URL, configuration: RunnerRegistrationConfiguration, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws -> RunnerRegistration {
        try Self.validateScript(directory.appendingPathComponent("config.sh"), in: directory)
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".runner").path) else { throw RunnerInstallationError.invalid("This runner is already configured. Resume its service setup or use the edit flow.") }
        var arguments = ["--unattended", "--url", configuration.target.registrationURL.absoluteString, "--name", configuration.name, "--work", configuration.workDirectory]
        if !configuration.labels.isEmpty { arguments += ["--labels", configuration.labels.joined(separator: ",")] }
        if let group = configuration.groupName { arguments += ["--runnergroup", group] }
        if !configuration.includeDefaultLabels { arguments += ["--no-default-labels"] }
        _ = try await Self.run(executable: directory.appendingPathComponent("config.sh"), arguments: arguments, directory: directory, token: token)
        let url = directory.appendingPathComponent(".runner")
        try Self.validateRegularFile(url, in: directory)
        var data = try Data(contentsOf: url)
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
        let registration = try JSONDecoder().decode(RunnerRegistration.self, from: data)
        guard registration.agentId > 0, registration.agentName == configuration.name, registration.workFolder == configuration.workDirectory, GitHubRunnerTarget.fromRegistrationURL(registration.gitHubUrl)?.id == configuration.target.id else { throw RunnerInstallationError.invalid("The official configuration result differs from the reviewed runner settings.") }
        return registration
    }

    public func removeConfiguration(at directory: URL, token: GitHubRunnerToken, progress: @escaping @Sendable (String) async -> Void) async throws {
        try Self.validateScript(directory.appendingPathComponent("config.sh"), in: directory)
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".service").path) else { throw RunnerInstallationError.invalid("Uninstall this runner's local service before removing its registration.") }
        await progress("Removing the runner registration through the official configuration tool…")
        _ = try await Self.run(executable: directory.appendingPathComponent("config.sh"), arguments: ["remove"], directory: directory, token: token)
        guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".runner").path), !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".credentials").path) else { throw RunnerInstallationError.invalid("Runner removal completed with retained registration files. Inspect the runner before configuring it again.") }
    }

    private static func validateExtractedInstallation(_ directory: URL) throws {
        guard let iterator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { throw RunnerInstallationError.invalid("The extracted installation cannot be inspected.") }
        for case let entry as URL in iterator {
            let resolved = entry.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(directory.path + "/") else { throw RunnerInstallationError.invalid("The runner archive contains a link outside its installation.") }
        }
        for name in ["config.sh", "run.sh", "env.sh", "bin/Runner.Listener", "bin/runsvc.sh", "bin/RunnerService.js", "bin/actions.runner.plist.template"] {
            try validateRegularFile(directory.appendingPathComponent(name), in: directory)
        }
        try validateScript(directory.appendingPathComponent("config.sh"), in: directory)
    }

    private static func validateRegularFile(_ url: URL, in directory: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, url.resolvingSymlinksInPath().path.hasPrefix(directory.path + "/") else { throw RunnerInstallationError.invalid("The runner installation has an invalid required file.") }
    }

    private static func validateScript(_ url: URL, in directory: URL) throws {
        try validateRegularFile(url, in: directory)
        guard FileManager.default.isExecutableFile(atPath: url.path) else { throw RunnerInstallationError.invalid("The official runner configuration script is not executable.") }
    }

    private static func run(executable: URL, arguments: [String], directory: URL, token: GitHubRunnerToken? = nil, failOnTruncation: Bool = false) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = directory
            var environment = ProcessInfo.processInfo.environment.filter { key, _ in
                !key.hasPrefix("ACTIONS_RUNNER_INPUT_") && !["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_DEBUG", "RUNNER_ALLOW_RUNASROOT", "GITHUB_ACTIONS_RUNNER_SERVICE_TEMPLATE"].contains(key)
            }
            if let token {
                guard token.expiresAt > Date() else { throw RunnerInstallationError.invalid("The runner configuration credential expired. Retry with a fresh credential.") }
                environment["ACTIONS_RUNNER_INPUT_TOKEN"] = token.value
            }
            environment["PATH"] = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            var tail = Data()
            var wasTruncated = false
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 8192), !chunk.isEmpty {
                tail.append(chunk)
                if tail.count > 1024 * 1024 {
                    wasTruncated = true
                    tail.removeFirst(tail.count - 1024 * 1024)
                }
            }
            process.waitUntilExit()
            if failOnTruncation && wasTruncated { throw RunnerInstallationError.invalid("The runner archive listing exceeded the supported inspection limit.") }
            var output = String(decoding: tail, as: UTF8.self)
            if let token { output = output.replacingOccurrences(of: token.value, with: "<redacted>") }
            output = SecretRedactor.redact(output)
            guard process.terminationStatus == 0 else {
                throw RunnerInstallationError.invalid("Runner tool exited with status \(process.terminationStatus). \(String(output.suffix(2000)))")
            }
            return output
        }.value
    }
}
