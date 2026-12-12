import AppKit

/// Roost's bird as a one-colour menu bar icon. These are template images, so macOS draws them white on a
/// dark menu bar and black on a light one. Same shapes as the logo (scripts/make-icon.swift), without the
/// Touch Bar and simplified for a bird 16 points tall.
enum MenuBarIcon {
    /// Where the wing is. Folded is the bird at rest.
    enum Wing: CaseIterable { case folded, up, halfUp, down }

    /// The part of the logo's 100 × 100 drawing that the icon shows, with room for the wing above and below.
    private static let box = CGRect(x: 10, y: 13.5, width: 80, height: 77)
    private static let height: CGFloat = 22

    static func image(_ wing: Wing = .folded) -> NSImage {
        let scale = height / box.height
        let size = NSSize(width: (box.width * scale).rounded(.up), height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -box.minX, y: -box.minY)
            ctx.setFillColor(.black)
            for part in [tail, beak, wingPath(wing)].compactMap({ $0 }) { ctx.addPath(part); ctx.fillPath() }
            ctx.addPath(body)
            ctx.addEllipse(in: CGRect(x: 63, y: 31, width: 8.4, height: 8.4)) // the eye is a hole
            ctx.fillPath(using: .evenOdd)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Roost"
        return image
    }

    private static let body: CGPath = {
        let p = CGMutablePath()
        func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2))
        }
        p.move(to: CGPoint(x: 64, y: 24.5))
        curve(71.5, 24.5, 77, 30, 77, 37.5)
        curve(77, 44.5, 75.5, 48, 74, 51.5)
        curve(73, 61, 66.5, 70.5, 56, 71.5)
        p.addLine(to: CGPoint(x: 36, y: 71.5))
        curve(30, 71.5, 26.5, 66.5, 28, 61)
        curve(29.5, 54.5, 38.5, 48, 50.5, 46)
        curve(52, 42, 51.5, 38.5, 51.5, 36.5)
        curve(51.5, 30, 57, 24.5, 64, 24.5)
        p.closeSubpath()
        return p
    }()

    private static let tail = polygon([(34, 56), (12.5, 73.5), (17, 79.5), (44, 71.5)])
    private static let beak = polygon([(76, 32), (89, 38.2), (76, 44)])

    private static func polygon(_ points: [(CGFloat, CGFloat)]) -> CGPath {
        let p = CGMutablePath()
        p.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        p.closeSubpath()
        return p
    }

    private static func wingPath(_ wing: Wing) -> CGPath? {
        /// From the shoulder along the front edge to the tip, and back along the feathers.
        func blade(_ shoulder: (CGFloat, CGFloat), _ front: (CGFloat, CGFloat), _ tip: (CGFloat, CGFloat),
                   _ back: (CGFloat, CGFloat), _ root: (CGFloat, CGFloat)) -> CGPath {
            func pt(_ q: (CGFloat, CGFloat)) -> CGPoint { CGPoint(x: q.0, y: q.1) }
            let p = CGMutablePath()
            p.move(to: pt(shoulder))
            p.addQuadCurve(to: pt(tip), control: pt(front))
            p.addQuadCurve(to: pt(root), control: pt(back))
            p.addLine(to: CGPoint(x: 50, y: 62))
            p.closeSubpath()
            return p
        }
        switch wing {
        case .folded: return nil
        case .up: return blade((50, 50), (46, 27), (25, 14.5), (20, 42), (33, 62))
        case .halfUp: return blade((50, 48), (34, 33), (11, 36), (16, 54), (34, 64))
        case .down: return blade((62, 66), (56, 85), (35, 90), (30, 78), (33, 66))
        }
    }
}

/// Puts the bird in the menu bar: still when the agents are idle, flapping while one works.
///
/// The flap is one Core Animation, handed over once when work starts and removed when it ends. macOS
/// plays it, so the app itself does nothing per frame (swapping the button's image on a timer cost
/// about 4% of a CPU core; this costs none). It moves at 10 frames a second, and in Low Power Mode or with
/// Reduce Motion the bird just holds its wing up.
final class MenuBarBird {
    private let button: NSStatusBarButton
    private let flapper = CALayer()
    private let folded = MenuBarIcon.image()
    private let raised = MenuBarIcon.image(.up)
    /// Takes the bird's place in the button while the layer shows it.
    private let blank = NSImage(size: MenuBarIcon.image().size)
    private var appearanceWatch: NSKeyValueObservation?
    private var flapping = false
    private var drawnForDark = true
    private var barIsDark: Bool {
        let best = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return best == .darkAqua || best == .vibrantDark
    }

    var isWorking = false { didSet { if isWorking != oldValue { update() } } }

    init(button: NSStatusBarButton) {
        self.button = button
        button.image = folded
        button.toolTip = "Roost"
        button.setAccessibilityLabel("Roost")
        NotificationCenter.default.addObserver(
            self, selector: #selector(settingsChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(settingsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        // The menu bar turns light or dark with the wallpaper: redraw in the other colour. Changing the
        // button also reports a change here, so only act when it really switched, or this never ends.
        appearanceWatch = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.flapping, self.barIsDark != self.drawnForDark else { return }
                self.startFlapping()
            }
        }
    }

    /// macOS may post the power change on any thread.
    @objc private func settingsChanged() { DispatchQueue.main.async { self.update() } }

    private func update() {
        let still = ProcessInfo.processInfo.isLowPowerModeEnabled
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if isWorking && !still { startFlapping() } else { stopFlapping(showing: isWorking ? raised : folded) }
    }

    private func stopFlapping(showing image: NSImage) {
        flapping = false
        flapper.removeAllAnimations()
        flapper.removeFromSuperlayer()
        button.image = image
    }

    private func startFlapping() {
        button.wantsLayer = true
        guard let host = button.layer else { return stopFlapping(showing: raised) }
        drawnForDark = barIsDark
        // The same strength macOS gives the other icons.
        let color = drawnForDark ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0, alpha: 0.85)
        // One beat, down and back up, so it loops without a jump.
        let beat: [MenuBarIcon.Wing] = [.up, .halfUp, .folded, .down, .folded, .halfUp]
        let pictures = Dictionary(uniqueKeysWithValues: MenuBarIcon.Wing.allCases.compactMap { wing in
            Self.picture(wing, color).map { (wing, $0) }
        })
        let frames = beat.compactMap { pictures[$0] }
        guard frames.count == beat.count else { return stopFlapping(showing: raised) }

        let motion = CAKeyframeAnimation(keyPath: "contents")
        motion.values = frames
        motion.calculationMode = .discrete
        motion.duration = 0.1 * Double(frames.count)
        motion.repeatCount = .infinity
        motion.isRemovedOnCompletion = false
        motion.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 10)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        button.image = blank
        let size = blank.size
        flapper.contentsScale = 2
        flapper.frame = CGRect(x: (button.bounds.width - size.width).rounded() / 2,
                               y: (button.bounds.height - size.height).rounded() / 2,
                               width: size.width, height: size.height)
        flapper.contents = frames.first
        if flapper.superlayer !== host { host.addSublayer(flapper) }
        flapper.add(motion, forKey: "flap")
        CATransaction.commit()
        flapping = true
    }

    /// One wing position as a ready-made picture, at Retina size.
    private static func picture(_ wing: MenuBarIcon.Wing, _ color: NSColor) -> CGImage? {
        let icon = MenuBarIcon.image(wing)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(icon.size.width * 2), pixelsHigh: Int(icon.size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = icon.size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let area = NSRect(origin: .zero, size: icon.size)
        icon.draw(in: area)
        color.set()
        area.fill(using: .sourceIn)
        return rep.cgImage
    }
}
