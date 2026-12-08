import AppKit
import SwiftUI

/// Tiny non-activating HUD near the mouse, e.g. "No issues ✓". Never steals focus.
@MainActor
enum Toast {
    private static var panel: NSPanel?
    private static var hideWork: DispatchWorkItem?

    static func hide() {
        hideWork?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    static func show(_ text: String, symbol: String = "checkmark.circle.fill", duration: TimeInterval = 1.4) {
        hideWork?.cancel()
        panel?.orderOut(nil)

        let host = NSHostingView(rootView: ToastView(text: text, symbol: symbol))
        host.frame.size = host.fittingSize

        let p = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = host

        let m = NSEvent.mouseLocation
        var origin = NSPoint(x: m.x + 14, y: m.y - host.frame.height - 14)
        if let vf = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) })?.visibleFrame {
            origin.x = min(max(origin.x, vf.minX + 8), vf.maxX - host.frame.width - 8)
            origin.y = min(max(origin.y, vf.minY + 8), vf.maxY - host.frame.height - 8)
        }
        p.setFrameOrigin(origin)
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; p.animator().alphaValue = 1 }
        panel = p

        let work = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; p.animator().alphaValue = 0 },
                                                completionHandler: { p.orderOut(nil) })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}

private struct ToastView: View {
    let text: String
    let symbol: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(symbol.contains("exclamationmark") ? Color.orange : Color.green)
            Text(text).font(.system(size: 13, weight: .medium))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .fixedSize()
    }
}
