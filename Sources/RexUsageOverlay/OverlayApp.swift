import AppKit
import SwiftUI

/// Borderless, transparent, non-activating panel that never steals focus from Rex.
final class SidebarOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayAppDelegate: NSObject, NSApplicationDelegate {
    private let tracker = RexWindowTracker()
    private var panel: SidebarOverlayPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let panel = SidebarOverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 165, height: 280),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let bgColor = NSColor(calibratedRed: 0.105, green: 0.110, blue: 0.125, alpha: 1.0)
        panel.isOpaque = true
        panel.backgroundColor = bgColor
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovable = false
        panel.isReleasedWhenClosed = false

        let rootView = RexUsageOverlayView(
            initialExpanded: tracker.isExpanded,
            onToggleExpanded: { [weak self] expanded in
                self?.tracker.isExpanded = expanded
            },
            onResizeHeight: { [weak self] height, persist in
                self?.tracker.setExpandedHeight(height, persist: persist)
            },
            getCurrentHeight: { [weak self] in
                self?.tracker.desiredExpandedHeight ?? 280
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = bgColor.cgColor
        panel.contentView = hosting
        self.panel = panel

        tracker.setOverlayWindowNumber(panel.windowNumber)
        tracker.onPlacementChange = { [weak self] placement in
            self?.apply(placement)
        }
        tracker.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        tracker.stop()
    }

    private func apply(_ placement: RexSidebarPlacement) {
        guard let panel else { return }
        if placement.visible, placement.frame.width > 0, placement.frame.height > 0 {
            if panel.frame != placement.frame {
                panel.setFrame(placement.frame, display: true)
            }
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        } else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }
    }
}

@main
struct RexUsageOverlayMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = OverlayAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
