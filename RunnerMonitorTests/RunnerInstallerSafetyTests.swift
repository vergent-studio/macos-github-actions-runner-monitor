import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Official runner tool safety")
struct RunnerInstallerSafetyTests {
    @Test("Cancelling official configuration stops its process promptly")
    func cancellingConfigurationStopsTool() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("config.sh")
        try "#!/bin/bash\nexec /bin/sleep 10\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let task = Task {
            try await RunnerInstaller().configure(at: directory, configuration: .init(account: .init(login: "operator"), target: .init(scope: .organization, owner: "example-org"), name: "fixture", workDirectory: "_work"), token: .init(value: "fixture-secret", expiresAt: Date().addingTimeInterval(300)), progress: { _ in })
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled configuration must not complete")
        } catch is CancellationError {} catch { Issue.record("Expected cancellation, received \(error)") }
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test("A stalled official configuration command has a bounded lifetime")
    func stalledConfigurationTimesOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("config.sh")
        try "#!/bin/bash\ntrap '' TERM\nwhile true; do /bin/sleep 1; done\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let installer = RunnerInstaller(processRunner: GitHubProcessRunner(timeoutSeconds: 0.05))
        let configuration = RunnerRegistrationConfiguration(account: .init(login: "operator"), target: .init(scope: .organization, owner: "example-org"), name: "fixture", workDirectory: "_work")
        let start = ContinuousClock.now
        do {
            _ = try await installer.configure(at: directory, configuration: configuration, token: .init(value: "fixture-secret", expiresAt: Date().addingTimeInterval(300)), progress: { _ in })
            Issue.record("A stalled tool must fail rather than complete")
        } catch {
            #expect(error.localizedDescription.contains("timed out"))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        #expect(start.duration(to: .now) < .seconds(3))
    }
}
