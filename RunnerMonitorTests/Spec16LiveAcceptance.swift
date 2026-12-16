import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Authorized disposable runner acceptance")
struct Spec16LiveAcceptance {
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RUN_SPEC16_LIVE_ACCEPTANCE"] == "authorized"))
    func exerciseManagement() async throws {
        let fm = FileManager.default
        let suffix = UUID().uuidString.lowercased().prefix(8)
        let name = "codex-spec16-validation-\(suffix)"
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().appendingPathComponent(name, isDirectory: true)
        let initial = root.appendingPathComponent("runner-validation")
        let moved = root.appendingPathComponent("runner-relocated")
        let owner = try #require(ProcessInfo.processInfo.environment["SPEC16_LIVE_OWNER"])
        let repository = try #require(ProcessInfo.processInfo.environment["SPEC16_LIVE_REPOSITORY"])
        let login = try #require(ProcessInfo.processInfo.environment["SPEC16_LIVE_LOGIN"])
        let repo = GitHubRunnerTarget(scope: .repository, owner: owner, repository: repository)
        let org = GitHubRunnerTarget(scope: .organization, owner: owner)
        let provider = GitHubCLIClient()
        let account = try #require(try await provider.accounts().first { $0.login == login && $0.host == "github.com" })
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnJobs")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppState(userDefaults: defaults, autoStartLoop: false, githubProvider: provider, setupBackupRootURL: root.appendingPathComponent("backups"))
        let policy = RunnerSupervisionSettings(runAtLoad: false, keepAlive: false, throttleInterval: 30, shouldBeRunning: true)
        var failure: (any Error)?
        var ownedServices: Set<String> = []
        do {
            let config = RunnerRegistrationConfiguration(account: account, target: org, name: name, workDirectory: "_work", labels: [name], includeDefaultLabels: false)
            try await finished(app, app.submitRunnerInstallation(.init(directoryURL: initial, configuration: config, supervision: policy)), "install")
            await app.performRefresh()
            var runner = try #require(app.runners.first)
            #expect(runner.status == .idle)
            if let name = runner.serviceConfig?.serviceName { ownedServices.insert(name) }
            let repositoryID = try #require(runner.registration?.agentId)
            var remote = try #require(try await provider.runner(id: repositoryID, target: org, account: account))
            #expect(remote.labels.allSatisfy { $0.isCustom })
            await app.loadRunnerMetadata(for: runner.id, account: account)
            let snapshot = try #require(app.metadata.snapshots[runner.id])
            try await finished(app, app.submitMetadataChange(for: runner.id, review: .init(snapshot: snapshot, customLabels: [name, name + "-edited"], groupID: snapshot.groupID)), "labels")
            let renamed = RunnerRegistrationConfiguration(account: account, target: org, name: name + "-renamed", workDirectory: "_edited_work", labels: [name, name + "-edited"], includeDefaultLabels: false)
            let change = RunnerRegistrationTransitionRequest(sourceAccount: account, destination: renamed, supervision: policy)
            try await finished(app, app.submitRegistrationChange(for: runner.id, request: change), "rename/work-directory")
            await app.performRefresh()
            runner = try #require(app.runners.first)
            if let name = runner.serviceConfig?.serviceName { ownedServices.insert(name) }
            #expect(runner.registration?.agentName == name + "-renamed")
            #expect(runner.registration?.workFolder == "_edited_work")
            let migration = try await app.prepareRegistrationMigration(for: runner.id, sourceAccount: account, destinationAccount: account, destinationTarget: repo, destinationGroupName: nil)
            try await finished(app, app.submitRegistrationMigration(for: runner.id, request: migration), "organization-to-repository")
            await app.performRefresh()
            runner = try #require(app.runners.first)
            if let name = runner.serviceConfig?.serviceName { ownedServices.insert(name) }
            let organizationID = try #require(runner.registration?.agentId)
            remote = try #require(try await provider.runner(id: organizationID, target: repo, account: account))
            #expect(remote.labels.allSatisfy { $0.isCustom })
            try await finished(app, app.submitRunnerRelocation(for: runner.id, destinationURL: moved), "relocate")
            await app.performRefresh()
            runner = try #require(app.runners.first)
            #expect(runner.directoryURL.path == moved.path)
            try await finished(app, app.submitRunnerRemoval(for: runner.id, request: .init(account: account, removeRegistration: true, uninstallService: true, deleteInstallation: true, deleteWorkFiles: true)), "remove")
            #expect(!fm.fileExists(atPath: moved.path))
        } catch { failure = error; print("LIVE acceptance interrupted: \(SecretRedactor.redact(error.localizedDescription))") }
        // Cleanup is restricted to this run's exact generated names and private root.
        await app.performRefresh()
        for runner in app.runners where runner.directoryURL.path.hasPrefix(root.path + "/") {
            if let name = runner.serviceConfig?.serviceName { ownedServices.insert(name) }
            do { try await finished(app, app.submitRunnerRemoval(for: runner.id, request: .init(account: account, removeRegistration: true, uninstallService: true, deleteInstallation: true, deleteWorkFiles: true)), "cleanup") }
            catch { print("LIVE local cleanup failed: \(SecretRedactor.redact(error.localizedDescription))"); if failure == nil { failure = error } }
        }
        for target in [repo, org] {
            let inventory = try await provider.inventory(for: target, account: account)
            for runner in inventory.runners where [name, name + "-renamed"].contains(runner.name) {
                try await provider.removeRunner(runner.id, target: target, account: account)
                print("LIVE removed owned residual registration \(runner.id)")
            }
            #expect(try await provider.inventory(for: target, account: account).runners.allSatisfy { ![name, name + "-renamed"].contains($0.name) })
        }
        let agents = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        #expect(try fm.contentsOfDirectory(atPath: agents.path).allSatisfy { !$0.contains(name) })
        for service in ownedServices where service.contains(name) {
            let logs = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs").appendingPathComponent(service)
            if fm.fileExists(atPath: logs.path), logs.resolvingSymlinksInPath() == logs { try fm.removeItem(at: logs) }
        }
        defaults.removePersistentDomain(forName: name)
        if fm.fileExists(atPath: initial.path) || fm.fileExists(atPath: moved.path) {
            print("LIVE retained private installation for inspection: \(root.path)")
        } else { try fm.removeItem(at: root) }
        if let failure { throw failure }
        print("LIVE acceptance complete; generated resources removed: \(name)")
    }

    @MainActor
    private func finished(_ app: AppState, _ submitted: UUID?, _ stage: String) async throws {
        let id = try #require(submitted)
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        while ContinuousClock.now < deadline {
            if case .completed(let result) = app.managementOperations[id]?.state {
                print("LIVE \(stage): \(result.outcome) — \(result.message)")
                if !result.succeeded { throw LiveFailure(message: result.message + " " + (result.recoveryInstructions ?? "")) }
                try await Task.sleep(for: .milliseconds(100))
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw LiveFailure(message: "Timed out during \(stage)")
    }
}
private struct LiveFailure: LocalizedError { let message: String; var errorDescription: String? { message } }
