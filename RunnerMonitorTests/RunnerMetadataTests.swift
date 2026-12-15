import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Runner metadata editing")
struct RunnerMetadataTests {
    @MainActor
    @Test("A reviewed label change preserves system labels and verifies remote state")
    func updatesLabels() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let before = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: before, customLabels: ["metal"], groupID: 1)
        let operationID = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, operationID)
        #expect(app.managementOperations[operationID]?.state == .completed(.init(outcome: .succeeded, message: "Runner metadata updated.", completedSteps: ["Custom labels updated.", "Remote runner metadata verified."])))
        let after = try #require(app.metadata.snapshots[runner.id])
        #expect(after.runner.labels.filter(\.isCustom).map(\.name) == ["metal"])
        #expect(after.runner.labels.filter { !$0.isCustom }.map(\.name) == ["self-hosted", "macOS"])
    }
}

private struct MetadataFixture {
    let root: URL
    let defaults: UserDefaults
    let suite: String
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("MetadataFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("runner-1/bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("LaunchAgents"), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["agentId": 71, "agentName": "local-runner", "gitHubUrl": "https://github.com/example-org"])
        try data.write(to: root.appendingPathComponent("runner-1/.runner"))
        for name in [".credentials", "run.sh", "config.sh", "runsvc.sh", "bin/Runner.Listener"] {
            try Data().write(to: root.appendingPathComponent("runner-1/\(name)"))
        }
        suite = "RunnerMetadataTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(root.path, forKey: "RunnerMonitor.discoveryRootPath")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnFailures")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnRestarts")
        defaults.set(false, forKey: "RunnerMonitor.notifyOnJobs")
    }
    @MainActor func app(provider: any GitHubManaging) -> AppState {
        AppState(userDefaults: defaults, discovery: RunnerDiscovery(launchAgentsDirectoryURL: root.appendingPathComponent("LaunchAgents")), autoStartLoop: false, githubProvider: provider)
    }
    @MainActor func wait(_ app: AppState, _ id: UUID) async {
        for _ in 0..<200 {
            if app.managementOperations[id]?.state.isFinished == true { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Metadata operation did not finish")
    }
    func clean() { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
}

private actor MetadataGitHubFixture: GitHubManaging {
    static let account = GitHubAccount(host: "github.com", login: "operator")
    private var labels = [GitHubRunnerLabel(id: 1, name: "self-hosted", type: "read-only"), GitHubRunnerLabel(id: 2, name: "macOS", type: "read-only"), GitHubRunnerLabel(id: 3, name: "old-label", type: "custom")]
    private var groupID = 1
    private var labelWrites = 0
    private var groupWrites = 0
    private var failGroupOnce = false
    private var denied = false
    private var supportGroups = true
    private var delayLabels = false
    private var inventoryHook: (@Sendable () throws -> Void)?
    func changeDuringInventory(_ hook: @escaping @Sendable () throws -> Void) { inventoryHook = hook }
    private var lastWriteAccount: String?
    static let secondAccount = GitHubAccount(host: "github.com", login: "second-operator")
    func configure(failGroupOnce: Bool = false, denied: Bool = false, supportGroups: Bool = true) {
        self.failGroupOnce = failGroupOnce
        self.denied = denied
        self.supportGroups = supportGroups
    }
    func delayLabelWrites() { delayLabels = true }
    func lastWriteIdentity() -> String? { lastWriteAccount }
    func writeCounts() -> (Int, Int) { (labelWrites, groupWrites) }
    func externallyChangeLabels() { labels = [.init(id: 200, name: "external-change", type: "custom")] }
    func accounts() async throws -> [GitHubAccount] { [Self.account, Self.secondAccount] }
    func connectAccount(host: String, progress: @escaping @Sendable (String) -> Void) async throws -> [GitHubAccount] { [Self.account] }
    func targets(for account: GitHubAccount) async throws -> [GitHubRunnerTarget] { [.init(scope: .organization, owner: "example-org")] }
    func inventory(for target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerInventory {
        if let inventoryHook { self.inventoryHook = nil; try inventoryHook() }
        if denied { throw GitHubManagementError.permission("Runner write permission was revoked.") }
        return .init(runners: [.init(id: 71, name: "local-runner", status: "online", busy: true, labels: labels)], groups: supportGroups ? [.init(id: 1, name: "Default", runnerIDs: groupID == 1 ? [71] : []), .init(id: 2, name: "Build", runnerIDs: groupID == 2 ? [71] : [])] : [], groupMessage: supportGroups ? nil : "Runner groups unavailable")
    }
    func runner(id: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRemoteRunner? { try await inventory(for: target, account: account).runners.first }
    func downloads(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerDownload] { [] }
    func registrationToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func removalToken(target: GitHubRunnerTarget, account: GitHubAccount) async throws -> GitHubRunnerToken { throw CancellationError() }
    func setCustomLabels(_ values: [String], runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws -> [GitHubRunnerLabel] {
        if delayLabels { try await Task.sleep(for: .milliseconds(100)) }
        lastWriteAccount = account.id
        labelWrites += 1
        labels = labels.filter { !$0.isCustom } + values.enumerated().map { .init(id: 100 + $0.offset, name: $0.element, type: "custom") }
        return labels
    }
    func moveRunner(_ runnerID: Int, toGroupID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws {
        if failGroupOnce { failGroupOnce = false; throw GitHubManagementError.permission("Group update denied") }
        groupWrites += 1
        groupID = toGroupID
    }
    func removeRunner(_ runnerID: Int, target: GitHubRunnerTarget, account: GitHubAccount) async throws { throw CancellationError() }
}


extension RunnerMetadataTests {
    @MainActor
    @Test("Unchanged saves verify and preserve the selected per-runner account")
    func unchangedAndAccountPersistence() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.secondAccount)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: snapshot, customLabels: snapshot.customLabels, groupID: snapshot.groupID)
        let id = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, id)
        let counts = await provider.writeCounts()
        #expect(counts.0 == 0 && counts.1 == 0)
        #expect(app.metadata.preferredAccountID(for: runner) == MetadataGitHubFixture.secondAccount.id)
        let reopened = fixture.app(provider: provider)
        await reopened.performRefresh()
        await reopened.loadRunnerMetadata(for: runner.id)
        #expect(reopened.metadata.snapshots[runner.id]?.account.id == MetadataGitHubFixture.secondAccount.id)
    }

    @MainActor
    @Test("Partial updates retain completed steps and retry only remaining metadata")
    func retriesPartialChange() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        await provider.configure(failGroupOnce: true)
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: snapshot, customLabels: ["metal"], groupID: 2)
        let failed = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, failed)
        guard case .completed(let partial) = app.managementOperations[failed]?.state else { Issue.record("Expected completed operation"); return }
        #expect(partial.outcome == .failed)
        #expect(partial.completedSteps == ["Custom labels updated."])
        let retry = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, retry)
        let counts = await provider.writeCounts()
        #expect(counts.0 == 1 && counts.1 == 1)
        #expect(app.metadata.snapshots[runner.id]?.groupID == 2)
    }

    @MainActor
    @Test("Revoked access and external changes prevent reviewed metadata overwrites")
    func rejectsStaleOrUnauthorizedReview() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: snapshot, customLabels: ["metal"], groupID: 1)
        await provider.externallyChangeLabels()
        let stale = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, stale)
        guard case .completed(let skipped) = app.managementOperations[stale]?.state else { Issue.record("Expected completed operation"); return }
        #expect(skipped.outcome == .skipped)
        await provider.configure(denied: true)
        let denied = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, denied)
        guard case .completed(let failed) = app.managementOperations[denied]?.state else { Issue.record("Expected completed operation"); return }
        #expect(failed.outcome == .failed)
        #expect(failed.message.contains("access was denied"))
        let counts = await provider.writeCounts()
        #expect(counts.0 == 0 && counts.1 == 0)
    }

    @MainActor
    @Test("Unsupported groups still allow custom-label changes")
    func labelsWithoutGroups() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        await provider.configure(supportGroups: false)
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: snapshot, customLabels: ["metal"], groupID: nil)
        let id = try #require(app.submitMetadataChange(for: runner.id, review: review))
        await fixture.wait(app, id)
        #expect(app.metadata.snapshots[runner.id]?.customLabels == ["metal"])
        let counts = await provider.writeCounts()
        #expect(counts.1 == 0)
    }
}


extension RunnerMetadataTests {
    @MainActor
    @Test("Metadata updates retain their reviewed identity while account selection and recovery overlap")
    func capturedIdentityAndOverlap() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        await provider.delayLabelWrites()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let review = RunnerMetadataReview(snapshot: snapshot, customLabels: ["metal"], groupID: 1)
        let operation = try #require(app.submitMetadataChange(for: runner.id, review: review))
        #expect(app.submitMetadataChange(for: runner.id, review: review) == nil)
        #expect(await app.restartRunner(runner.id) == .skipped("A service action is already in progress."))
        await app.github.selectAccount(MetadataGitHubFixture.secondAccount)
        await fixture.wait(app, operation)
        #expect(await provider.lastWriteIdentity() == MetadataGitHubFixture.account.id)
        #expect(app.github.selectedAccount?.id == MetadataGitHubFixture.secondAccount.id)
        #expect(app.metadata.preferredAccountID(for: runner) == MetadataGitHubFixture.account.id)
    }
}

@MainActor
extension RunnerMetadataTests {
    @Test("A local registration replaced during a remote lookup cannot receive metadata writes")
    func localReplacementDuringLookup() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        let registrationURL = runner.directoryURL.appendingPathComponent(".runner")
        await provider.changeDuringInventory {
            try JSONSerialization.data(withJSONObject: ["agentId": 99, "agentName": "replacement", "gitHubUrl": "https://github.com/example-org"]).write(to: registrationURL)
        }
        let id = try #require(app.submitMetadataChange(for: runner.id, review: .init(snapshot: snapshot, customLabels: ["changed"], groupID: snapshot.groupID)))
        await fixture.wait(app, id)
        guard case .completed(let result) = app.managementOperations[id]?.state else { Issue.record("No result"); return }
        #expect(!result.succeeded)
        let counts = await provider.writeCounts()
        #expect(counts.0 == 0)
        #expect(counts.1 == 0)
    }

    @Test("An older metadata save preserves a newer account editor selection")
    func savePreservesNewerEditor() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.clean() }
        let provider = MetadataGitHubFixture()
        let app = fixture.app(provider: provider)
        await app.performRefresh()
        let runner = try #require(app.runners.first)
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.account)
        let snapshot = try #require(app.metadata.snapshots[runner.id])
        await provider.delayLabelWrites()
        let id = try #require(app.submitMetadataChange(for: runner.id, review: .init(snapshot: snapshot, customLabels: ["new"], groupID: snapshot.groupID)))
        try await Task.sleep(for: .milliseconds(30))
        await app.loadRunnerMetadata(for: runner.id, account: MetadataGitHubFixture.secondAccount)
        await fixture.wait(app, id)
        #expect(app.metadata.snapshots[runner.id]?.account == MetadataGitHubFixture.secondAccount)
        #expect(app.metadata.preferredAccountID(for: runner) == MetadataGitHubFixture.account.id)
    }
}
