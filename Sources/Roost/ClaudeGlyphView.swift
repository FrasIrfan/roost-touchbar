import AppKit
import QuartzCore

/// The agent's mark. Still when idle, turning and breathing while working,
/// blinking when it needs you.
///
/// Drawn once into Core Animation layers; the motion is layer animations,
/// so the app does no per-frame work. Each one asks for only the frames it
/// needs: left alone, macOS redraws the Touch Bar 60 times a second for a
/// mark that turns once in 44 s.
final class ClaudeGlyphView: NSView {
    enum State { case thinking, permission, done }

    var state: State = .done { didSet { if state != oldValue { configure() } } }
    var agent: AgentKind = .claude { didSet { if agent != oldValue { configure() } } }

    /// Rotates (working). Holds `mark`, which breathes.
    private let turner = CALayer()
    private let mark = CAShapeLayer()
    /// Letter for agents without a mark of their own, and their spinner.
    private let letter = CATextLayer()
    private let spinner = CAShapeLayer()
    /// Count of other sessions working or waiting, top right.
    private let badge = CAShapeLayer()
    private let badgeText = CATextLayer()
    private var badgeCount = 0
    private var badgeAlert = false
    private var configuredSize: NSSize = .zero

    // Motion, matching the old timer's speeds: one turn in about 44 s for
    // the mark, breathing 90% ± 10% every 6.5 s, blinking 0.35–1 every 1.3 s.
    private static let turnPeriod: CFTimeInterval = 43.6
    private static let breathePeriod: CFTimeInterval = 6.5
    private static let blinkPeriod: CFTimeInterval = 1.3
    private static let spinnerPeriod: CFTimeInterval = 1.6

    // Frames a second: the faster the motion, the more it needs to look smooth.
    private static let slowRate: Float = 15      // turn, breathe
    private static let pulseRate: Float = 20     // blink, badge
    private static let spinnerRate: Float = 30

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Reduce Motion switched on or off: redo the animations at once.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        // Low Power Mode too: the mark holds still, like the menu bar bird.
        NotificationCenter.default.addObserver(
            self, selector: #selector(powerStateChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        layerContentsRedrawPolicy = .never
        let root = layer!
        for l in [turner, mark, letter, spinner] as [CALayer] {
            l.contentsScale = 2      // the Touch Bar is a 2x display
        }
        root.addSublayer(turner)
        turner.addSublayer(mark)
        root.addSublayer(letter)
        root.addSublayer(spinner)
        root.addSublayer(badge)
        badge.addSublayer(badgeText)
        badge.contentsScale = 2
        badgeText.contentsScale = 2
        badgeText.alignmentMode = .center
        badge.isHidden = true
        letter.alignmentMode = .center
        configure()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func displayOptionsChanged() { configure() }

    /// macOS may post the power change on any thread.
    @objc private func powerStateChanged() { DispatchQueue.main.async { [weak self] in self?.configure() } }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    // Let taps fall through to the button this view sits in.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 30, height: 30) }

    override func layout() {
        super.layout()
        if bounds.size != configuredSize { configure() }
    }

    private func configure() {
        guard let root = layer else { return }
        configuredSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let b = bounds
        let center = CGPoint(x: b.midX, y: b.midY)
        for l in [turner, mark, letter, spinner] as [CALayer] {
            l.removeAllAnimations()
            l.bounds = b
            l.position = center
        }
        root.removeAllAnimations()
        root.opacity = 1
        layoutBadge()
        letter.isHidden = true
        spinner.isHidden = true
        mark.isHidden = false

        let color = agent.color
        let working = state == .thinking
        switch agent {
        case .cursor, .grok:
            mark.path = Self.cgPath(Self.cursorMarkPath(in: b))
            mark.fillColor = Self.cursorCubeFill.cgColor
            mark.strokeColor = nil
        case .claude:
            if state == .done {
                mark.path = Self.cgPath(Self.critterPath(in: b))
                mark.fillColor = color.cgColor
                mark.strokeColor = nil
            } else {
                mark.path = Self.cgPath(Self.starburstPath(in: b))
                mark.fillColor = nil
                mark.strokeColor = color.cgColor
                mark.lineWidth = 2
                mark.lineCap = .round
            }
        default:
            let d = min(b.width, b.height) * 0.72
            mark.path = CGPath(ellipseIn: CGRect(x: b.midX - d / 2, y: b.midY - d / 2, width: d, height: d), transform: nil)
            mark.fillColor = color.withAlphaComponent(0.18).cgColor
            mark.strokeColor = color.cgColor
            mark.lineWidth = 1.6
            let font = NSFont.systemFont(ofSize: d * 0.46, weight: .bold)
            letter.isHidden = false
            letter.string = NSAttributedString(string: agent.monogram ?? "?",
                                               attributes: [.font: font, .foregroundColor: color])
            let h = ceil(font.ascender - font.descender)
            letter.bounds = CGRect(x: 0, y: 0, width: b.width, height: h)
            if working {
                spinner.isHidden = false
                let r = min(b.width, b.height) / 2 - 1.2
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: r, startAngle: 0, endAngle: 85, clockwise: false)
                spinner.path = Self.cgPath(arc)
                spinner.fillColor = nil
                spinner.strokeColor = color.cgColor
                spinner.lineWidth = 2
                spinner.lineCap = .round
                spinner.add(Self.turn(period: Self.spinnerPeriod, rate: Self.spinnerRate), forKey: "turn")
            }
        }

        // Spin and breathe while working. Other agents' letters keep still
        // and the ring around them turns instead.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let still = reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled
        if still { spinner.removeAllAnimations() }
        if !still, working && agent.monogram == nil || working && (agent == .cursor || agent == .grok) {
            turner.add(Self.turn(period: Self.turnPeriod, rate: Self.slowRate), forKey: "turn")
            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.8
            breathe.toValue = 1.0
            breathe.duration = Self.breathePeriod / 2
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            Self.limit(breathe, to: Self.slowRate)
            mark.add(breathe, forKey: "breathe")
        }
        if state == .permission {
            let blink = CABasicAnimation(keyPath: "opacity")
            blink.fromValue = 1.0
            blink.toValue = 0.35
            blink.duration = (reduceMotion ? Self.blinkPeriod * 2 : Self.blinkPeriod) / 2
            blink.autoreverses = true
            blink.repeatCount = .infinity
            blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            Self.limit(blink, to: Self.pulseRate)
            root.add(blink, forKey: "blink")
        }
    }

    /// Other sessions working (grey) or needing you (red): a small number.
    func setBadge(_ count: Int, alert: Bool) {
        badgeCount = count
        badgeAlert = alert
        layoutBadge()
    }

    private func layoutBadge() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        badge.isHidden = badgeCount <= 0
        guard badgeCount > 0 else { return }
        let d: CGFloat = 13
        badge.frame = CGRect(x: bounds.maxX - d, y: bounds.maxY - d, width: d, height: d)
        badge.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: d, height: d), transform: nil)
        badge.fillColor = (badgeAlert ? NSColor(srgbRed: 0.93, green: 0.30, blue: 0.26, alpha: 1)
                                      : NSColor(white: 0.42, alpha: 1)).cgColor
        let font = NSFont.systemFont(ofSize: 9, weight: .bold)
        badgeText.string = NSAttributedString(string: badgeCount > 9 ? "9+" : "\(badgeCount)",
                                              attributes: [.font: font, .foregroundColor: NSColor.white])
        let h = ceil(font.ascender - font.descender)
        badgeText.frame = CGRect(x: 0, y: (d - h) / 2, width: d, height: h)
        // Pulse when one needs you.
        badge.removeAllAnimations()
        if badgeAlert {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.45
            pulse.duration = 0.65
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            Self.limit(pulse, to: Self.pulseRate)
            badge.add(pulse, forKey: "pulse")
        }
    }

    /// Counter-clockwise, like the old `phase * 0.15` turn.
    private static func turn(period: CFTimeInterval, rate: Float) -> CABasicAnimation {
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = 2 * Double.pi
        turn.duration = period
        turn.repeatCount = .infinity
        turn.timingFunction = CAMediaTimingFunction(name: .linear)
        limit(turn, to: rate)
        return turn
    }

    private static func limit(_ animation: CAAnimation, to rate: Float) {
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: rate / 2, maximum: rate, preferred: rate)
    }

    static func critter(in b: NSRect) -> CGPath { cgPath(critterPath(in: b)) }
    static func starburst(in b: NSRect) -> CGPath { cgPath(starburstPath(in: b)) }

    private static func starburstPath(in b: NSRect) -> NSBezierPath {
        let center = CGPoint(x: b.midX, y: b.midY)
        let rayLength = min(b.width, b.height) * 0.42
        let path = NSBezierPath()
        let rayCount = 9
        for i in 0..<rayCount {
            let angle = (CGFloat(i) / CGFloat(rayCount)) * 2 * .pi
            path.move(to: CGPoint(x: center.x + cos(angle) * rayLength * 0.35,
                                  y: center.y + sin(angle) * rayLength * 0.35))
            path.line(to: CGPoint(x: center.x + cos(angle) * rayLength,
                                  y: center.y + sin(angle) * rayLength))
        }
        return path
    }

    /// Idle: the little pixel Claude critter from Claude Code's welcome
    /// screen, traced from its block characters (" ▐▛███▜▌ / ▝▜█████▛▘ / ▘▘ ▝▝").
    private static let critter = [
        "..############..",
        "..##.######.##..",
        "################",
        "..############..",
        "...#.#....#.#...",
    ]

    private static func critterPath(in b: NSRect) -> NSBezierPath {
        let rows = critter
        let cols = rows[0].count
        // Terminal quadrant pixels are about twice as tall as they are wide.
        let pw = min(b.width / CGFloat(cols), b.height / CGFloat(rows.count) / 2)
        let ph = pw * 2
        let originX = b.midX - pw * CGFloat(cols) / 2
        let originY = b.midY + ph * CGFloat(rows.count) / 2
        let path = NSBezierPath()
        for (r, row) in rows.enumerated() {
            for (c, ch) in row.enumerated() where ch == "#" {
                path.appendRect(NSRect(x: originX + CGFloat(c) * pw,
                                       y: originY - CGFloat(r + 1) * ph,
                                       width: pw, height: ph))
            }
        }
        return path
    }

    /// NSBezierPath → CGPath (`cgPath` needs macOS 14; we target 12).
    private static func cgPath(_ path: NSBezierPath) -> CGPath {
        let out = CGMutablePath()
        var pts = [NSPoint](repeating: .zero, count: 3)
        for i in 0..<path.elementCount {
            switch path.element(at: i, associatedPoints: &pts) {
            case .moveTo: out.move(to: pts[0])
            case .lineTo: out.addLine(to: pts[0])
            case .curveTo, .cubicCurveTo: out.addCurve(to: pts[2], control1: pts[0], control2: pts[1])
            case .quadraticCurveTo: out.addQuadCurve(to: pts[1], control: pts[0])
            case .closePath: out.closeSubpath()
            @unknown default: break
            }
        }
        return out
    }

    /// `CUBE_2D_DARK.svg` from the brand kit linked on https://cursor.com/brand.
    /// The guidelines say 2D is the default and 2.5D is for larger applications,
    /// so the 30pt Control Strip uses this path. Fill is the file's `#edecec`.
    /// The kit ships still artwork only; there is no animation file in it.
    private static let cursorCubePathData =
        "M457.43,125.94L244.42,2.96c-6.84-3.95-15.28-3.95-22.12,0L9.3,125.94c-5.75,3.32-9.3,9.46-9.3,16.11v247.99c0,6.65,3.55,12.79,9.3,16.11l213.01,122.98c6.84,3.95,15.28,3.95,22.12,0l213.01-122.98c5.75-3.32,9.3-9.46,9.3-16.11v-247.99c0-6.65-3.55-12.79-9.3-16.11h-.01ZM444.05,151.99l-205.63,356.16c-1.39,2.4-5.06,1.42-5.06-1.36v-233.21c0-4.66-2.49-8.97-6.53-11.31L24.87,145.67c-2.4-1.39-1.42-5.06,1.36-5.06h411.26c5.84,0,9.49,6.33,6.57,11.39h-.01Z"
    private static let cursorViewBox = CGSize(width: 466.73, height: 532.09)
    /// `#edecec` from CUBE_2D_DARK.svg.
    private static let cursorCubeFill = NSColor(srgbRed: 237.0 / 255, green: 236.0 / 255, blue: 236.0 / 255, alpha: 1)

    /// The commands this file actually uses: M L l h v c Z. Parsed once per size.
    private static func cursorMarkPath(in b: NSRect) -> NSBezierPath {
        let d = Self.cursorCubePathData
        var i = d.startIndex
        func skip() {
            while i < d.endIndex, d[i] == " " || d[i] == "," { i = d.index(after: i) }
        }
        func readNum() -> CGFloat? {
            skip()
            guard i < d.endIndex else { return nil }
            let start = i
            if d[i] == "-" || d[i] == "+" { i = d.index(after: i) }
            var sawDigit = false
            while i < d.endIndex, d[i].isNumber || d[i] == "." {
                sawDigit = true
                i = d.index(after: i)
            }
            guard sawDigit, let value = Double(d[start..<i]) else {
                i = start
                return nil
            }
            return CGFloat(value)
        }

        let path = NSBezierPath()
        var cmd: Character = "M"
        var cx: CGFloat = 0
        var cy: CGFloat = 0
        let vb = Self.cursorViewBox
        let scale = min(b.width, b.height) * 0.92 / max(vb.width, vb.height)
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: b.midX + (x - vb.width / 2) * scale,
                    y: b.midY - (y - vb.height / 2) * scale)
        }

        while i < d.endIndex {
            skip()
            if i >= d.endIndex { break }
            let ch = d[i]
            if ch.isLetter {
                cmd = ch
                i = d.index(after: i)
            }
            switch cmd {
            case "M":
                guard let x = readNum(), let y = readNum() else { return path }
                cx = x
                cy = y
                path.move(to: pt(cx, cy))
                cmd = "L"
            case "L":
                guard let x = readNum(), let y = readNum() else { return path }
                cx = x
                cy = y
                path.line(to: pt(cx, cy))
            case "l":
                guard let dx = readNum(), let dy = readNum() else { return path }
                cx += dx
                cy += dy
                path.line(to: pt(cx, cy))
            case "h":
                guard let dx = readNum() else { return path }
                cx += dx
                path.line(to: pt(cx, cy))
            case "v":
                guard let dy = readNum() else { return path }
                cy += dy
                path.line(to: pt(cx, cy))
            case "c":
                guard let dx1 = readNum(), let dy1 = readNum(),
                      let dx2 = readNum(), let dy2 = readNum(),
                      let dx = readNum(), let dy = readNum() else { return path }
                let c1 = pt(cx + dx1, cy + dy1)
                let c2 = pt(cx + dx2, cy + dy2)
                cx += dx
                cy += dy
                path.curve(to: pt(cx, cy), controlPoint1: c1, controlPoint2: c2)
            case "Z", "z":
                path.close()
            default:
                return path
            }
        }
        return path
    }
}
