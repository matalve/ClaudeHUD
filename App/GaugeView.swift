import SwiftUI

// Two arc gauges, one per rate-limit window. Replaces the flasks, which
// encoded the value as liquid area in a cone — the least readable encoding
// available, since equal percentage steps covered unequal height. An arc
// encodes it as angle, which the eye reads far more reliably, and it needs no
// Canvas: an arc is a Shape, and SwiftUI interpolates trim(to:) natively. The
// wave, by contrast, was a curve that had to be redrawn every frame.
//
// All motion is event-driven; nothing animates while nothing happens:
//   ignition  panel shown        0 → value, eased           (once per show)
//   rise      value went up      spring, overshoots, settles
//   drain     window reset       slower, no bounce
//   breathe   at or above 90 %   opacity pulse, the only continuous one

private let columnWidth = 105.0
private let columnSpacing = 6.0
private let arcBoxHeight = 38.0
private let arcLine = 7.0

// Motion constants, kept together so the feel can be tuned in one place.
private let igniteDuration = 0.82
private let riseResponse = 0.62
private let riseDamping = 0.72   // < 1 so the needle overshoots and settles
private let drainDuration = 1.1
private let breatheHalfCycle = 0.95
private let redlineAt = 90.0

// liquid shifts hue as it fills: green→yellow (5h), blue→dark purple (7d)
enum GaugeKind: String, CaseIterable {
    case five, seven

    var colors: (base: (Double, Double, Double), hot: (Double, Double, Double)) {
        switch self {
        case .five: ((74, 222, 128), (250, 204, 21))
        case .seven: ((96, 165, 250), (109, 40, 217))
        }
    }

    var label: String {
        switch self {
        case .five: "session · 5h"
        case .seven: "week · 7d"
        }
    }
}

func gaugeRGB(_ kind: GaugeKind, pct: Double) -> (Double, Double, Double) {
    let (base, hot) = kind.colors
    let t = max(0, min(1, (pct - 70) / 25)) // shift over 70%→95%
    return (
        base.0 + (hot.0 - base.0) * t,
        base.1 + (hot.1 - base.1) * t,
        base.2 + (hot.2 - base.2) * t
    )
}

struct GaugesPanel: View {
    @EnvironmentObject var store: MonitorStore
    @EnvironmentObject var appDelegate: AppDelegate

    var body: some View {
        HStack(alignment: .top, spacing: columnSpacing) {
            GaugeColumn(kind: .five, window: store.fiveHour, visible: appDelegate.panelVisible)
            GaugeColumn(kind: .seven, window: store.sevenDay, visible: appDelegate.panelVisible)
        }
    }
}

private struct GaugeColumn: View {
    let kind: GaugeKind
    let window: LimitWindow?
    let visible: Bool

    /// The percentage actually on screen. Driven explicitly rather than read
    /// straight from the store, so each transition can pick its own curve —
    /// a window resetting to zero should not bounce the way a rise does.
    @State private var shown = 0.0
    @State private var breathing = false
    @State private var hasSwept = false

    private var target: Double? {
        window.map { max(0, min(100, $0.usedPercentage)) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                Arc().stroke(
                    Color(rgb: (148, 163, 184)).opacity(0.18),
                    style: StrokeStyle(lineWidth: arcLine, lineCap: .round)
                )
                if target != nil {
                    ArcDial(pct: shown, kind: kind)
                        .opacity(breathing ? 0.5 : 1)
                        // the one continuous motion in the widget, and it only
                        // runs in the state you want pulled out of the corner
                        // of your eye
                        .animation(
                            breathing
                                ? .easeInOut(duration: breatheHalfCycle)
                                    .repeatForever(autoreverses: true)
                                : .easeOut(duration: 0.3),
                            value: breathing
                        )
                }
                ReadingText(pct: shown, known: target != nil)
            }
            .frame(width: columnWidth, height: arcBoxHeight)

            Text(kind.label)
                .font(.system(size: 9.5))
                .foregroundColor(Color(rgb: (148, 163, 184)))
                .kerning(0.4)
                .padding(.top, 3)

            TimelineView(.periodic(from: .now, by: window?.resetsAt != nil ? 1 : 3600)) { _ in
                VStack(spacing: 0) {
                    Text(window?.resetsAt.map(formatReset) ?? " ")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Color(rgb: (203, 213, 225)))
                        .padding(.top, 2)
                    Text(window?.resetsAt.map(countdownText) ?? " ")
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundColor(Color(rgb: (125, 211, 252)))
                }
            }
        }
        .frame(width: columnWidth)
        .onChange(of: visible, initial: true) { _, isVisible in
            if isVisible { ignite() }
        }
        .onChange(of: target) { _, new in
            settle(on: new)
        }
    }

    /// Sweep up from empty when the panel appears — the same thing a car does
    /// with its tachometer on ignition, and for the same reason: it says the
    /// instrument is live and the reading is current.
    private func ignite() {
        guard let target else { return }
        shown = 0
        breathing = false
        hasSwept = true
        // a fresh transaction, or setting and animating in one pass collapses
        // into no animation at all
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: igniteDuration)) { shown = target }
            updateBreathing(target)
        }
    }

    private func settle(on new: Double?) {
        guard let new else { return }
        // At launch the panel is up before limits.json has been read, so the
        // first real reading arrives here rather than at ignition — it should
        // still sweep, not spring, which is the curve for a value that moved.
        guard hasSwept else { ignite(); return }
        withAnimation(
            new >= shown
                ? .spring(response: riseResponse, dampingFraction: riseDamping)
                : .easeInOut(duration: drainDuration)
        ) {
            shown = new
        }
        updateBreathing(new)
    }

    private func updateBreathing(_ pct: Double) {
        let should = pct >= redlineAt
        guard should != breathing else { return }
        // Flip it in a transaction of its own. `.animation(_:value: breathing)`
        // applies its curve to every animatable change made in the same update,
        // so crossing 90 % while the value moves would hand the sweep the
        // repeatForever curve and leave the arc pulsing its length for good.
        DispatchQueue.main.async { breathing = should }
    }
}

/// The arc itself. `Animatable` on the percentage so the sweep, the colour
/// ramp and the reading all interpolate together — animating `trim` alone
/// would leave the colour snapping to its final value on the first frame.
private struct ArcDial: View, Animatable {
    var pct: Double
    let kind: GaugeKind

    var animatableData: Double {
        get { pct }
        set { pct = newValue }
    }

    var body: some View {
        Arc()
            .trim(from: 0, to: max(0, min(1, pct / 100)))
            .stroke(
                Color(rgb: gaugeRGB(kind, pct: pct)),
                style: StrokeStyle(lineWidth: arcLine, lineCap: .round)
            )
    }
}

/// The number, counting in step with the arc rather than jumping to the final
/// value while the arc is still moving — the two must never disagree.
private struct ReadingText: View, Animatable {
    var pct: Double
    let known: Bool

    var animatableData: Double {
        get { pct }
        set { pct = newValue }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(known ? "\(Int(pct.rounded()))" : "–")
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(readingColor)
            if known {
                Text("%")
                    .font(.system(size: 10))
                    .foregroundColor(Color(rgb: (148, 163, 184)))
            }
        }
        .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
    }

    private var readingColor: Color {
        guard known else { return Color(rgb: (226, 232, 240)) }
        if pct >= 90 { return Color(rgb: (248, 113, 113)) } // crit
        if pct >= 70 { return Color(rgb: (251, 191, 36)) }  // warn
        return Color(rgb: (226, 232, 240))
    }
}

/// A half circle opening upward, drawn left to right so `trim` fills the way
/// the value grows.
private struct Arc: Shape {
    func path(in rect: CGRect) -> Path {
        // Height is the binding constraint, and a round cap overhangs each end
        // by half the line width — take that off both the top of the sweep and
        // the baseline, or the arc renders outside its own box.
        let radius = min(rect.height - arcLine, (rect.width - arcLine) / 2)
        let center = CGPoint(x: rect.midX, y: rect.maxY - arcLine / 2)
        var p = Path()
        // SwiftUI's y axis points down, so sweeping from 180° to 360° with
        // increasing angle passes through the top, not the bottom.
        p.addArc(
            center: center, radius: radius,
            startAngle: .degrees(180), endAngle: .degrees(360),
            clockwise: false
        )
        return p
    }
}

private func formatReset(_ epochSec: Int) -> String {
    let date = Date(timeIntervalSince1970: Double(epochSec))
    let time = date.formatted(date: .omitted, time: .shortened)
    if date.timeIntervalSinceNow < 24 * 60 * 60 {
        return "resets at \(time)"
    }
    let weekday = date.formatted(.dateTime.weekday(.abbreviated))
    return "resets \(weekday) \(time)"
}

private func countdownText(_ epochSec: Int) -> String {
    var seconds = epochSec - Int(Date().timeIntervalSince1970)
    if seconds <= 0 { return "" }
    let h = seconds / 3600
    let m = (seconds % 3600) / 60
    seconds %= 60
    if h >= 24 { return "in \(h / 24)d \(h % 24)h" }
    if h > 0 { return "in \(h)h \(String(format: "%02d", m))m" }
    if m > 0 { return "in \(m)m \(String(format: "%02d", seconds))s" }
    return "in \(seconds)s"
}

extension Color {
    init(rgb: (Double, Double, Double)) {
        self.init(red: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255)
    }
}
