import AppKit
import CoreGraphics
import Foundation

/// Live geometry and visibility state for the Rex sidebar slot.
struct RexSidebarPlacement: Equatable {
    /// Target frame in AppKit global screen coordinates (origin bottom-left of primary screen).
    let frame: CGRect
    /// Whether the overlay should be shown right now.
    let visible: Bool
}

/// Tracks Rex's frontmost workspace window and dynamic sidebar preferences.
@MainActor
final class RexWindowTracker {
    private static let rexBundleID = "com.superlogical.rex"
    private static let rexAppDomain = "com.superlogical.rex" as CFString

    /// Vertical space reserved at the bottom of Rex's sidebar for Rex's own bottom icon bar.
    static let bottomToolbarInset: CGFloat = 40
    /// Top margin so the overlay never reaches Rex's traffic lights.
    static let topSafeInset: CGFloat = 90
    /// Horizontal inset from the window outer edge / sidebar splitter line.
    static let horizontalInset: CGFloat = 1
    /// Height when collapsed to just the header row.
    static let collapsedHeight: CGFloat = 30

    var desiredExpandedHeight: CGFloat {
        didSet {
            updateNow()
        }
    }

    func setExpandedHeight(_ height: CGFloat, persist: Bool) {
        desiredExpandedHeight = height
        if persist {
            UserDefaults.standard.set(Double(height), forKey: "RexUsageOverlay.expandedHeight")
        }
    }

    var isExpanded: Bool {
        didSet {
            UserDefaults.standard.set(isExpanded, forKey: "RexUsageOverlay.isExpanded")
            updateNow()
        }
    }

    var onPlacementChange: ((RexSidebarPlacement) -> Void)?

    private var timer: Timer?
    private var lastPlacement: RexSidebarPlacement?
    private var lastRexActive = false
    private var overlayWindowNumber: Int = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        let savedHeight = UserDefaults.standard.double(forKey: "RexUsageOverlay.expandedHeight")
        self.desiredExpandedHeight = savedHeight >= 100 ? CGFloat(savedHeight) : 280
        if UserDefaults.standard.object(forKey: "RexUsageOverlay.isExpanded") != nil {
            self.isExpanded = UserDefaults.standard.bool(forKey: "RexUsageOverlay.isExpanded")
        } else {
            self.isExpanded = true
        }
    }

    func setOverlayWindowNumber(_ num: Int) {
        overlayWindowNumber = num
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
        ]
        for name in names {
            let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateNow() }
            }
            workspaceObservers.append(obs)
        }

        // Fast poll when Rex is active, gentler poll when in background.
        scheduleTimer(interval: 0.1)
        updateNow()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let center = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            center.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateNow() }
        }
        t.tolerance = interval * 0.25
        timer = t
    }

    func updateNow() {
        let placement = computePlacement()
        if placement != lastPlacement {
            lastPlacement = placement
            onPlacementChange?(placement)
        }

        let rexActive = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.rexBundleID
        if rexActive != lastRexActive {
            lastRexActive = rexActive
            scheduleTimer(interval: rexActive ? 0.08 : 0.4)
        }
    }

    private func computePlacement() -> RexSidebarPlacement {
        // 1. Check that Rex is running and not hidden.
        guard let rexApp = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == Self.rexBundleID
        }), !rexApp.isHidden else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }

        // 2. Read Rex's live sidebar preferences.
        CFPreferencesAppSynchronize(Self.rexAppDomain)
        let sidebarCollapsed = prefBool("Workspace.sidebarCollapsed") ?? false
        let showsActivity = prefBool("Workspace.sidebarShowsActivity") ?? false
        let tabStyle = prefString("Workspace.tabStyle") ?? "vertical"
        let sidebarPosition = prefString("Workspace.sidebarPosition") ?? "left"
        let sidebarWidth = CGFloat(prefDouble("Workspace.sidebarWidth") ?? 167)

        guard !sidebarCollapsed, !showsActivity, tabStyle == "vertical", sidebarWidth >= 100 else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }

        // 3. Find Rex's frontmost workspace window on screen via CGWindowListCopyWindowInfo.
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }

        let rexPID = rexApp.processIdentifier
        var rexWindowIndex: Int?
        var rexCGRect: CGRect?

        for (idx, info) in windowList.enumerated() {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == rexPID else { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }

            let title = (info[kCGWindowName as String] as? String) ?? ""
            // Skip Rex Settings / small utility sheets.
            if title.hasPrefix("Settings") || rect.width < 450 || rect.height < 300 {
                continue
            }

            rexWindowIndex = idx
            rexCGRect = rect
            break
        }

        guard let rexIdx = rexWindowIndex, let cgRect = rexCGRect else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }

        // 4. Compute the target overlay rect in CG coordinates first (for occlusion check).
        let maxAvailableHeight = max(Self.collapsedHeight, cgRect.height - Self.bottomToolbarInset - Self.topSafeInset)
        let targetHeight = isExpanded
            ? min(maxAvailableHeight, max(110, desiredExpandedHeight))
            : Self.collapsedHeight

        let overlayWidth = max(100, sidebarWidth - Self.horizontalInset * 2)
        let overlayCGX: CGFloat = sidebarPosition == "right"
            ? (cgRect.maxX - sidebarWidth + Self.horizontalInset)
            : (cgRect.minX + Self.horizontalInset)
        let overlayCGY: CGFloat = cgRect.maxY - Self.bottomToolbarInset - targetHeight
        let overlayCGRect = CGRect(x: overlayCGX, y: overlayCGY, width: overlayWidth, height: targetHeight)

        // 5. Hide if another app's ordinary window is above Rex and overlaps our sidebar area.
        let myPID = ProcessInfo.processInfo.processIdentifier
        for idx in 0..<rexIdx {
            let occluded = OverlayOcclusion.occludes(
                windowList[idx],
                overlayRect: overlayCGRect,
                ignoredPIDs: [myPID, rexPID],
                isRegularApp: { pid in
                    NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
                }
            )
            if occluded {
                return RexSidebarPlacement(frame: .zero, visible: false)
            }
        }

        // 6. Convert CG rect (origin top-left of primary screen) to AppKit rect (origin bottom-left of primary screen).
        guard let primaryHeight = NSScreen.screens.first?.frame.height else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }
        let appKitY = primaryHeight - (overlayCGRect.origin.y + overlayCGRect.height)
        let appKitFrame = CGRect(
            x: overlayCGRect.origin.x,
            y: appKitY,
            width: overlayCGRect.width,
            height: overlayCGRect.height
        )

        return RexSidebarPlacement(frame: appKitFrame, visible: true)
    }

    private func prefBool(_ key: String) -> Bool? {
        guard let val = CFPreferencesCopyAppValue(key as CFString, Self.rexAppDomain) else { return nil }
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.boolValue }
        return nil
    }

    private func prefDouble(_ key: String) -> Double? {
        guard let val = CFPreferencesCopyAppValue(key as CFString, Self.rexAppDomain) else { return nil }
        if let d = val as? Double { return d }
        if let n = val as? NSNumber { return n.doubleValue }
        return nil
    }

    private func prefString(_ key: String) -> String? {
        CFPreferencesCopyAppValue(key as CFString, Self.rexAppDomain) as? String
    }
}

/// Decides whether a window from `CGWindowListCopyWindowInfo` hides the overlay.
enum OverlayOcclusion {
    /// System processes that keep transparent or full-screen windows above apps.
    /// Notification Center, for example, keeps a full-screen layer 21 window on screen.
    static let systemOwners: Set<String> = [
        "Notification Center", "NotificationCenter", "WindowManager", "Window Server",
        "Dock", "Control Center", "ControlCenter", "SystemUIServer", "Spotlight",
    ]

    /// Returns true only for an ordinary (layer 0), visible window of a regular app
    /// that overlaps `overlayRect`. All rects are in CG coordinates.
    static func occludes(
        _ info: [String: Any],
        overlayRect: CGRect,
        ignoredPIDs: Set<pid_t>,
        isRegularApp: (pid_t) -> Bool
    ) -> Bool {
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              !ignoredPIDs.contains(pid) else { return false }
        guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { return false }
        guard let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.05 else { return false }
        if let owner = info[kCGWindowOwnerName as String] as? String, systemOwners.contains(owner) {
            return false
        }
        guard isRegularApp(pid) else { return false }
        guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { return false }
        return rect.intersects(overlayRect)
    }
}
