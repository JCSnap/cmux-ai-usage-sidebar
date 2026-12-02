import CoreGraphics
import Foundation
import Testing
@testable import RexUsageOverlay

private let sidebar = CGRect(x: 1, y: 600, width: 213, height: 280)

private func window(owner: String, pid: pid_t, layer: Int, alpha: Double = 1, bounds: CGRect) -> [String: Any] {
    [
        kCGWindowOwnerName as String: owner,
        kCGWindowOwnerPID as String: pid,
        kCGWindowLayer as String: layer,
        kCGWindowAlpha as String: alpha,
        kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary as! [String: Any],
    ]
}

private func occludes(_ info: [String: Any], regular: Bool = true) -> Bool {
    OverlayOcclusion.occludes(info, overlayRect: sidebar, ignoredPIDs: [1, 2], isRegularApp: { _ in regular })
}

@Test func notificationCenterFullScreenWindowDoesNotOcclude() {
    let nc = window(owner: "Notification Center", pid: 500, layer: 21, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956))
    #expect(!occludes(nc))
    // Even at layer 0, a system owner never counts.
    let nc0 = window(owner: "Notification Center", pid: 500, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956))
    #expect(!occludes(nc0))
}

@Test func stageManagerWindowDoesNotOcclude() {
    #expect(!occludes(window(owner: "WindowManager", pid: 501, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956))))
}

@Test func chromeWindowOverSidebarOccludes() {
    #expect(occludes(window(owner: "Google Chrome", pid: 900, layer: 0, bounds: CGRect(x: 0, y: 500, width: 800, height: 400))))
}

@Test func nonRegularOrNonOverlappingWindowsDoNotOcclude() {
    let away = window(owner: "Google Chrome", pid: 900, layer: 0, bounds: CGRect(x: 600, y: 0, width: 400, height: 300))
    #expect(!occludes(away))
    let agent = window(owner: "SomeAgent", pid: 901, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1470, height: 956))
    #expect(!occludes(agent, regular: false))
    let ownOverlay = window(owner: "rex-usage-overlay", pid: 1, layer: 0, bounds: sidebar)
    #expect(!occludes(ownOverlay))
}

@Test func nonOverlappingWindowSkipsRegularAppLookup() {
    let away = window(owner: "Google Chrome", pid: 900, layer: 0, bounds: CGRect(x: 600, y: 0, width: 400, height: 300))
    var called = false
    let result = OverlayOcclusion.occludes(away, overlayRect: sidebar, ignoredPIDs: [1, 2], isRegularApp: { _ in
        called = true
        return true
    })
    #expect(!result)
    #expect(!called)
}

@Test func freshnessLabelFormatsMinuteGranularity() {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(RexUsageOverlayView.freshnessLabel(for: base, now: base.addingTimeInterval(15)) == "now")
    #expect(RexUsageOverlayView.freshnessLabel(for: base, now: base.addingTimeInterval(60)) == "1m ago")
    #expect(RexUsageOverlayView.freshnessLabel(for: base, now: base.addingTimeInterval(35 * 60)) == "35m ago")
    #expect(RexUsageOverlayView.freshnessLabel(for: base, now: base.addingTimeInterval(3 * 3600)) == "3h ago")
    #expect(RexUsageOverlayView.freshnessLabel(for: base, now: base.addingTimeInterval(48 * 3600)) == "2d ago")
}
