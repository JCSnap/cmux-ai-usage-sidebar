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

    private enum PollMode: Equatable {
        case paused
        case fast
        case idleActive
        case idleBackground

        var interval: TimeInterval? {
            switch self {
            case .paused: nil
            case .fast: 0.08
            case .idleActive: 1.0
            case .idleBackground: 2.0
            }
        }
    }

    private struct RexSidebarPrefs {
        let sidebarCollapsed: Bool
        let showsActivity: Bool
        let tabStyle: String
        let sidebarPosition: String
        let sidebarWidth: CGFloat
    }

    private var timer: Timer?
    private var pollMode: PollMode = .paused
    private var fastUntil: CFAbsoluteTime = 0
    private var lastPlacement: RexSidebarPlacement?
    private var overlayWindowNumber: Int = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?

    private var cachedRexApp: NSRunningApplication?
    private var regularAppCache: [pid_t: Bool] = [:]
    private var cachedPrefs: RexSidebarPrefs?
    private var lastPrefsSyncTime: CFAbsoluteTime = 0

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
        let refreshNames: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ]
        for name in refreshNames {
            let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.boostFastPolling(duration: 0.6)
                    self?.updateNow()
                }
            }
            workspaceObservers.append(obs)
        }

        let launchObs = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                guard let self else { return }
                if let app {
                    self.regularAppCache[app.processIdentifier] = (app.activationPolicy == .regular)
                    if app.bundleIdentifier == Self.rexBundleID {
                        self.cachedRexApp = app
                    }
                }
                self.boostFastPolling(duration: 0.6)
                self.updateNow()
            }
        }
        workspaceObservers.append(launchObs)

        let terminateObs = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                guard let self else { return }
                if let app {
                    self.regularAppCache.removeValue(forKey: app.processIdentifier)
                    if app.bundleIdentifier == Self.rexBundleID || app.processIdentifier == self.cachedRexApp?.processIdentifier {
                        self.cachedRexApp = nil
                    }
                }
                self.boostFastPolling(duration: 0.6)
                self.updateNow()
            }
        }
        workspaceObservers.append(terminateObs)

        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.boostFastPolling(duration: 0.6)
                self?.updateNow()
            }
        }
        workspaceObservers.append(screenObs)

        // Lightweight global mouse monitor: only bumps the fast-poll deadline while the user
        // is clicking/dragging windows or sidebar dividers. Does no IPC itself.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            let isRelease = event.type == .leftMouseUp
            Task { @MainActor in
                guard let self, self.pollMode != .paused else { return }
                self.boostFastPolling(duration: isRelease ? 0.4 : 0.6)
                if isRelease {
                    self.updateNow()
                }
            }
        }

        boostFastPolling(duration: 0.6)
        updateNow()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pollMode = .paused
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        let center = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            center.removeObserver(obs)
            NotificationCenter.default.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        cachedRexApp = nil
        regularAppCache.removeAll()
        cachedPrefs = nil
    }

    private func boostFastPolling(duration: TimeInterval) {
        let target = CFAbsoluteTimeGetCurrent() + duration
        if target > fastUntil {
            fastUntil = target
        }
        if pollMode != .fast, let rexApp = resolvedRexApp(), !rexApp.isHidden {
            setPollMode(.fast)
        }
    }

    private func setPollMode(_ mode: PollMode) {
        guard mode != pollMode else { return }
        pollMode = mode
        timer?.invalidate()
        timer = nil
        guard let interval = mode.interval else { return }
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateNow() }
        }
        t.tolerance = interval * 0.25
        timer = t
    }

    private func resolvedRexApp() -> NSRunningApplication? {
        if let app = cachedRexApp, !app.isTerminated {
            return app
        }
        let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == Self.rexBundleID
        })
        cachedRexApp = app
        return app
    }

    private func isRegularApp(_ pid: pid_t) -> Bool {
        if let cached = regularAppCache[pid] {
            return cached
        }
        let regular = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        regularAppCache[pid] = regular
        return regular
    }

    private func readSidebarPrefs(now: CFAbsoluteTime) -> RexSidebarPrefs {
        // Avoid hammering cfprefsd on every 80ms drag tick; refresh at most every 0.4s.
        if let cachedPrefs, now - lastPrefsSyncTime < 0.4 {
            return cachedPrefs
        }
        lastPrefsSyncTime = now
        CFPreferencesAppSynchronize(Self.rexAppDomain)
        let prefs = RexSidebarPrefs(
            sidebarCollapsed: prefBool("Workspace.sidebarCollapsed") ?? false,
            showsActivity: prefBool("Workspace.sidebarShowsActivity") ?? false,
            tabStyle: prefString("Workspace.tabStyle") ?? "vertical",
            sidebarPosition: prefString("Workspace.sidebarPosition") ?? "left",
            sidebarWidth: CGFloat(prefDouble("Workspace.sidebarWidth") ?? 167)
        )
        cachedPrefs = prefs
        return prefs
    }

    func updateNow() {
        let now = CFAbsoluteTimeGetCurrent()
        let rexApp = resolvedRexApp()
        guard let rexApp, !rexApp.isHidden else {
            let hidden = RexSidebarPlacement(frame: .zero, visible: false)
            if hidden != lastPlacement {
                lastPlacement = hidden
                onPlacementChange?(hidden)
            }
            setPollMode(.paused)
            return
        }

        let placement = computePlacement(rexApp: rexApp, now: now)
        if placement != lastPlacement {
            lastPlacement = placement
            onPlacementChange?(placement)
            // Keep fast polling briefly to follow drags/animations smoothly.
            let target = now + 0.5
            if target > fastUntil {
                fastUntil = target
            }
        }

        let mouseDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        if mouseDown || now < fastUntil {
            setPollMode(.fast)
        } else {
            let rexActive = NSWorkspace.shared.frontmostApplication?.processIdentifier == rexApp.processIdentifier
            setPollMode(rexActive ? .idleActive : .idleBackground)
        }
    }

    private func computePlacement(rexApp: NSRunningApplication, now: CFAbsoluteTime) -> RexSidebarPlacement {
        // 1. Read Rex's live sidebar preferences (throttled to avoid cfprefsd storms).
        let prefs = readSidebarPrefs(now: now)

        guard !prefs.sidebarCollapsed,
              !prefs.showsActivity,
              prefs.tabStyle == "vertical",
              prefs.sidebarWidth >= 100 else {
            return RexSidebarPlacement(frame: .zero, visible: false)
        }

        // 2. Find Rex's frontmost workspace window on screen via CGWindowListCopyWindowInfo.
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

        // 3. Compute the target overlay rect in CG coordinates first (for occlusion check).
        let maxAvailableHeight = max(Self.collapsedHeight, cgRect.height - Self.bottomToolbarInset - Self.topSafeInset)
        let targetHeight = isExpanded
            ? min(maxAvailableHeight, max(110, desiredExpandedHeight))
            : Self.collapsedHeight

        let overlayWidth = max(100, prefs.sidebarWidth - Self.horizontalInset * 2)
        let overlayCGX: CGFloat = prefs.sidebarPosition == "right"
            ? (cgRect.maxX - prefs.sidebarWidth + Self.horizontalInset)
            : (cgRect.minX + Self.horizontalInset)
        let overlayCGY: CGFloat = cgRect.maxY - Self.bottomToolbarInset - targetHeight
        let overlayCGRect = CGRect(x: overlayCGX, y: overlayCGY, width: overlayWidth, height: targetHeight)

        // 4. Hide if another app's ordinary window is above Rex and overlaps our sidebar area.
        let myPID = ProcessInfo.processInfo.processIdentifier
        for idx in 0..<rexIdx {
            let occluded = OverlayOcclusion.occludes(
                windowList[idx],
                overlayRect: overlayCGRect,
                ignoredPIDs: [myPID, rexPID],
                isRegularApp: { pid in self.isRegularApp(pid) }
            )
            if occluded {
                return RexSidebarPlacement(frame: .zero, visible: false)
            }
        }

        // 5. Convert CG rect (origin top-left of primary screen) to AppKit rect (origin bottom-left of primary screen).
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
        guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              rect.intersects(overlayRect) else { return false }
        return isRegularApp(pid)
    }
}
