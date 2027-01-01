import AppKit

/// Owns Roost's Touch Bar presence:
///
///   collapsed (default): your normal Touch Bar, plus the Claude critter in the
///                        Control Strip while a Claude session is alive.
///   expanded (tap it):   [esc] [✳] [Thinking… 2m 14s] [Opus 5.5] [high effort] [◎]
///   picker (tap model/effort): [‹] [Model] [Fable 5.2 | Opus 5.5 | …]  (scrolls)
///   usage (tap ◎):       [‹] [Usage] [5-hour ▓▓░ 23% · resets in 2h] [Week ▓▓▓░ 41% · resets Fri]
///   done (auto, 3 s):    water fills the bar, [✳ Done · project · 2m 14s], and drains
///   permission (auto):   [esc] [✳] [Needs permission] [Allow Once] [Always Allow] [Reject]
final class TouchBarController: NSObject, NSTouchBarDelegate,
                                NSScrubberDataSource, NSScrubberDelegate, NSScrubberFlowLayoutDelegate {
    enum Status: String, Codable, Equatable {
        case ready, thinking, permission, attention, done

        var glyphState: ClaudeGlyphView.State {
            switch self {
            case .thinking: return .thinking
            case .permission, .attention: return .permission
            case .ready, .done: return .done
            }
        }
    }

    /// What fills the full-width bar: a model/effort picker, or plan usage.
    private enum Picker { case none, model, effort, usage, sessions, done }

    /// One entry in the session switcher.
    struct SessionChoice: Equatable {
        var key: String
        var title: String
        var agent: AgentKind
        var status: Status
        var focus: Focus
        var isShown: Bool
    }
    private var sessionChoices: [SessionChoice] = []
    private var sessionsButton: NSButton?
    private weak var liveScrubber: NSScrubber?

    private let sessionInfo: SessionInfo
    private let config = Config.load()
    private let claudeModels = ClaudeModels()
    /// What the model picker offers for Claude.
    private var claudeOptions: [ClaudeModels.Option] {
        config.models?.map { .init(value: $0, model: $0, name: SessionInfo.displayName($0)) } ?? claudeModels.options
    }
    private var status: Status = .ready

    // Elapsed-time tracking for the current piece of work.
    private var workStart: Date?
    private var lastDuration: TimeInterval?
    private var ticker: Timer?

    private var trayItem: NSCustomTouchBarItem?
    private var trayGlyph: ClaudeGlyphView?
    private var expandedBar: NSTouchBar?
    private var expandedGlyph: ClaudeGlyphView?
    private var statusLabel: NSTextField?
    private var modelButton: NSButton?
    /// Model and effort for an agent other than Claude (nil: Claude, or none known).
    private var agentModels: AgentModels?
    /// What you picked on the bar, kept until the agent's own value moves away
    /// from what it was then. Grok may not save `/effort` anywhere we can read.
    private var chosen: [AgentKind: (model: String?, effort: String?, base: AgentModels)] = [:]
    private var effortButton: NSButton?
    private var usageButton: NSButton?
    private var fiveHourMeter: UsageMeterView?
    private var weekMeter: UsageMeterView?
    /// True when we opened the bar ourselves for a permission prompt, so we
    /// know to close it again once it's answered.
    private var autoOpened = false
    /// You opened the bar and haven't closed it: keep it open across agent
    /// and window switches, and open it again when the icon comes back.
    private var keepOpen = false

    /// Claude-only bits of the bar, from hooks and the status line.
    struct Extras: Equatable {
        /// Second line: what it's doing, tasks, or context · cost · lines.
        var detail: String?
        /// Replaces the plain status: "Compacting…", "Stopped", "Failed · …".
        var note: String?
        /// Claude's permission mode, for the mode button.
        var mode: String?
        var contextPercent: Double?
        /// The session's terminal, so keys go to its tab.
        var tty: String?
        /// Where tapping the status takes you.
        var focus: Focus?
        /// Cursor's agent chat: no keys of its own, so no key that types (an
        /// Esc or Ctrl+C could land in a terminal panel and stop Claude there).
        var readOnly = false
    }

    enum Focus: Equatable {
        case session(host: String?, tty: String?)
        case t3
    }
    private var extras = Extras()
    private var escButton: NSButton?
    private var detailLabel: NSTextField?
    private var modeButton: NSButton?
    /// Shift+Tab sent: AppDelegate shows the next mode right away.
    var onCycleMode: (() -> Void)?
    /// Our Esc went to a working Claude: the app checks whether it stopped it.
    var onEscape: (() -> Void)?
    private var backgroundCount = 0
    private var backgroundNeedsYou = false

    /// Who the bar is showing. Claude keeps the pixel critter; other agents
    /// get their own mark, and the usage ring follows this agent.
    var agent: AgentKind = .claude
    private var plans: [AgentKind: PlanUsage] = [:]

    /// Bundle id of the app the active session runs in (from hooks).
    var hostApp: String?
    /// The tool the current permission prompt is about, e.g. "Bash".
    var permissionTool: String?

    private var picker: Picker = .none
    private var pickerOptions: [String] = []

    /// Plan usage of the agent shown (nil when that agent has no numbers).
    private var usage: PlanUsage? = PlanUsage.load()

    init(sessionInfo: SessionInfo) {
        self.sessionInfo = sessionInfo
        super.init()
        plans[.claude] = usage
        SystemModalTouchBar.showCloseBox()
        sessionInfo.onUpdate = { [weak self] in self?.refreshLabels() }
        claudeModels.onChange = { [weak self] in
            guard let self, self.picker == .model, self.agent == .claude else { return }
            self.pickerOptions = self.claudeOptions.map(\.value)
            self.liveScrubber?.reloadData()
        }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            _ = self.isExpandedVisible   // notices a ✕ close and restores the icon
            self.refreshLabels()
        }
    }

    // MARK: - Control Strip icon

    func showTrayIcon() {
        if let item = trayItem {
            // macOS drops the icon when a system-modal bar is closed (✕) and
            // doesn't say so: put it back on every event, it's harmless.
            SystemModalTouchBar.addToControlStrip(item)
            return
        }
        let item = NSCustomTouchBarItem(identifier: .tray)
        let button = NSButton(title: "", target: self, action: #selector(tapTray))
        button.isBordered = false
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        let glyph = ClaudeGlyphView(frame: NSRect(x: 3, y: 0, width: 30, height: 30))
        glyph.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        glyph.agent = agent
        glyph.state = status.glyphState
        button.addSubview(glyph)
        item.view = button
        trayItem = item
        trayGlyph = glyph
        glyph.setBadge(backgroundCount, alert: backgroundNeedsYou)
        SystemModalTouchBar.addToControlStrip(item)
        reassertTrayIcon(after: 1)   // the very first add doesn't always show
    }

    func hideTrayIcon() {
        if let bar = expandedBar { SystemModalTouchBar.dismiss(bar) }
        clearExpanded()
        if let item = trayItem { SystemModalTouchBar.removeFromControlStrip(item) }
        trayItem = nil
        trayGlyph = nil
    }

    // MARK: - Status

    private var isBusy: Bool { status == .thinking || status == .permission || status == .attention }

    /// Show one agent. A permission prompt still opens the answer buttons;
    /// `.attention` only blinks the icon (T3 is waiting, but the answer is a
    /// click in that app, not a key we should type).
    func present(agent: AgentKind, status: Status, host: String?, tool: String?,
                 workStart: Date? = nil, lastDuration: TimeInterval? = nil, models: AgentModels? = nil,
                 extras: Extras = Extras()) {
        let agentChanged = self.agent != agent
        // Items that come and go (detail, mode, compact) need a new layout.
        let layoutChanged = (extras.detail == nil) != (self.extras.detail == nil)
            || (extras.mode == nil) != (self.extras.mode == nil)
            || extras.readOnly != self.extras.readOnly
            || Self.canCompact(extras) != Self.canCompact(self.extras)
        let extrasChanged = extras != self.extras
        self.extras = extras
        self.agent = agent
        let newModels = applyChoice(models, for: agent)
        let modelsChanged = newModels != agentModels
        let hadModels = agentModels != nil
        agentModels = newModels
        hostApp = host
        if let tool { permissionTool = tool }
        showTrayIcon()
        trayGlyph?.agent = agent
        expandedGlyph?.agent = agent
        // Each agent has its own numbers: never show Claude's ring for Grok.
        if plans[agent] != usage {
            let hadRing = usage != nil
            usage = plans[agent]
            if hadRing != (usage != nil) && !agentChanged && isExpandedVisible && picker == .none && self.status != .permission {
                expand()
            }
        }
        let statusChanged = status != self.status
        if statusChanged { setStatus(status) }
        // The source owns the timer: a tab switch must not restart it.
        let timerChanged = (status == .thinking && workStart != nil && workStart != self.workStart)
            || (status == .done && lastDuration != nil && lastDuration != self.lastDuration)
        if status == .thinking, let workStart { self.workStart = workStart }
        if status == .done, let lastDuration { self.lastDuration = lastDuration }
        trayGlyph?.agent = agent
        trayGlyph?.state = self.status.glyphState
        expandedGlyph?.agent = agent
        expandedGlyph?.state = self.status.glyphState
        if agentChanged && isExpandedVisible && self.status != .permission {
            // The usage view stays on usage (now this agent's); a model or
            // effort list belongs to the agent it was opened for.
            if picker != .usage { picker = .none }
            expand()
        } else if keepOpen && !isExpandedVisible && self.status != .permission {
            if picker != .usage { picker = .none }
            expand()
        } else if modelsChanged && agent != .claude && hadModels != (newModels != nil)
                    && isExpandedVisible && picker == .none && self.status != .permission {
            expand()
        } else if layoutChanged && isExpandedVisible && picker == .none && self.status != .permission {
            expand()
        } else if (agentChanged && !statusChanged) || timerChanged || modelsChanged || extrasChanged {
            refreshLabels()
        }
        relayoutIfNeeded()
    }

    /// Latest plan numbers for an agent: Claude's status line, T3's cache,
    /// or `agent usage` for Grok.
    func noteUsage(_ plan: PlanUsage, for agent: AgentKind) {
        // Claude Code leaves out a window once it has reset: keep the last one.
        let plan = agent == .claude ? plan.merged(into: plans[.claude]) : plan
        guard plans[agent] != plan else { return }
        plans[agent] = plan
        if agent == .claude { plan.save() }
        guard agent == self.agent else { return }
        updateUsage(plan)
    }

    /// Keeps a model or effort picked on the bar until the agent reports a
    /// change of its own.
    private func applyChoice(_ models: AgentModels?, for agent: AgentKind) -> AgentModels? {
        guard var m = models else { return nil }
        guard let pick = chosen[agent] else { return m }
        if m.model != pick.base.model || m.effort != pick.base.effort {
            chosen[agent] = nil
            return m
        }
        if let model = pick.model { m.model = model }
        if let effort = pick.effort { m.effort = effort }
        return m
    }

    private var modelTitle: String { agent == .claude ? sessionInfo.modelName : (agentModels?.modelName ?? "Model") }
    /// Just the level next to the model ("high"), to leave room on the bar.
    private var effortTitle: String {
        if agent == .claude { return sessionInfo.effort ?? "effort" }
        guard let m = agentModels else { return "effort" }
        return (m.effort ?? "effort") + (m.fast == true ? " · fast" : "")
    }

    /// Whether our expanded bar is really on screen. Closing it with the
    /// system ✕ doesn't tell us, so ask the bar rather than trust expandedBar.
    private var isExpandedVisible: Bool {
        guard let bar = expandedBar else { return false }
        if bar.isVisible { return true }
        // Closed behind our back (the system ✕): forget it, and put the
        // icon back, since macOS takes it out of the Control Strip then.
        ActivityLog.write("bar was closed with ✕")
        keepOpen = false
        clearExpanded()
        picker = .none
        reassertTrayIcon()
        return false
    }

    func setStatus(_ new: Status) {
        let old = status
        guard new != old else { return }
        status = new

        // Timer: a fresh piece of work starts when Claude begins thinking
        // after being idle/done; a permission pause doesn't reset it.
        if new == .thinking && (old == .ready || old == .done) {
            workStart = Date()
            lastDuration = nil
        }
        if new == .done, let start = workStart {
            lastDuration = Date().timeIntervalSince(start)
            workStart = nil
        }

        // Haptic nudge when Claude needs you or has finished.
        if new == .permission {
            Haptics.nudge(times: 2)
        } else if new == .attention && old != .permission {
            Haptics.nudge(times: 1)
        } else if new == .done && (old == .thinking || old == .permission || old == .attention) {
            Haptics.nudge(times: 1)
        }

        trayGlyph?.state = new.glyphState
        expandedGlyph?.state = new.glyphState

        if new == .permission {
            // Pop open with answer buttons, unless already showing them.
            autoOpened = !isExpandedVisible || autoOpened
            picker = .none
            expand()
        } else if old == .permission {
            permissionTool = nil
            // Answered (here or in the terminal): close if we opened it,
            // otherwise swap back to the normal expanded layout.
            if autoOpened && !keepOpen { collapse() } else if isExpandedVisible || keepOpen { expand() }
            autoOpened = false
        }

        // Model/effort can only be changed while Claude is idle: if it starts
        // working while a picker is open, go back to the status view.
        if isBusy && (picker == .model || picker == .effort) && new != .permission && isExpandedVisible {
            picker = .none
            expand()
        }
        refreshLabels()
        relayoutIfNeeded()
    }

    private var statusText: String {
        // Other agents use the same words as Claude, after their name.
        let prefix = agent == .claude ? "" : agent.displayName + " · "
        var text: String
        switch status {
        case .ready: text = "Ready"
        case .attention: text = "Needs you"
        case .permission:
            text = "Needs permission"
            if let tool = permissionTool { text += " · " + Self.toolLabel(tool) }
        case .thinking:
            text = extras.note ?? "Thinking…"
            if let start = workStart { text += " " + Self.format(Date().timeIntervalSince(start)) }
        case .done:
            text = extras.note ?? "Done ✓"
            if let d = lastDuration { text += " " + Self.format(d) }
        }
        return prefix + text
    }

    /// The main view's items depend on busy/idle and on what Claude reports:
    /// swap them in place when that changes (a crossfade, no slide).
    private func relayoutIfNeeded() {
        guard picker == .none, let bar = expandedBar, bar.isVisible,
              bar.defaultItemIdentifiers != expandedItemIdentifiers() else { return }
        expand()
    }

    /// Runs every second while the timer counts: set only what changed, since
    /// each change makes AppKit lay the Touch Bar out again.
    private func refreshLabels() {
        Self.set(statusLabel, statusText)
        Self.set(detailLabel, extras.detail ?? "")
        Self.set(modeButton, Self.modeTitle(extras.mode))
        Self.set(escButton, escTitle)
        if statusLabel?.textColor != agent.color { statusLabel?.textColor = agent.color }
        Self.set(modelButton, modelTitle)
        Self.set(effortButton, effortTitle)
        // Greyed out while Claude is working; tappable once it's idle.
        if modelButton?.isEnabled == isBusy { modelButton?.isEnabled = !isBusy }
        if effortButton?.isEnabled == isBusy { effortButton?.isEnabled = !isBusy }
        // Usage: the ring, and the meters' "resets in …" countdown.
        if let usageButton {
            let ring = UsageRing.image(usage, accent: agent.color)
            if usageButton.image !== ring { usageButton.image = ring }
        }
        updateAccessibility()
        // The meters count down to the reset, so they redraw while open.
        if picker == .usage {
            fiveHourMeter?.usageWindow = usage?.fiveHour
            weekMeter?.usageWindow = usage?.sevenDay
        }
    }

    private static func set(_ field: NSTextField?, _ text: String) {
        if let field, field.stringValue != text { field.stringValue = text }
    }

    private static func set(_ button: NSButton?, _ text: String) {
        if let button, button.title != text { button.title = text }
    }

    /// New numbers for the agent shown. Called on the main thread.
    private func updateUsage(_ new: PlanUsage) {
        let firstTime = usage == nil
        usage = new
        // The ring only appears once there are numbers: add it if the bar is open.
        if firstTime && isExpandedVisible && picker == .none && status != .permission { expand() }
        refreshLabels()
    }

    /// "mcp__github__create_issue" → "github create_issue"; others as-is.
    static func toolLabel(_ tool: String) -> String {
        let label = tool.hasPrefix("mcp__") ? tool.dropFirst(5).replacingOccurrences(of: "__", with: " ") : tool
        // Keep it short so the three answer buttons always fit.
        return label.count > 18 ? label.prefix(17) + "…" : label
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    // MARK: - Expanded view

    /// A Claude session just started: open the bar on it, as if the icon was
    /// tapped. Left alone while a prompt or a picker is up.
    func openForNewSession() {
        showTrayIcon()
        guard status != .permission, picker == .none else { return }
        ActivityLog.write("open bar: session started")
        autoOpened = false
        keepOpen = true
        expand()
    }

    @objc private func tapTray() {
        ActivityLog.write("tap tray status=\(status) barShowing=\(isExpandedVisible)")
        autoOpened = false
        keepOpen = true
        picker = .none
        expand()
    }

    private var expandedFullWidth = false

    private func expand() {
        let ids = expandedItemIdentifiers()
        let fullWidth = picker != .none
        // Same width as the bar on screen: swap its items in place. Presenting
        // a new bar makes macOS slide the old one out and the new one in,
        // with your normal Touch Bar showing between (the flash on switches).
        if let bar = expandedBar, bar.isVisible, fullWidth == expandedFullWidth {
            clearItems()
            bar.defaultItemIdentifiers = []
            bar.defaultItemIdentifiers = ids
            return
        }
        let old = expandedBar
        clearExpanded()
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = ids
        expandedBar = bar
        expandedFullWidth = fullWidth
        SystemModalTouchBar.present(bar, trayIdentifier: NSTouchBarItem.Identifier.tray.rawValue,
                                    fullWidth: fullWidth)
        if let old { SystemModalTouchBar.dismiss(old) }
    }

    private func expandedItemIdentifiers() -> [NSTouchBarItem.Identifier] {
        if status == .permission {
            return [.escKey, .glyph, .status, .flexibleSpace, .allowOnce, .alwaysAllow, .reject]
        }
        if picker == .usage {
            // One item for the whole view, so a tap anywhere on it goes back.
            return [.usagePanel]
        }
        if picker == .done { return [.doneWave] }
        if picker == .sessions { return [.back, .scrubber] }
        if picker != .none { return [.back, .pickerTitle, .scrubber] }
        let detail: [NSTouchBarItem.Identifier] = extras.detail == nil ? [] : [.detail]
        // The switcher sits on the left, next to esc, under the left hand.
        let left: [NSTouchBarItem.Identifier] = (extras.readOnly ? [] : [.escKey])
            + (sessionChoices.count >= 2 ? [.sessionsButton] : []) + [.glyph, .status]
        let ring: [NSTouchBarItem.Identifier] = usage == nil ? [] : [.usageButton]
        if agent != .claude {
            return left + detail
                + (agentModels == nil || isBusy ? [] : [.modelButton, .effortButton]) + ring
        }
        let mode: [NSTouchBarItem.Identifier] = extras.mode == nil ? [] : [.modeButton]
        // Working: model and effort can't change, so their room goes to what
        // Claude is doing. Idle: the controls, and compact when context is high.
        if isBusy { return left + detail + mode + ring }
        return left + detail + mode
            + (Self.canCompact(extras) ? [.compactButton] : [])
            + [.modelButton, .effortButton] + ring
    }

    private func collapse() {
        if let bar = expandedBar { SystemModalTouchBar.minimize(bar) }
        clearExpanded()
        picker = .none
        reassertTrayIcon()
    }

    /// Puts the icon back in the Control Strip shortly after a change, when
    /// macOS may have dropped it.
    private func reassertTrayIcon(after delay: TimeInterval = 0.4) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            if let item = self?.trayItem { SystemModalTouchBar.addToControlStrip(item) }
        }
    }

    private func clearExpanded() {
        expandedBar = nil
        clearItems()
    }

    /// Forget the item views; the bar asks its delegate for fresh ones.
    private func clearItems() {
        expandedGlyph = nil
        statusLabel = nil
        detailLabel = nil
        sessionsButton = nil
        modeButton = nil
        escButton = nil
        modelButton = nil
        effortButton = nil
        usageButton = nil
        fiveHourMeter = nil
        weekMeter = nil
    }

    func touchBar(_ touchBar: NSTouchBar,
                  makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        switch identifier {
        case .escKey:
            // A system-modal bar hides the physical Esc, so draw our own.
            let item = button(identifier, escTitle, #selector(pressEscape))
            escButton = item.view as? NSButton
            return item
        case .detail:
            let item = label(identifier, extras.detail ?? "", weight: .regular, color: NSColor(white: 0.62, alpha: 1))
            detailLabel = item.view as? NSTextField
            detailLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            detailLabel?.lineBreakMode = .byTruncatingTail
            if let v = detailLabel { addFocusTap(v) }
            detailLabel?.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detailLabel?.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
            // When the bar is full, the detail line goes first.
            item.visibilityPriority = .low
            return item
        case .modeButton:
            let item = button(identifier, Self.modeTitle(extras.mode), #selector(cycleMode))
            modeButton = item.view as? NSButton
            if extras.mode == "plan" || extras.mode == "bypassPermissions" {
                modeButton?.bezelColor = NSColor(srgbRed: 0.30, green: 0.22, blue: 0.45, alpha: 1)
            }
            return item
        case .compactButton:
            let item = button(identifier, "compact", #selector(compact))
            (item.view as? NSButton)?.bezelColor = NSColor(srgbRed: 0.45, green: 0.30, blue: 0.10, alpha: 1)
            return item
        case .glyph:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let glyph = ClaudeGlyphView(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
            glyph.agent = agent
            glyph.state = status.glyphState
            expandedGlyph = glyph
            item.view = glyph
            addFocusTap(glyph)
            return item
        case .status:
            let item = label(identifier, statusText, weight: .medium, color: agent.color)
            statusLabel = item.view as? NSTextField
            if let v = statusLabel { addFocusTap(v) }
            return item
        case .modelButton:
            let item = button(identifier, modelTitle, #selector(openModelPicker))
            modelButton = item.view as? NSButton
            modelButton?.isEnabled = !isBusy
            return item
        case .effortButton:
            let item = button(identifier, effortTitle, #selector(openEffortPicker))
            effortButton = item.view as? NSButton
            effortButton?.isEnabled = !isBusy
            return item
        case .usageButton:
            // A small ring instead of a text pill: plan usage at a glance.
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.visibilityPriority = .high
            let button = NSButton(image: UsageRing.image(usage, accent: agent.color), target: self, action: #selector(openUsage))
            button.imagePosition = .imageOnly
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            item.view = button
            usageButton = button
            return item
        case .sessionsButton:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.visibilityPriority = .high
            let button = NSButton(title: "", target: self, action: #selector(openSessions))
            button.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Sessions")
            button.imagePosition = .imageLeading
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            sessionsButton = button
            styleSessionsButton()
            item.view = button
            return item
        case .usagePanel:
            let item = NSCustomTouchBarItem(identifier: identifier)
            item.view = usagePanel()
            return item
        case .doneWave:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let wave = DoneWaveView(agent: doneAgent, detail: doneDetail)
            let run = doneRun
            wave.onStart = { [weak self] in self?.scheduleEnd(run, after: DoneWaveView.duration + 0.15) }
            Self.fillBar(wave)
            let tap = NSClickGestureRecognizer(target: self, action: #selector(endDone))
            tap.allowedTouchTypes = .direct
            wave.addGestureRecognizer(tap)
            item.view = wave
            return item
        case .allowOnce:
            return button(identifier, "Allow Once", #selector(allowOnce))
        case .alwaysAllow:
            return button(identifier, "Always Allow", #selector(alwaysAllow))
        case .reject:
            let item = button(identifier, "Reject", #selector(reject))
            (item.view as? NSButton)?.bezelColor = NSColor(srgbRed: 0.45, green: 0.15, blue: 0.12, alpha: 1)
            return item
        case .back:
            return button(identifier, "‹ Back", #selector(closePicker))
        case .pickerTitle:
            return label(identifier, picker == .model ? "Model" : "Effort", weight: .medium, color: agent.color)
        case .scrubber:
            let item = NSCustomTouchBarItem(identifier: identifier)
            let scrubber = NSScrubber()
            scrubber.register(OptionItemView.self, forItemIdentifier: .option)
            let layout = NSScrubberFlowLayout()
            layout.itemSpacing = 6
            scrubber.scrubberLayout = layout
            scrubber.mode = .free                       // swipe to scroll when it overflows
            scrubber.itemAlignment = .none
            scrubber.showsAdditionalContentIndicators = true
            scrubber.dataSource = self
            scrubber.delegate = self
            liveScrubber = scrubber
            scrubber.translatesAutoresizingMaskIntoConstraints = false
            scrubber.widthAnchor.constraint(equalToConstant: 780).isActive = true
            scrubber.reloadData()
            item.view = scrubber
            return item
        default:
            return nil
        }
    }

    private func button(_ id: NSTouchBarItem.Identifier, _ title: String, _ action: Selector) -> NSCustomTouchBarItem {
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = NSButton(title: title, target: self, action: action)
        return item
    }

    private func label(_ id: NSTouchBarItem.Identifier, _ text: String,
                       weight: NSFont.Weight, color: NSColor) -> NSCustomTouchBarItem {
        let item = NSCustomTouchBarItem(identifier: id)
        let field = NSTextField(labelWithString: text)
        field.font = .monospacedDigitSystemFont(ofSize: 14, weight: weight)
        field.textColor = color
        item.view = field
        return item
    }

    // MARK: - Model / effort picker

    @objc private func openModelPicker() { openPicker(.model) }
    @objc private func openEffortPicker() { openPicker(.effort) }

    private func openPicker(_ kind: Picker) {
        ActivityLog.write("open picker \(kind) status=\(status)")
        guard !isBusy else { return }   // only while the agent is idle
        if agent != .claude {
            guard let m = agentModels else { return }
            pickerOptions = kind == .model ? m.models.map(\.id) : m.efforts
            // Grok's faster serving tier is a setting on the model.
            if kind == .effort && m.modelSupportsFast { pickerOptions.append(Self.fastOption) }
        } else {
            pickerOptions = kind == .model ? claudeOptions.map(\.value) : config.efforts
            if kind == .model { refreshClaudeModels() }
        }
        picker = kind
        expand()
    }

    /// Look for new Claude models. `pid`: a running Claude Code, if known.
    func refreshClaudeModels(pid: Int32? = nil) {
        if config.models == nil { claudeModels.refresh(pid: pid) }
    }

    /// Usage can be looked at any time, even while Claude is working.
    @objc private func openUsage() {
        ActivityLog.write("open usage status=\(status)")
        guard status != .permission else { return }
        keepOpen = true
        picker = .usage
        expand()
    }

    /// Show a picker without a physical tap (used by the local debug event).
    func debugOpenPicker(_ which: String) {
        showTrayIcon()
        switch which {
        case "usage": openUsage()
        case "bar": tapTray()
        case "done": celebrateDone(agent: agent, detail: extras.detail)
        case "sessions": openSessions()
        default: openPicker(which == "effort" ? .effort : .model)
        }
    }

    @objc private func closePicker() {
        picker = .none
        expand()
    }

    /// The usage view: back, title and meters on one surface as wide as the
    /// bar. Nothing on it needs a tap of its own, so a tap anywhere goes back.
    private func usagePanel() -> NSView {
        let back = NSButton(title: "‹ Back", target: self, action: #selector(closeUsage))
        let title = NSTextField(labelWithString: agent == .claude ? "Usage" : "\(agent.displayName) usage")
        title.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        title.textColor = agent.color
        let row = NSStackView(views: [back, title])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 32
        row.setCustomSpacing(8, after: back)
        func add(_ name: String, _ window: PlanUsage.Window?) -> UsageMeterView {
            let meter = UsageMeterView()
            meter.accent = agent.color
            meter.title = name
            meter.usageWindow = window
            row.addArrangedSubview(meter)
            return meter
        }
        // Only the windows this agent reports (Grok has a weekly one only).
        if usage?.fiveHour != nil || usage == nil { fiveHourMeter = add("5-hour", usage?.fiveHour) }
        if usage?.sevenDay != nil || usage == nil { weekMeter = add("Week", usage?.sevenDay) }

        let panel = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(row)
        Self.fillBar(panel)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: panel.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
        ])
        let tap = NSClickGestureRecognizer(target: self, action: #selector(closeUsage))
        tap.allowedTouchTypes = .direct
        panel.addGestureRecognizer(tap)
        return panel
    }

    /// Makes a view as wide as the bar.
    private static func fillBar(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        // Wider than any bar, but only as a wish: it takes the room there is.
        let fill = view.widthAnchor.constraint(equalToConstant: 2000)
        fill.priority = .defaultLow
        NSLayoutConstraint.activate([fill, view.heightAnchor.constraint(equalToConstant: 30)])
    }

    // MARK: - Done animation

    private var doneAgent: AgentKind = .claude
    private var doneDetail: String?
    private var doneRun = 0
    private var doneOverBar = false

    /// A chat finished: play the water over the whole bar, then put back what
    /// was there. Never over a prompt or something you opened.
    func celebrateDone(agent: AgentKind, detail: String?) {
        guard trayItem != nil, status != .permission, status != .attention,
              picker == .none || picker == .done,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        ActivityLog.write("done animation: \(agent.displayName)")
        if picker != .done { doneOverBar = isExpandedVisible }
        doneAgent = agent
        doneDetail = detail
        doneRun += 1
        let run = doneRun
        picker = .done
        expand()
        // The water sets the real end once it flows; this is in case it never does.
        scheduleEnd(run, after: DoneWaveView.duration + 1.5)
    }

    private func scheduleEnd(_ run: Int, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            if self?.doneRun == run { self?.endDone() }
        }
    }

    /// Over, or tapped away.
    @objc private func endDone() {
        guard picker == .done else { return }
        picker = .none
        if doneOverBar || keepOpen { expand() } else { collapse() }
    }

    /// The Back button and the surface under it can both report one tap.
    @objc private func closeUsage() {
        guard picker == .usage else { return }
        ActivityLog.write("close usage")
        closePicker()
    }

    /// The switcher's button: how many sessions, red when one needs you.
    private func styleSessionsButton() {
        guard let button = sessionsButton else { return }
        button.title = "\(sessionChoices.count)"
        let waiting = sessionChoices.filter { !$0.isShown && ($0.status == .permission || $0.status == .attention) }.count
        button.bezelColor = waiting > 0 ? Self.needsYouColor : nil
        button.setAccessibilityLabel("\(sessionChoices.count) sessions" + (waiting > 0 ? ", \(waiting) need you" : "") + ". Switch session")
    }

    func setSessions(_ choices: [SessionChoice]) {
        guard choices != sessionChoices else { return }
        let countChanged = (choices.count >= 2) != (sessionChoices.count >= 2)
        sessionChoices = choices
        styleSessionsButton()
        if picker == .sessions {
            pickerOptions = choices.map(\.key)
            if choices.isEmpty { closePicker() } else { liveScrubber?.reloadData() }
        } else if countChanged {
            relayoutIfNeeded()
        }
    }

    /// Switching sessions types nothing, so it works while one is working.
    @objc private func openSessions() {
        ActivityLog.write("open sessions (\(sessionChoices.count))")
        guard status != .permission, !sessionChoices.isEmpty else { return }
        keepOpen = true
        pickerOptions = sessionChoices.map(\.key)
        picker = .sessions
        expand()
    }

    private var currentPickerIndex: Int? {
        switch picker {
        case .model:
            if agent == .claude {
                return sessionInfo.model.flatMap { now in claudeOptions.firstIndex { $0.runs(now) } }
            }
            return agentModels?.model.flatMap { pickerOptions.firstIndex(of: $0) }
        case .effort:
            let now = agent == .claude ? sessionInfo.effort : agentModels?.effort
            return now.flatMap { pickerOptions.firstIndex(of: $0) }
        case .sessions: return sessionChoices.firstIndex { $0.isShown }
        case .none, .done, .usage: return nil
        }
    }

    private func optionTitle(_ index: Int) -> String {
        let option = pickerOptions[index]
        if picker == .sessions, index < sessionChoices.count {
            let c = sessionChoices[index]
            return c.title + "  " + Self.shortStatus(c.status)
        }
        guard picker == .model else { return option }
        if agent != .claude {
            return agentModels?.models.first(where: { $0.id == option })?.name ?? option
        }
        return claudeOptions.first(where: { $0.value == option })?.name ?? SessionInfo.displayName(option)
    }

    func numberOfItems(for scrubber: NSScrubber) -> Int { pickerOptions.count }

    func scrubber(_ scrubber: NSScrubber, viewForItemAt index: Int) -> NSScrubberItemView {
        let view = scrubber.makeItem(withIdentifier: .option, owner: nil) as? OptionItemView
            ?? OptionItemView(frame: .zero)
        if picker == .sessions, index < sessionChoices.count {
            // Sessions waiting on you stand out in red, whichever agent.
            let c = sessionChoices[index]
            view.configure(title: optionTitle(index), isCurrent: c.isShown, agent: c.agent,
                           alert: c.status == .permission || c.status == .attention)
            view.setAccessibilityLabel("\(c.agent.displayName) session \(c.title), \(Self.shortStatus(c.status))")
            return view
        }
        let isFast = pickerOptions[index] == Self.fastOption
        view.configure(title: optionTitle(index),
                       isCurrent: isFast ? agentModels?.fast == true : index == currentPickerIndex, agent: agent)
        return view
    }

    func scrubber(_ scrubber: NSScrubber, layout: NSScrubberFlowLayout, sizeForItemAt index: Int) -> NSSize {
        let width = (optionTitle(index) as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: 15)]).width
        return NSSize(width: max(70, width + 30), height: 30)
    }

    func scrubber(_ scrubber: NSScrubber, didSelectItemAt index: Int) {
        ActivityLog.write("selected index \(index) status=\(status) picker=\(picker)")
        if picker == .sessions {
            guard index < sessionChoices.count else { return }
            let choice = sessionChoices[index]
            ActivityLog.write("switch to session \(choice.title)")
            extras.focus = choice.focus
            focusSession()
            picker = .none
            expand()
            return
        }
        guard index >= 0 && index < pickerOptions.count, !isBusy else { return }
        let option = pickerOptions[index]
        if option == Self.fastOption, var m = agentModels, let model = m.model {
            let on = !(m.fast ?? false)
            m.fast = on
            agentModels = m
            sendToTerminal(["/model \(model)[fast=\(on)]"])
            picker = .none
            expand()
            return
        }
        let command: String
        if picker == .model {
            command = "/model \(option)"
        } else {
            command = "/effort \(option)"
        }
        // Show it right away. Claude's transcript and Grok's config catch up later.
        if agent == .claude {
            if picker == .model {
                sessionInfo.model = claudeOptions.first(where: { $0.value == option })?.model ?? option
            } else {
                sessionInfo.effort = option
            }
        } else if var m = agentModels {
            var pick = chosen[agent] ?? (model: nil, effort: nil, base: m)
            if picker == .model { pick.model = option; m.model = option } else { pick.effort = option; m.effort = option }
            chosen[agent] = pick
            agentModels = m
        }
        sendToTerminal([command])
        picker = .none
        expand()
    }

    // MARK: - Keystrokes into the terminal

    /// Esc interrupts Claude. Grok ignores Esc mid-turn; Ctrl+C stops it.
    private var escTitle: String { agent == .grok && status == .thinking ? "stop" : "esc" }

    @objc private func pressEscape() {
        let grokStop = agent == .grok && status == .thinking
        let claudeStop = agent == .claude && status == .thinking
        // The bar stays up over any app: send the key to the session's window.
        let sent = withTerminalFrontmost {
            if grokStop { KeySender.tap(KeySender.cKey, flags: .maskControl) } else { KeySender.tap(KeySender.escape) }
        }
        if sent && claudeStop { onEscape?() }
    }

    /// Shift+Tab: Claude's own key for the next permission mode.
    @objc private func cycleMode() {
        ActivityLog.write("cycle mode from \(extras.mode ?? "-")")
        if withTerminalFrontmost({ KeySender.tap(KeySender.tabKey, flags: .maskShift) }) { onCycleMode?() }
    }

    @objc private func compact() {
        guard !isBusy else { return }
        sendToTerminal(["/compact"])
    }

    static let fastOption = "fast"
    static let needsYouColor = NSColor(srgbRed: 0.72, green: 0.20, blue: 0.17, alpha: 1)

    /// What VoiceOver reads for the icon, the status and the ring.
    private func updateAccessibility() {
        let what = "\(agent.displayName), \(statusText)" + (extras.detail.map { ", \($0)" } ?? "")
        expandedGlyph?.setAccessibilityLabel(what + ". Go to session")
        statusLabel?.setAccessibilityLabel(what + ". Go to session")
        trayGlyph?.setAccessibilityLabel(what)
        if let u = usage {
            var parts: [String] = []
            if let f = u.fiveHour { parts.append("\(Int(f.currentPercent))% of 5 hour limit") }
            if let w = u.sevenDay { parts.append("\(Int(w.currentPercent))% of weekly limit") }
            usageButton?.setAccessibilityLabel("Plan usage: " + parts.joined(separator: ", "))
        }
        escButton?.setAccessibilityLabel(escTitle == "stop" ? "Stop Grok" : "Escape")
    }

    static func shortStatus(_ s: Status) -> String {
        switch s {
        case .thinking: return "working"
        case .permission, .attention: return "needs you"
        case .done: return "done"
        case .ready: return "idle"
        }
    }

    /// Tap the mark, status or session name: go to that session, its app
    /// and (in Terminal) its tab, from whatever app you're in.
    private func addFocusTap(_ view: NSView) {
        let tap = NSClickGestureRecognizer(target: self, action: #selector(focusSession))
        tap.allowedTouchTypes = .direct
        view.addGestureRecognizer(tap)
    }

    @objc private func focusSession() {
        ActivityLog.write("focus session \(String(describing: extras.focus))")
        switch extras.focus {
        case .t3:
            Self.bringForward(AgentKind.t3BundleID)
        case .session(let host, let tty):
            let bundle = host ?? AgentKind.terminalBundleID
            if bundle == AgentKind.terminalBundleID, let tty {
                // Terminal picks the tab and comes forward itself.
                DispatchQueue.global(qos: .userInitiated).async {
                    if !TerminalForeground.select(tty: tty, bringForward: true) {
                        DispatchQueue.main.async { Self.bringForward(bundle) }
                    }
                }
            } else {
                Self.bringForward(bundle)
            }
        case nil:
            if let hostApp { Self.bringForward(hostApp) }
        }
    }

    /// Opening the app (like a Dock click) brings it forward even while we're
    /// in the background, where activate() alone may be ignored.
    static func bringForward(_ bundle: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        let conf = NSWorkspace.OpenConfiguration()
        conf.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: conf)
    }

    /// Context this full and Claude is idle: offer /compact.
    static func canCompact(_ e: Extras) -> Bool { (e.contextPercent ?? 0) >= 70 }

    static func modeTitle(_ mode: String?) -> String {
        switch mode {
        case "acceptEdits": return "auto-edit"
        case "plan": return "plan"
        case "bypassPermissions": return "bypass"
        case "auto": return "auto"
        default: return "ask"
        }
    }

    /// Sessions working or waiting in the background: a badge on the icon.
    func setBackground(count: Int, needsYou: Bool) {
        guard count != backgroundCount || needsYou != backgroundNeedsYou else { return }
        backgroundCount = count
        backgroundNeedsYou = needsYou
        trayGlyph?.setBadge(count, alert: needsYou)
    }

    @objc private func allowOnce() { answer("Allow Once") { KeySender.type("1") } }
    @objc private func alwaysAllow() { answer("Always Allow") { KeySender.type("2") } }
    @objc private func reject() { answer("Reject") { KeySender.tap(KeySender.escape) } }

    private func answer(_ name: String, _ send: @escaping () -> Void) {
        ActivityLog.write("answer: \(name) status=\(status)")
        // Only answer a prompt that's actually waiting; otherwise the key
        // would land in Claude's message box as a stray "1" or "2".
        guard status == .permission else {
            ActivityLog.write("STOP: no permission prompt is waiting")
            collapse()
            return
        }
        if withTerminalFrontmost(send) { setStatus(.thinking) }
    }

    /// Types each command and presses Return, one after another.
    private func sendToTerminal(_ commands: [String]) {
        _ = withTerminalFrontmost {
            for (i, command) in commands.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 * Double(i)) {
                    KeySender.typeCommand(command)
                }
            }
        }
    }

    /// Keystrokes go to the frontmost app, so make sure the app Claude runs in
    /// (Terminal, Cursor, VS Code…) is in front first — never type elsewhere.
    @discardableResult
    private func withTerminalFrontmost(_ send: @escaping () -> Void) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        ActivityLog.write("send: trusted=\(KeySender.isTrusted) front=\(front) claudeRunsIn=\(hostApp ?? "unknown")")
        // Without Accessibility permission macOS silently drops our keystrokes:
        // say so on the bar and open the right Settings page instead.
        guard KeySender.isTrusted else {
            ActivityLog.write("STOP: no Accessibility permission")
            KeySender.ensureTrusted()
            KeySender.openAccessibilitySettings()
            statusLabel?.stringValue = "Allow Roost in Accessibility"
            Haptics.nudge(times: 3)
            return false
        }
        // Prefer the app this Claude session reported; else any known terminal.
        let candidates = (hostApp.map { [$0] } ?? []) + config.terminalBundleIDs
        guard let targetID = candidates.first(where: {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }), let target = NSRunningApplication.runningApplications(withBundleIdentifier: targetID).first else {
            ActivityLog.write("STOP: no app running Claude found")
            statusLabel?.stringValue = "Can't find Claude's window"
            return false
        }
        // Terminal: bring this session's own tab forward first, so the keys
        // don't land in whatever tab is selected.
        if targetID == AgentKind.terminalBundleID, let tty = extras.tty {
            let found = TerminalForeground.select(tty: tty)
            ActivityLog.write("select tab \(tty): \(found)")
        }
        if front == targetID {
            ActivityLog.write("typing into \(target.localizedName ?? targetID) (already in front)")
            send()
            return true
        }
        ActivityLog.write("switching to \(target.localizedName ?? targetID) first")
        target.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let nowFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            if nowFront == targetID {
                ActivityLog.write("typing into \(target.localizedName ?? targetID)")
                send()
            } else {
                ActivityLog.write("STOP: could not bring \(targetID) to front (front is \(nowFront))")
            }
        }
        return true
    }
}

/// One picker option, drawn like a Touch Bar button; the current choice is
/// filled in Claude orange.
final class OptionItemView: NSScrubberItemView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.alignment = .center
        label.font = .systemFont(ofSize: 15)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(title: String, isCurrent: Bool, agent: AgentKind = .claude, alert: Bool = false) {
        label.stringValue = title
        label.textColor = isCurrent ? agent.textOnColor : .white
        label.font = .systemFont(ofSize: 15, weight: isCurrent || alert ? .semibold : .regular)
        layer?.backgroundColor = (isCurrent
            ? agent.color
            : alert ? TouchBarController.needsYouColor : NSColor(white: 0.24, alpha: 1)).cgColor
        setAccessibilityLabel(title + (isCurrent ? ", current" : ""))
    }
}

/// Small activity log at ~/.roost/activity.log for troubleshooting taps.
enum ActivityLog {
    static let stamp = ISO8601DateFormatter()

    static func write(_ line: String) {
        let url = Config.directory.appendingPathComponent("activity.log")
        let stamp = Self.stamp.string(from: Date())
        let text = "\(stamp) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            handle.closeFile()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// Force Touch trackpad feedback. macOS only plays it while a finger is
/// resting on the trackpad.
enum Haptics {
    static func nudge(times: Int) {
        for i in 0..<times {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18 * Double(i)) {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            }
        }
    }
}

private extension NSTouchBarItem.Identifier {
    static let tray = Self("com.frasirfan.roost.tray")
    static let escKey = Self("com.frasirfan.roost.esc")
    static let glyph = Self("com.frasirfan.roost.glyph")
    static let status = Self("com.frasirfan.roost.status")
    static let modelButton = Self("com.frasirfan.roost.model")
    static let effortButton = Self("com.frasirfan.roost.effort")
    static let usageButton = Self("com.frasirfan.roost.usage")
    static let detail = Self("com.frasirfan.roost.detail")
    static let modeButton = Self("com.frasirfan.roost.mode")
    static let compactButton = Self("com.frasirfan.roost.compact")
    static let sessionsButton = Self("com.frasirfan.roost.sessions")
    static let doneWave = Self("com.frasirfan.roost.done")
    static let usagePanel = Self("com.frasirfan.roost.usage.panel")
    static let allowOnce = Self("com.frasirfan.roost.permission.allow-once")
    static let alwaysAllow = Self("com.frasirfan.roost.permission.always-allow")
    static let reject = Self("com.frasirfan.roost.permission.reject")
    static let back = Self("com.frasirfan.roost.picker.back")
    static let pickerTitle = Self("com.frasirfan.roost.picker.title")
    static let scrubber = Self("com.frasirfan.roost.picker.scrubber")
}

private extension NSUserInterfaceItemIdentifier {
    static let option = Self("com.frasirfan.roost.picker.option")
}
