import AppKit
import QuartzCore

/// A chat finished: water in the agent's color flows in from the left and fills
/// the whole Touch Bar, its mark spins in and turns into the little critter with
/// "Done", and it flows out right.
///
/// All Core Animation, handed over once: the app does nothing per frame, and
/// nothing is left running afterwards.
final class DoneWaveView: NSView {
    /// From the first drop to the last.
    static let duration: CFTimeInterval = 4.5
    private static let filled: CFTimeInterval = 1.55
    private static let leaves: CFTimeInterval = 3.05

    /// The mark comes in, then turns into the critter.
    private static let lands: CFTimeInterval = 0.85
    private static let turns: CFTimeInterval = 1.5

    private let agent: AgentKind
    private let detail: String?
    private var started = false
    private var looks = 0
    /// Called once, when the water starts to flow.
    var onStart: (() -> Void)?
    private var stage: CGRect = .zero

    init(agent: AgentKind, detail: String?) {
        self.agent = agent
        self.detail = detail
        super.init(frame: NSRect(x: 0, y: 0, width: 1004, height: 30))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.masksToBounds = true
        setAccessibilityLabel("\(agent.displayName), done" + (detail.map { ", \($0)" } ?? ""))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        // The bar's size is settled once this layout pass is over.
        DispatchQueue.main.async { [weak self] in self?.beginWhenShown() }
    }

    /// Now and then the bar isn't on screen yet: nothing of the view shows, and
    /// its own width reaches far past the bar. Look again a moment later.
    private func beginWhenShown() {
        guard !started, looks == 0 else { return }
        look()
    }

    private func look() {
        guard !started else { return }
        if window != nil, visibleRect.width > 100 { return begin() }
        looks += 1
        guard looks < 60 else { return looks = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in self?.look() }
    }

    private func begin() {
        guard let root = layer else { return }
        // The view may reach past the end of the bar: center on what shows.
        stage = visibleRect
        started = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Everything plays in here. The ends melt into the black of the bar,
        // the top and bottom edges only soften.
        let edges = CALayer(), pool = CALayer()
        edges.frame = stage
        stage.origin = .zero
        pool.frame = stage
        edges.mask = Self.fade(stage, reach: 0.13, from: 0, vertical: false)
        pool.mask = Self.fade(stage, reach: 0.16, from: 0.4, vertical: true)
        edges.addSublayer(pool)
        root.addSublayer(edges)
        let start = root.convertTime(CACurrentMediaTime(), from: nil) + 0.1
        let water = addWater(to: pool, start: start)
        addBubbles(to: water, start: start)
        addMessage(to: water, start: start)
        CATransaction.commit()
        onStart?()
    }

    /// A mask that fades both ends of one direction, over `reach` of its length.
    private static func fade(_ frame: CGRect, reach: Double, from: Double, vertical: Bool) -> CALayer {
        let fade = CAGradientLayer()
        fade.frame = frame
        fade.startPoint = vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
        fade.endPoint = vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
        // An S-curve rather than a straight ramp, so no edge shows where it starts.
        let steps = stride(from: 0.0, through: 1.0, by: 0.125).map { t in
            (t * reach, from + (1 - from) * t * t * (3 - 2 * t))
        }
        let stops = steps + steps.reversed().map { (1 - $0.0, $0.1) }
        fade.locations = stops.map { NSNumber(value: $0.0) }
        fade.colors = stops.map { CGColor(gray: 0, alpha: $0.1) }
        return fade
    }

    // MARK: - Water

    /// How far the slope at the front and the back of the water reaches.
    private static let slope: CGFloat = 320

    /// Returns the layer inside the water: what's in it shows only where the
    /// water is, so the water uncovers it and carries it off.
    private func addWater(to root: CALayer, start: CFTimeInterval) -> CALayer {
        let color = agent.color.usingColorSpace(.sRGB) ?? agent.color
        let deep = color.blended(withFraction: 0.38, of: .black) ?? color
        let light = color.blended(withFraction: 0.22, of: .white) ?? color

        // Darker water runs ahead of the front and trails behind the back.
        let under = body(reach: 60, ripple: 150, phase: 1.4)
        under.fillColor = deep.cgColor
        flow(under, start: start)
        root.addSublayer(under)

        let water = CALayer()
        water.frame = stage
        water.backgroundColor = color.cgColor
        let shape = body(reach: 0, ripple: 115, phase: 0)
        flow(shape, start: start)
        water.mask = shape
        root.addSublayer(water)
        // A lighter current inside, so the full bar still looks like water.
        water.addSublayer(wave(length: 310, height: 5, top: stage.height * 0.38,
                               color: light.withAlphaComponent(0.45), period: 2.6))
        return water
    }

    /// One stretch of water, longer than the bar: it slopes up from the back,
    /// runs full, and slopes down to the front, with ripples on both slopes.
    private func body(reach: CGFloat, ripple: CGFloat, phase: CGFloat) -> CAShapeLayer {
        let length = bodyLength + 2 * reach, full = stage.height + 10
        func smooth(_ t: CGFloat) -> CGFloat { let c = min(max(t, 0), 1); return c * c * (3 - 2 * c) }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -reach, y: -20))
        for x in stride(from: CGFloat(0), through: length, by: 4) {
            let rise = smooth(min(x, length - x) / Self.slope)
            let waves = 5 * sin(x / ripple * 2 * .pi + phase) * min(1, 4 * rise)
            path.addLine(to: CGPoint(x: x - reach, y: -3 + rise * (full + 3) + waves * (1 - rise * 0.6)))
        }
        path.addLine(to: CGPoint(x: length - reach, y: -20))
        path.closeSubpath()
        let layer = CAShapeLayer()
        layer.path = path
        return layer
    }

    private var bodyLength: CGFloat { stage.width + 2 * Self.slope + 40 }

    /// In from the left, a rest while the bar is full, and out to the right.
    private func flow(_ layer: CALayer, start: CFTimeInterval) {
        let rest = -(Self.slope + 20)
        let travel = CAKeyframeAnimation(keyPath: "position.x")
        // A slow drift during the rest: it never quite stops.
        travel.values = [-bodyLength - 70, rest - 8, rest + 8, stage.width + 70]
        travel.keyTimes = [0, Self.filled, Self.leaves, Self.duration].map { NSNumber(value: $0 / Self.duration) }
        travel.timingFunctions = [CAMediaTimingFunction(controlPoints: 0.3, 0.15, 0.3, 1),
                                  CAMediaTimingFunction(name: .linear),
                                  CAMediaTimingFunction(controlPoints: 0.7, 0, 0.7, 0.85)]
        play(travel, on: layer, at: start, for: Self.duration)
    }

    /// One layer of water with a wavy top, moving sideways by a whole wave so it loops.
    private func wave(length: CGFloat, height: CGFloat, top: CGFloat, color: NSColor,
                      period: CFTimeInterval) -> CALayer {
        let from = -2 * length, to = stage.width + length
        let path = CGMutablePath()
        path.move(to: CGPoint(x: from, y: top - 300))
        var x = from
        while x <= to {
            path.addLine(to: CGPoint(x: x, y: top + height * sin(x / length * 2 * .pi)))
            x += 4
        }
        path.addLine(to: CGPoint(x: to, y: top - 300))
        path.closeSubpath()
        let layer = CAShapeLayer()
        layer.path = path
        layer.fillColor = color.cgColor
        let drift = CABasicAnimation(keyPath: "position.x")
        drift.fromValue = 0
        drift.toValue = length
        drift.duration = period
        drift.repeatDuration = Self.duration + 1
        layer.add(drift, forKey: "drift")
        return layer
    }

    private func addBubbles(to root: CALayer, start: CFTimeInterval) {
        for i in 0..<18 {
            let r = CGFloat.random(in: 1.2...3)
            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
            dot.fillColor = agent.textOnColor.withAlphaComponent(0.35).cgColor
            let x = stage.width * (CGFloat(i) + .random(in: 0.1...0.9)) / 18
            dot.position = CGPoint(x: x, y: -6)
            root.addSublayer(dot)
            let rise = CABasicAnimation(keyPath: "position.y")
            rise.fromValue = -6
            rise.toValue = stage.height + 6
            rise.timingFunction = CAMediaTimingFunction(name: .easeIn)
            play(rise, on: dot, at: start + .random(in: 1.0...2.1), for: .random(in: 0.7...0.95))
        }
    }

    // MARK: - Mark and words

    private func addMessage(to root: CALayer, start: CFTimeInterval) {
        let ink = agent.textOnColor
        let done = text(agent == .claude ? "Done" : "\(agent.displayName) is done",
                        .systemFont(ofSize: 18, weight: .bold), ink)
        let more = detail.map { text($0, .monospacedDigitSystemFont(ofSize: 14, weight: .medium), ink.withAlphaComponent(0.8)) }
        let mark: CGFloat = 26, gap: CGFloat = 10
        let total = mark + gap + done.bounds.width + (more.map { gap + 2 + $0.bounds.width } ?? 0)
        let midY = stage.midY
        var x = (stage.width - total) / 2

        let message = CALayer()
        message.frame = stage
        root.addSublayer(message)

        let logo = CAShapeLayer()
        logo.bounds = CGRect(x: 0, y: 0, width: mark, height: mark)
        logo.position = CGPoint(x: x + mark / 2, y: midY)
        logo.path = agent == .claude ? ClaudeGlyphView.starburst(in: logo.bounds) : Self.check(in: logo.bounds)
        logo.fillColor = nil
        logo.strokeColor = ink.cgColor
        logo.lineWidth = 2.6
        logo.lineCap = .round
        logo.lineJoin = .round

        // A ring runs out from the mark as it turns into the critter.
        let ripple = CAShapeLayer()
        ripple.bounds = logo.bounds
        ripple.position = logo.position
        ripple.path = CGPath(ellipseIn: logo.bounds, transform: nil)
        ripple.fillColor = nil
        ripple.strokeColor = ink.cgColor
        ripple.lineWidth = 1.5
        ripple.opacity = 0
        message.addSublayer(ripple)
        message.addSublayer(logo)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.6
        grow.toValue = 6
        let vanish = CABasicAnimation(keyPath: "opacity")
        vanish.fromValue = 0.5
        vanish.toValue = 0
        let out = CAMediaTimingFunction(name: .easeOut)
        grow.timingFunction = out
        vanish.timingFunction = out
        play(grow, on: ripple, at: start + Self.turns, for: 0.9)
        play(vanish, on: ripple, at: start + Self.turns, for: 0.9, holdBefore: false)

        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.001
        pop.toValue = 1
        pop.stiffness = 170
        pop.damping = 13
        play(pop, on: logo, at: start + Self.lands, for: pop.settlingDuration)
        if agent == .claude {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 2.5 * Double.pi
            spin.toValue = 0
            play(spin, on: logo, at: start + Self.lands, for: Self.turns + 0.2 - Self.lands)
            // Whirls shut, and the critter springs out of it with a small hop.
            let shut = CABasicAnimation(keyPath: "transform.scale")
            shut.fromValue = 1
            shut.toValue = 0.001
            shut.timingFunction = CAMediaTimingFunction(name: .easeIn)
            play(shut, on: logo, at: start + Self.turns, for: 0.2, holdBefore: false)

            let critter = CAShapeLayer()
            critter.bounds = CGRect(x: 0, y: 0, width: 30, height: 26)
            critter.position = logo.position
            critter.path = ClaudeGlyphView.critter(in: critter.bounds)
            critter.fillColor = ink.cgColor
            message.addSublayer(critter)
            let hatch = CASpringAnimation(keyPath: "transform.scale")
            hatch.fromValue = 0.001
            hatch.toValue = 1
            hatch.stiffness = 210
            hatch.damping = 12
            play(hatch, on: critter, at: start + Self.turns + 0.14, for: hatch.settlingDuration)
            let hop = CAKeyframeAnimation(keyPath: "position.y")
            hop.values = [midY, midY + 5, midY, midY + 2, midY]
            hop.keyTimes = [0, 0.3, 0.6, 0.8, 1]
            hop.timingFunctions = [.easeOut, .easeIn, .easeOut, .easeIn].map { CAMediaTimingFunction(name: $0) }
            play(hop, on: critter, at: start + Self.turns + 0.65, for: 0.5, holdBefore: false)
        }

        x += mark + gap
        for (i, line) in [done, more].compactMap({ $0 }).enumerated() {
            line.position = CGPoint(x: x + line.bounds.width / 2, y: midY)
            x += line.bounds.width + gap + 2
            message.addSublayer(line)
            let begin = start + Self.turns + 0.1 + 0.13 * Double(i)
            let up = CASpringAnimation(keyPath: "position.y")
            up.fromValue = midY - 26
            up.toValue = midY
            up.stiffness = 150
            up.damping = 17
            play(up, on: line, at: begin, for: up.settlingDuration)
            let show = CABasicAnimation(keyPath: "opacity")
            show.fromValue = 0
            show.toValue = 1
            play(show, on: line, at: begin, for: 0.25)
        }

        // Carried along as the water leaves; its back edge wipes it away.
        let leave = CABasicAnimation(keyPath: "position.x")
        leave.fromValue = message.position.x
        leave.toValue = message.position.x + 130
        leave.timingFunction = CAMediaTimingFunction(controlPoints: 0.6, 0, 0.8, 0.6)
        play(leave, on: message, at: start + Self.leaves, for: Self.duration - Self.leaves)
    }

    private func text(_ string: String, _ font: NSFont, _ color: NSColor) -> CATextLayer {
        let styled = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let layer = CATextLayer()
        layer.contentsScale = 2      // the Touch Bar is a 2x display
        layer.string = styled
        layer.bounds = CGRect(x: 0, y: 0, width: ceil(styled.size().width) + 1, height: ceil(font.ascender - font.descender))
        return layer
    }

    private static func check(in b: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: b.minX + b.width * 0.22, y: b.midY))
        path.addLine(to: CGPoint(x: b.minX + b.width * 0.43, y: b.minY + b.height * 0.29))
        path.addLine(to: CGPoint(x: b.minX + b.width * 0.8, y: b.minY + b.height * 0.74))
        return path
    }

    private func play(_ animation: CAAnimation, on layer: CALayer, at begin: CFTimeInterval,
                      for duration: CFTimeInterval, holdBefore: Bool = true) {
        animation.beginTime = begin
        animation.duration = duration
        animation.fillMode = holdBefore ? .both : .forwards
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: nil)
    }
}
