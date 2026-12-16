import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Dashboard comfort preferences")
struct DashboardComfortPreferenceTests {
    @MainActor
    @Test("Comfort defaults show up to five runners and manual sizing survives reopening")
    func persistsComfortChoices() throws {
        let name = "DashboardComfort-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppState(userDefaults: defaults, autoStartLoop: false)
        #expect(app.dashboardVisibleRunnerCount == 5)
        #expect(app.dashboardManualViewportHeight == 0)
        app.dashboardVisibleRunnerCount = 3
        app.dashboardManualViewportHeight = 480
        let reopened = AppState(userDefaults: defaults, autoStartLoop: false)
        #expect(reopened.dashboardVisibleRunnerCount == 3)
        #expect(reopened.dashboardManualViewportHeight == 480)
        reopened.dashboardVisibleRunnerCount = 4
        #expect(reopened.dashboardManualViewportHeight == 0)
        #expect(AppState(userDefaults: defaults, autoStartLoop: false).dashboardManualViewportHeight == 0)
    }

    @MainActor
    @Test("Invalid comfort values cannot produce unusable dashboard dimensions")
    func clampsInvalidChoices() throws {
        let name = "DashboardComfort-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(99, forKey: "RunnerMonitor.dashboardVisibleRunnerCount")
        defaults.set(-20, forKey: "RunnerMonitor.dashboardManualViewportHeight")
        let app = AppState(userDefaults: defaults, autoStartLoop: false)
        #expect(app.dashboardVisibleRunnerCount == 10)
        #expect(app.dashboardManualViewportHeight == 0)
        app.dashboardVisibleRunnerCount = -1
        #expect(app.dashboardVisibleRunnerCount == 1)
        app.dashboardManualViewportHeight = .nan
        #expect(app.dashboardManualViewportHeight == 0)
        app.dashboardManualViewportHeight = 1
        #expect(app.dashboardManualViewportHeight == 160)
        app.dashboardManualViewportHeight = 99999
        #expect(app.dashboardManualViewportHeight == 2000)
    }
}
