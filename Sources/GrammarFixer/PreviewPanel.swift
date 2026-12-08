import AppKit
import SwiftUI

/// Floating preview near the text: original vs corrected with changes highlighted.
/// Enter = Apply, Esc = Cancel. Returns the user's choice; the previous app gets focus back.
@MainActor
final class PreviewPanel {
    static let shared = PreviewPanel()

    private var panel: NSPanel?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var keyMonitor: Any?
    private var resignObserver: Any?

    func ask(title: String, original: String, edits: [TextEdit], anchor: NSRect?, returnTo app: NSRunningApplication?) async -> Bool {
        close(result: false) // only one at a time
        let model = PreviewModel(title: title, original: original, edits: edits)
        let host = NSHostingView(rootView: PreviewView(model: model,
                                                       apply: { [weak self] in self?.close(result: true) },
                                                       cancel: { [weak self] in self?.close(result: false) }))
        host.frame.size = host.fittingSize

        let p = KeyPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = host
        p.setFrameOrigin(Self.origin(for: host.frame.size, anchor: anchor))
        panel = p

        // Key panel without activating our app: the user's app stays in front behind it.
        p.makeKeyAndOrderFront(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.window === self?.panel,
                  e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return e }
            switch Int(e.keyCode) {
            case 36, 76: self?.close(result: true); return nil   // Return / Enter
            case 53: self?.close(result: false); return nil      // Esc
            default: return e
            }
        }
        // Clicking elsewhere = cancel (otherwise the fixer would stay blocked waiting).
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(result: false) }
        }
        let result = await withCheckedContinuation { continuation = $0 }
        app?.activate()
        try? await Task.sleep(nanoseconds: 120_000_000) // let focus settle before writing
        return result
    }

    private func close(result: Bool) {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel?.orderOut(nil)
        panel = nil
        continuation?.resume(returning: result)
        continuation = nil
    }

    /// Below the text if there is room, else above; kept on screen.
    private static func origin(for size: NSSize, anchor: NSRect?) -> NSPoint {
        let a = anchor ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
        let screen = NSScreen.screens.first { $0.frame.intersects(a.insetBy(dx: -1, dy: -1)) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var o = NSPoint(x: a.minX, y: a.minY - size.height - 8)
        if o.y < vf.minY { o.y = a.maxY + 8 }
        o.x = min(max(o.x, vf.minX + 8), vf.maxX - size.width - 8)
        o.y = min(max(o.y, vf.minY + 8), vf.maxY - size.height - 8)
        return o
    }
}

/// Borderless panels can't become key by default; we need key for Return/Esc.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class PreviewModel: ObservableObject {
    let title: String
    let original: AttributedString
    let corrected: AttributedString
    let count: Int
    let messages: [String]

    init(title: String, original text: String, edits: [TextEdit]) {
        self.title = title
        count = edits.count
        messages = Array(Set(edits.map(\.message).filter { !$0.isEmpty })).sorted().prefix(4).map { $0 }
        let ns = text as NSString
        let sorted = edits.sanitized(length: ns.length)
        // Long text: show only the changed parts with some context around them.
        let context = 60
        var windows: [NSRange] = []
        if ns.length <= 1200 {
            windows = [NSRange(location: 0, length: ns.length)]
        } else {
            for e in sorted {
                let a = max(0, e.range.location - context)
                let b = min(ns.length, e.range.location + e.range.length + context)
                if let last = windows.last, a <= last.location + last.length {
                    windows[windows.count - 1].length = max(last.length, b - last.location)
                } else {
                    windows.append(NSRange(location: a, length: b - a))
                }
            }
        }
        var o = AttributedString(), c = AttributedString()
        for (wi, w) in windows.enumerated() {
            if wi > 0 || w.location > 0 { o += AttributedString(" … "); c += AttributedString(" … ") }
            var pos = w.location
            let wEnd = w.location + w.length
            for e in sorted where e.range.location >= w.location && e.range.location + e.range.length <= wEnd {
                let same = AttributedString(ns.substring(with: NSRange(location: pos, length: e.range.location - pos)))
                o += same; c += same
                var del = AttributedString(ns.substring(with: e.range))
                del.backgroundColor = .red.opacity(0.18)
                del.strikethroughStyle = .single
                del.foregroundColor = .red
                var ins = AttributedString(e.replacement)
                ins.backgroundColor = .green.opacity(0.22)
                ins.foregroundColor = Color(nsColor: .systemGreen)
                o += del; c += ins
                pos = e.range.location + e.range.length
            }
            let rest = AttributedString(ns.substring(with: NSRange(location: pos, length: wEnd - pos)))
            o += rest; c += rest
            if wi == windows.count - 1, wEnd < ns.length { o += AttributedString(" …"); c += AttributedString(" …") }
        }
        original = o
        corrected = c
    }
}

private struct PreviewView: View {
    @ObservedObject var model: PreviewModel
    let apply: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(model.title, systemImage: "text.badge.checkmark").font(.headline)
                Spacer()
                Text(model.count == 1 ? "1 change" : "\(model.count) changes").foregroundStyle(.secondary)
            }
            section("Original", model.original)
            section("Corrected", model.corrected)
            if !model.messages.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.messages, id: \.self) { m in
                        Text("• " + m.replacingOccurrences(of: "`", with: "\"")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel  ⎋", action: cancel)
                Button("Apply  ↩", action: apply).buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
    }

    private func section(_ title: String, _ text: AttributedString) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView {
                Text(text).font(.system(size: 13)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
