import Foundation
import Testing
@testable import RunnerMonitor

@Suite("Dashboard comfort layout")
struct DashboardLayoutTests {
    @Test("Four configured runners get four complete cards instead of a one-card viewport")
    func fourCards() {
        let layout = DashboardLayout(runnerCount: 4, targetCount: 5, availableScreenHeight: 1000)
        #expect(layout.viewportHeight == 628)
    }
    @Test("Automatic sizing stops at five cards and smaller fleets do not reserve phantom cards")
    func automaticTarget() {
        #expect(DashboardLayout(runnerCount: 12, targetCount: 5, availableScreenHeight: 1200).viewportHeight == 780)
        #expect(DashboardLayout(runnerCount: 2, targetCount: 5, availableScreenHeight: 1200).viewportHeight == 324)
    }
    @Test("Manual resizing can shrink or grow while keeping the entire dashboard on screen")
    func manualBounds() {
        #expect(DashboardLayout(runnerCount: 8, targetCount: 5, availableScreenHeight: 1000, manualViewportHeight: 320).viewportHeight == 320)
        #expect(DashboardLayout(runnerCount: 8, targetCount: 5, availableScreenHeight: 1000, manualViewportHeight: 850).viewportHeight == 850)
        #expect(DashboardLayout(runnerCount: 8, targetCount: 5, availableScreenHeight: 500, manualViewportHeight: 1800).viewportHeight == 364)
        #expect(DashboardLayout(runnerCount: 8, targetCount: 5, availableScreenHeight: 1000, manualViewportHeight: 1).viewportHeight == 172)
    }
    @Test("The complete popup fits after measured controls and window chrome are included")
    func completePopupBounds() {
        let automatic = DashboardLayout(runnerCount: 10, targetCount: 10, availableScreenHeight: 500, nonScrollingHeight: 210, windowChromeHeight: 38)
        #expect(automatic.viewportHeight == 252)
        let manual = DashboardLayout(runnerCount: 10, targetCount: 10, availableScreenHeight: 180, manualViewportHeight: 2000, nonScrollingHeight: 140, windowChromeHeight: 30)
        #expect(manual.viewportHeight == 10)
        #expect(manual.viewportHeight + 140 + 30 <= 180)
    }

}
