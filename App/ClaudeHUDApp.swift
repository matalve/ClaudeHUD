import SwiftUI

@main
struct ClaudeHUDApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    // Held by the App so MenuBarExtra reliably re-renders when it changes.
    @StateObject private var login = LoginModel.shared
    @StateObject private var usage = UsageFetcher.shared

    var body: some Scene {
        MenuBarExtra {
            PanelToggleButton(delegate: appDelegate)
            Button("Install Claude Code Hooks…") {
                appDelegate.installHooks()
            }
            if usage.signedIn {
                Button("Refresh Rate Limits") {
                    usage.refresh(force: true)
                }
                Button("Sign Out of Rate Limits") {
                    usage.signOutOfUsage()
                }
            } else {
                Button("Sign In for Rate Limits…") {
                    usage.signIn()
                }
            }
            Divider()
            Button(login.enabled ? "✓ Start at Login" : "Start at Login") {
                login.toggle()
            }
            Divider()
            Button("Quit ClaudeHUD") {
                NSApp.terminate(nil)
            }
        } label: {
            Image(nsImage: MenuBarIcon.image)
        }
    }
}

/// Show/Hide HUD. Its own view because the App body doesn't observe the
/// delegate adaptor — read there, the label froze at its first value and kept
/// saying "Hide HUD" after the panel was hidden.
private struct PanelToggleButton: View {
    @ObservedObject var delegate: AppDelegate

    var body: some View {
        Button(delegate.panelVisible ? "Hide HUD" : "Show HUD") {
            delegate.togglePanel()
        }
    }
}

/// The menu bar glyph: the same half-circle the app icon and the gauges draw,
/// so the three read as one thing. Drawn rather than picked from SF Symbols —
/// the whole gauge family there is needles in full circles, none of them a
/// filled open arc. A template image, so macOS tints it for the menu bar.
private enum MenuBarIcon {
    static let image: NSImage = {
        let line = 2.4
        let width = 18.0
        let radius = (width - line) / 2
        let image = NSImage(
            size: NSSize(width: width, height: radius + line), flipped: false
        ) { _ in
            let center = NSPoint(x: width / 2, y: line / 2)
            // y is up here, so sweeping from 180° down to 0° passes the top
            func sweep(to fraction: Double, alpha: Double) {
                let path = NSBezierPath()
                path.appendArc(
                    withCenter: center, radius: radius,
                    startAngle: 180, endAngle: 180 - 180 * fraction, clockwise: true
                )
                path.lineWidth = line
                path.lineCapStyle = .round
                NSColor.black.withAlphaComponent(alpha).setStroke()
                path.stroke()
            }
            sweep(to: 1, alpha: 0.35)   // the unfilled track
            sweep(to: 0.66, alpha: 1)
            return true
        }
        image.isTemplate = true
        return image
    }()
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var panelVisible = false
    @Published var hovering = false

    private var panel: FloatingPanel?
    private let store = MonitorStore()
    private var probeTimer: Timer?
    private var clickMonitor: Any?
    private var globalClickMonitor: Any?
    private var usageTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.migrateFromSMAppService()
        let scale = initialScale()
        let controller = NSHostingController(
            rootView: WidgetView()
                .environmentObject(store)
                .environmentObject(self)
        )
        controller.sizingOptions = []

        let panel = FloatingPanel()
        panel.contentViewController = controller
        panel.applyPanelBehavior()
        panel.setContentSize(NSSize(width: designWidth * scale, height: designHeight * scale))
        panel.restorePosition()
        self.panel = panel

        // Defer showing until scene setup has settled, so nothing in the
        // launch sequence can order the panel back out.
        DispatchQueue.main.async { [weak self] in
            panel.orderFrontRegardless()
            self?.panelVisible = panel.isVisible
            self?.refreshUsage() // first fetch, now that the panel is visible
        }

        store.start()
        startProbe()
        startUsageHeartbeat()

        // any click anywhere acknowledges a ringing permission alarm — the
        // widget itself is click-through, and the click that approves the
        // permission in the editor should silence the ring anyway. The global
        // monitor covers other apps, the local one our own chrome.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.store.acknowledge()
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            Task { @MainActor in self?.store.acknowledge() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // reflect an external change (e.g. removed under System Settings)
        LoginModel.shared.refresh()
    }

    func togglePanel() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
        panelVisible = panel.isVisible
        if panelVisible { refreshUsage() } // don't show yesterday's gauges
    }

    // The emitter's usage fetch is otherwise hook-driven, so without Claude
    // activity the gauges freeze at the last persisted values (the original
    // has the same flaw). Nudge it periodically and on wake from sleep; the
    // fetcher self-throttles on oauth_updated_at, so extra nudges are cheap.
    private func startUsageHeartbeat() {
        refreshUsage()
        usageTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshUsage() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // twice, because the network is often not up yet right after wake
            for delay in [3.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    Task { @MainActor in self?.refreshUsage() }
                }
            }
        }
    }

    private func refreshUsage() {
        guard panelVisible else { return }
        UsageFetcher.shared.refresh()
    }

    func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        panelVisible = false
    }

    func applyScale(_ k: Double) {
        guard let panel else { return }
        // keep the top-right corner fixed — the widget lives at the screen's
        // right edge, so growing rightward would push it off the screen
        let topRight = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        panel.setContentSize(NSSize(width: designWidth * k, height: designHeight * k))
        panel.setFrameTopLeftPoint(NSPoint(x: topRight.x - panel.frame.width, y: topRight.y))
    }

    private func initialScale() -> Double {
        let stored = UserDefaults.standard.double(forKey: "cm-scale")
        return stored == 0 ? 1 : stored
    }

    // The whole widget is click-through except the chrome strip — gauges and
    // cards are pure display. macOS click-through is whole-window only, and
    // no mouse events arrive while the window ignores the cursor — so poll
    // the global cursor position, like the original's cursor_probe.
    private func startProbe() {
        probeTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.probeTick() }
        }
    }

    private func probeTick() {
        guard let panel, panel.isVisible else {
            hovering = false
            return
        }
        let mouse = NSEvent.mouseLocation
        let frame = panel.frame
        let inside = frame.contains(mouse)
        if hovering != inside { hovering = inside }

        var overChrome = false
        if inside {
            let k = UserDefaults.standard.double(forKey: "cm-scale")
            let scale = k == 0 ? 1 : k
            let point = CGPoint(
                x: (mouse.x - frame.minX) / scale,
                y: (frame.maxY - mouse.y) / scale // flip to top-left origin
            )
            overChrome = chromeStripRect.contains(point)
        }
        let ignore = inside && !overChrome
        if panel.ignoresMouseEvents != ignore {
            panel.ignoresMouseEvents = ignore
        }
    }

    func installHooks() {
        let emitter = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/claudehud-emitter")
        let process = Process()
        process.executableURL = emitter
        process.arguments = ["install"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        var output = ""
        do {
            try process.run()
            process.waitUntilExit()
            output = String(
                data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8
            ) ?? ""
        } catch {
            output = "failed to run claudehud-emitter: \(error.localizedDescription)"
        }

        let alert = NSAlert()
        alert.messageText = "Claude Code hooks"
        alert.informativeText = output.isEmpty ? "done" : output
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
