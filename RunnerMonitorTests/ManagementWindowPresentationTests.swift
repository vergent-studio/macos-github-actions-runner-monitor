import AppKit
import Testing
@testable import RunnerMonitor

@Suite("Configuration window presentation", .serialized)
struct ManagementWindowPresentationTests {
    @MainActor
    @Test("Configuration is presented after its higher-level menu popup is dismissed")
    func dismissesSourcePopup() {
        _ = NSApplication.shared
        let popup = NSPanel(contentRect: NSRect(x: 20, y: 20, width: 120, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        let configuration = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 120, height: 80), styleMask: .titled, backing: .buffered, defer: false)
        let otherWindow = NSPanel(contentRect: NSRect(x: 180, y: 20, width: 120, height: 80), styleMask: .borderless, backing: .buffered, defer: false)
        for window in [popup, configuration, otherWindow] { window.isReleasedWhenClosed = false }
        defer { popup.close(); configuration.close(); otherWindow.close() }
        popup.level = .popUpMenu
        otherWindow.orderFrontRegardless()
        let presentation = ManagementWindowPresentation()
        presentation.popupWindow = popup

        // Reopening an already-present configuration window follows the same path.
        for _ in 0..<2 {
            popup.orderFrontRegardless()
            #expect(popup.isVisible)
            presentation.open {
                #expect(!popup.isVisible)
                configuration.makeKeyAndOrderFront(nil)
            }
            #expect(!popup.isVisible)
            #expect(configuration.isVisible)
            #expect(configuration.level == .normal)
            #expect(otherWindow.isVisible)
        }
    }
}
