import Foundation

/// Dashboard sizing is independent of the clipped ScrollView's measured child height.
public struct DashboardLayout: Sendable {
    public static let cardHeight: CGFloat = 144
    public static let cardSpacing: CGFloat = 8
    public static let contentPadding: CGFloat = 28
    public static let reservedHeight: CGFloat = 136

    public let viewportHeight: CGFloat
    public let minimumViewportHeight: CGFloat
    public let maximumViewportHeight: CGFloat

    public init(runnerCount: Int, targetCount: Int, availableScreenHeight: CGFloat, manualViewportHeight: CGFloat = 0, nonScrollingHeight: CGFloat = Self.reservedHeight, windowChromeHeight: CGFloat = 0) {
        let screenHeight = availableScreenHeight.isFinite ? availableScreenHeight : 760
        let controls = nonScrollingHeight.isFinite ? max(0, nonScrollingHeight) : Self.reservedHeight
        let chrome = windowChromeHeight.isFinite ? max(0, windowChromeHeight) : 0
        maximumViewportHeight = max(0, screenHeight - controls - chrome)
        minimumViewportHeight = min(Self.cardHeight + Self.contentPadding, maximumViewportHeight)
        let count = min(max(0, runnerCount), max(1, min(10, targetCount)))
        let automatic = count == 0 ? 180 : CGFloat(count) * Self.cardHeight + CGFloat(count - 1) * Self.cardSpacing + Self.contentPadding
        let requested = manualViewportHeight.isFinite && manualViewportHeight > 0 ? manualViewportHeight : automatic
        viewportHeight = min(maximumViewportHeight, max(minimumViewportHeight, requested))
    }
}
