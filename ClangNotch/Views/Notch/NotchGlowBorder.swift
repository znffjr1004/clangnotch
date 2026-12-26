import SwiftUI

struct NotchGlowBorder: View {
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    let tones: [GlowTone]
    /// Travel along the outline at a constant speed instead of sweeping across it.
    /// The open panel's tall sides would otherwise light all at once and vanish.
    let tracesOutline: Bool
    let wingFade: WingFade?

    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var powerMonitor = PowerStateMonitor.shared
    /// Hidden for full screen, the panel is only transparent: the glow has to be paused.
    @ObservedObject private var ui = UICoordinator.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        tones: [GlowTone],
        tracesOutline: Bool = false,
        wingFade: WingFade? = nil
    ) {
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.tones = tones
        self.tracesOutline = tracesOutline
        self.wingFade = wingFade
    }

    private var hintShown: Bool {
        guard let wingFade else { return false }
        return wingFade.hintWidth > 0 && !wingFade.isSolid
    }

    var body: some View {
        NotchGlowLayers(
            topCornerRadius: topCornerRadius, bottomCornerRadius: bottomCornerRadius,
            tones: tones,
            tracesOutline: tracesOutline,
            paused: reduceMotion || !ui.isVisible,
            // Battery saver: at most 30 fps on battery. Measured GPU use: +17–19%p at 60 fps
            // (about 170 mW), +10%p at 30.
            maxFrameRate: settings.batterySaverEnabled && !powerMonitor.isCharging ? 30 : 0,
            wingFade: wingFade,
            spread: settings.glowSpread,
            tabProgress: hintShown ? 1 : 0
        )
        .animation(WingOpenHint.animation, value: hintShown)
        .allowsHitTesting(false)
    }
}

struct ClosedNotchJellyRipple: View {
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    let glowColor: Color

    @State private var isExpanded = false
    @Environment(\.notchIsland) private var island

    var body: some View {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: bottomCornerRadius,
            island: island
        )
        .stroke(glowColor.opacity(0.75), lineWidth: 1.5)
        .scaleEffect(
            x: isExpanded ? 1.08 : 0.62,
            y: isExpanded ? 1.38 : 0.72,
            anchor: .top
        )
        .opacity(isExpanded ? 0 : 0.8)
        .blur(radius: isExpanded ? 4 : 0)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: 0.62)) {
                isExpanded = true
            }
        }
    }
}

/// A one-shot highlight along the closed panel outline when the displayed command changes.
struct ClosedNotchToolTransitionWipe: View {
    let trigger: String
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat
    let tones: [GlowTone]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.notchIsland) private var island
    @State private var progress: CGFloat = 1
    @State private var isVisible = false
    @State private var colorIndex = 0
    @State private var wipeTask: Task<Void, Never>?

    init(
        trigger: String,
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat,
        tones: [GlowTone]
    ) {
        self.trigger = trigger
        self.topCornerRadius = topCornerRadius
        self.bottomCornerRadius = bottomCornerRadius
        self.tones = tones
    }

    var body: some View {
        GeometryReader { proxy in
            let bandWidth: CGFloat = 48
            let bandOffset = -bandWidth + progress * (proxy.size.width + bandWidth)
            let activeColor = tones.isEmpty ? Color.clear : tones[min(colorIndex, tones.count - 1)].bright

            if isVisible {
                NotchShape(
                    topCornerRadius: topCornerRadius,
                    bottomCornerRadius: bottomCornerRadius,
                    drawsTopEdge: false,
                    island: island
                )
                .stroke(activeColor.opacity(0.95), lineWidth: 2.5)
                .shadow(color: activeColor.opacity(0.8), radius: 8)
                .mask {
                    LinearGradient(
                        colors: [.clear, .white, .white, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: bandWidth)
                    .offset(x: bandOffset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) { oldValue, newValue in
            guard !oldValue.isEmpty, oldValue != newValue else { return }
            triggerWipe()
        }
        .onDisappear {
            wipeTask?.cancel()
        }
    }

    private func triggerWipe() {
        wipeTask?.cancel()

        if reduceMotion {
            isVisible = false
            return
        }

        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            progress = 0
            isVisible = true
            colorIndex = 0
        }

        wipeTask = Task {
            // The closed panel may be resizing for 0.35s. Waiting for that geometry
            // to settle keeps expansion and contraction transitions symmetrical.
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled else { return }
            // The 0.65 s sweep, shared by weight.
            let weights = tones.isEmpty ? [1] : tones.map(\.weight)
            let total = weights.reduce(0, +)
            var reached = 0.0
            for (index, weight) in weights.enumerated() {
                let step = 0.65 * weight / total
                reached += weight / total
                // Gemini's spectrum at one pace, not eased at each of its steps.
                let blends = tones.indices.contains(index) && tones[index].blends
                withAnimation(blends ? .linear(duration: step) : .easeInOut(duration: step)) {
                    colorIndex = index
                    progress = CGFloat(reached)
                }
                try? await Task.sleep(for: .seconds(step))
                guard !Task.isCancelled else { return }
            }
            isVisible = false
        }
    }
}

/// Here rather than in NotchMotion, which the layout checks compile without the app's singletons.
/// Layers, not a `TimelineView`: that took 30% of the main thread with eight sessions working.
struct TracingGlowOutline: NSViewRepresentable {
    var cornerRadius: CGFloat
    /// Never empty; several (Gemini) lie along the trace's tail, as on the phone's session card.
    var colors: [Color]
    /// The lap counts from here, so rows don't all go round in step.
    var since: Date? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var ui = UICoordinator.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var powerMonitor = PowerStateMonitor.shared

    init(cornerRadius: CGFloat, colors: [Color], since: Date? = nil) {
        self.cornerRadius = cornerRadius
        self.colors = colors
        self.since = since
    }

    init(cornerRadius: CGFloat, color: Color, since: Date? = nil) {
        self.init(cornerRadius: cornerRadius, colors: [color], since: since)
    }

    func makeNSView(context: Context) -> TracingGlowOutlineView { TracingGlowOutlineView() }

    func updateNSView(_ view: TracingGlowOutlineView, context: Context) {
        view.update(TracingGlowOutlineView.Config(
            cornerRadius: cornerRadius, colors: colors.map { NSColor($0) }, since: since,
            reduceMotion: reduceMotion, hidden: !ui.isVisible,
            maxFrameRate: settings.batterySaverEnabled && !powerMonitor.isCharging ? 30 : 0))
    }
}

final class TracingGlowOutlineView: NSView {
    struct Config: Equatable {
        var cornerRadius: CGFloat
        var colors: [NSColor]
        var since: Date?
        var reduceMotion: Bool
        var hidden: Bool
        var maxFrameRate: Float
    }

    private static let period = 3.0
    private static let rimWidth: CGFloat = 1.5
    private static let traceWidth: CGFloat = 2.2

    private let rim = CALayer()
    /// Flipped (y down), so the layer turns clockwise.
    private let trace = CALayer()
    private let border = CALayer()
    private let spinner = CAGradientLayer()
    private var config: Config?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        rim.cornerCurve = .continuous
        rim.borderWidth = Self.rimWidth
        border.cornerCurve = .continuous
        border.borderWidth = Self.traceWidth
        border.borderColor = NSColor.white.cgColor
        trace.isGeometryFlipped = true
        trace.mask = border
        spinner.type = .conic
        spinner.startPoint = CGPoint(x: 0.5, y: 0.5)
        spinner.endPoint = CGPoint(x: 1, y: 0.5)
        trace.addSublayer(spinner)
        layer?.addSublayer(rim)
        layer?.addSublayer(trace)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ new: Config) {
        let old = config
        guard old != new else { return }
        config = new
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.cornerRadius = new.cornerRadius
        border.cornerRadius = new.cornerRadius
        let first = new.colors[0]
        rim.borderColor = first.withAlphaComponent(0.22).cgColor
        // The conic layer's stops run against the turn, so they are mirrored: unmirrored, the
        // long fade trailed the lap. Several colours lie along the tail, the last at its head.
        let clear = first.withAlphaComponent(0).cgColor
        let bright = new.colors.map { $0.withAlphaComponent(0.55).cgColor }
        if bright.count == 1 {
            spinner.colors = [clear, clear, bright[0], clear]
            spinner.locations = [0, 0.75, 0.9, 1]
        } else {
            let step = 0.35 / Double(bright.count - 1)
            spinner.colors = [clear, clear] + bright + [new.colors[new.colors.count - 1].withAlphaComponent(0).cgColor]
            spinner.locations = ([0, 0.55] + bright.indices.map { 0.6 + Double($0) * step } + [1]).map { NSNumber(value: $0) }
        }
        trace.isHidden = new.reduceMotion
        CATransaction.commit()
        if old?.since != new.since || old?.reduceMotion != new.reduceMotion || old?.hidden != new.hidden
            || old?.maxFrameRate != new.maxFrameRate {
            restart()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.frame = bounds
        trace.frame = bounds
        border.frame = bounds
        // Wide enough to cover the row whichever way it is turned.
        let side = (bounds.width * bounds.width + bounds.height * bounds.height).squareRoot() + 2
        spinner.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        spinner.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    private func restart() {
        spinner.removeAllAnimations()
        guard let config else { return }
        let elapsed = Date().timeIntervalSince(config.since ?? Date(timeIntervalSinceReferenceDate: 0))
        let phase = elapsed.truncatingRemainder(dividingBy: Self.period) / Self.period
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinner.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(phase * 2 * .pi)))
        CATransaction.commit()
        guard !config.reduceMotion, !config.hidden else { return }

        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = 2 * Double.pi
        turn.duration = Self.period
        turn.repeatCount = .infinity
        turn.timeOffset = phase * Self.period
        turn.isRemovedOnCompletion = false
        if config.maxFrameRate > 0 {
            turn.preferredFrameRateRange = CAFrameRateRange(
                minimum: 30, maximum: config.maxFrameRate, preferred: config.maxFrameRate)
        }
        spinner.add(turn, forKey: "turn")
    }
}
