import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Management draft ownership")
struct RunnerManagementDraftTests {
    @MainActor
    @Test("Service configuration changes invalidate unsaved policy and drafts do not cross app sessions")
    func invalidatesChangedServicePolicy() throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        let runner = Runner(id: fixture.directory.path, directoryURL: fixture.directory, directoryName: "runner-original", status: .unknown, statusExplanation: "fixture")
        let settings = RunnerSupervisionSettings(runAtLoad: true, keepAlive: true, throttleInterval: 45, shouldBeRunning: true)
        app.managementDrafts.save(SupervisionDraft(settings: settings, deferUntilIdle: true), for: runner)
        #expect(app.managementDrafts.load(SupervisionDraft.self, for: runner)?.settings == settings)
        let newSession = try fixture.app()
        #expect(newSession.managementDrafts.load(SupervisionDraft.self, for: runner) == nil)
        let changed = Runner(id: runner.id, directoryURL: runner.directoryURL, directoryName: runner.directoryName,
            serviceConfig: .init(serviceName: "actions.runner.changed", plistURL: nil, isServiceFilePresent: true, isPlistPresent: false), status: .unknown, statusExplanation: "fixture")
        #expect(app.managementDrafts.load(SupervisionDraft.self, for: changed) == nil)
    }

    @MainActor
    @Test("Shared app state retains independent editor drafts and rejects a replacement registration")
    func retainsOnlyReviewedRunnerDrafts() throws {
        let fixture = try RegistrationTransitionFixture()
        defer { fixture.remove() }
        let app = try fixture.app()
        let registration = RunnerRegistration(agentId: 41, agentName: "original-runner", gitHubUrl: fixture.target.registrationURL.absoluteString, workFolder: "_work")
        let runner = Runner(id: fixture.directory.path, directoryURL: fixture.directory, directoryName: "runner-original", registration: registration, status: .unknown, statusExplanation: "fixture")
        app.managementDrafts.save(RelocationDraft(destination: "runner-next", deferUntilIdle: true), for: runner)
        app.managementDrafts.save(MetadataDraft(labels: "dedicated,next", groupID: 7), for: runner)
        let other = Runner(id: "other-runner", directoryURL: fixture.root.appendingPathComponent("runner-other"), directoryName: "runner-other", status: .unknown, statusExplanation: "fixture")
        app.managementDrafts.save(RelocationDraft(destination: "other-destination", deferUntilIdle: false), for: other)
        #expect(app.managementDrafts.load(RelocationDraft.self, for: runner)?.destination == "runner-next")
        #expect(app.managementDrafts.load(RelocationDraft.self, for: other)?.destination == "other-destination")
        #expect(app.managementDrafts.load(MetadataDraft.self, for: runner)?.labels == "dedicated,next")
        let replacement = Runner(id: runner.id, directoryURL: runner.directoryURL, directoryName: runner.directoryName, registration: .init(agentId: 99, agentName: "replacement", gitHubUrl: fixture.target.registrationURL.absoluteString, workFolder: "_work"), status: .unknown, statusExplanation: "fixture")
        #expect(app.managementDrafts.load(RelocationDraft.self, for: replacement) == nil)
        #expect(app.managementDrafts.load(MetadataDraft.self, for: replacement) == nil)
        #expect(app.managementDrafts.load(RelocationDraft.self, for: other)?.destination == "other-destination")
    }
}
