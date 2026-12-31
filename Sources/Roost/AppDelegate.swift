import AppKit

/// Wires hook events to the Touch Bar:
///  - while an agent is in front, its mark sits in the Control Strip; the
///    rest of the Touch Bar stays exactly as macOS has it
///  - tapping it shows the status: Thinking… / Needs permission / Done ✓
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let sessionInfo = SessionInfo()
    private lazy var touchBarController = TouchBarController(sessionInfo: sessionInfo)
    private var socketServer: HookSocketServer?
    private var statusItem: NSStatusItem?
    /// The menu bar icon: flaps while any agent works.
    private var bird: MenuBarBird?
    private var watchingItem: NSMenuItem?

    /// One Claude Code or Grok session, from its hooks.
    private struct LiveSession: Codable {
        var agent: AgentKind = .claude
        var host: String?
        /// The terminal it runs in ("/dev/ttys003"), to match the tab in front.
        var tty: String?
        /// Claude's process, to notice when it dies without a SessionEnd.
        var pid: Int32?
        var status: TouchBarController.Status = .ready
        var tool: String?
        var updated = Date()
        /// When the current piece of work began, and how long the last one
        /// took. Kept here so switching tabs doesn't restart the timer.
        var workStart: Date?
        var lastDuration: TimeInterval?
        /// Shown instead of the plain status: "Compacting…", "Stopped", …
        var note: String?
        /// What it's doing right now: "$ npm test", "Edit · main.swift".
        var activity: String?
        /// Claude's permission mode: default, acceptEdits, plan, bypassPermissions.
        var mode: String?
        /// Short name to recognise the session by: its project folder.
        var project: String?
        var subagents = 0
        /// Claude's todo list: done / total, and the task in progress.
        var todosDone = 0
        var todosTotal = 0
        var currentTodo: String?
        // From the status line.
        var cost: Double?
        var contextPercent: Double?
        var linesAdded: Int?
        var linesRemoved: Int?
        /// Cursor's own agent chat (Grok Build on this Mac), not a terminal agent.
        /// Optional, so sessions.json from older builds still loads.
        var chat: Bool?
        var isChat: Bool { chat == true }
        /// Claude's transcript: tells us a turn ended when no hook does (Esc).
        var transcript: String?
    }
    private var sessions: [String: LiveSession] = [:] {
        didSet { scheduleSave() }
    }
    private var saveScheduled = false
    private static var sessionsURL: URL { Config.directory.appendingPathComponent("sessions.json") }

    /// Kept on disk, so a restart (an update, a crash) doesn't forget the
    /// sessions running in other tabs. Written at most once a second.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            if let data = try? JSONEncoder().encode(self.sessions) {
                try? data.write(to: Self.sessionsURL, options: .atomic)
            }
        }
    }

    private func loadSessions() {
        guard let data = try? Data(contentsOf: Self.sessionsURL),
              let saved = try? JSONDecoder().decode([String: LiveSession].self, from: data) else { return }
        // Nothing from before the Mac started can still be running: without
        // this, a turn cut off by a restart kept the bird flapping for hours.
        let boot = Self.bootTime
        sessions = saved.filter { _, s in boot.map { s.updated >= $0 } ?? true }
        for (id, s) in saved where sessions[id] == nil {
            ActivityLog.write("dropped \(s.project ?? id): from before the Mac restarted")
        }
        dropDeadSessions()
        pruneStaleSessions()
    }
    private var t3Project: String?
    private var frontBundleID: String?
    private var t3Focused: AgentKind = .claude
    private var t3Asking: AgentKind?
    private var t3Working: AgentKind?
    private var t3WorkingSince: Date?
    private var t3Title: String?
    private var t3Subagents = 0
    private var t3UsageSeen: [AgentKind: PlanUsage] = [:]
    /// The session that just started: shown until you switch apps.
    private var preferredSession: String?
    /// What Terminal's selected tab runs, when Terminal is front.
    private var terminalTab: TerminalForeground.Process_?
    private var terminalCommand: String? { terminalTab?.name }
    /// Grok's turn state for the `agent` process in that tab, from its log,
    /// and the Grok session id that process runs.
    private var grokState: GrokLog.State?
    private var grokSessionID: String?
    private var grokTokens: String?
    private var grokModels: AgentModels?
    private var grokUsageCheckedAt: Date?
    private var shown: Presentation?
    private var t3RefreshInFlight = false
    private var terminalProbeInFlight = false
    /// A change came in while a read was running: read again after it.
    private var terminalProbeAgain = false
    private var lastTerminalProbe = Date.distantPast
    private var terminalWatcher: TerminalWatcher?
    private let updates = UpdateChecker()
    /// Terminal just came to the front and its tab isn't read yet: keep what
    /// the bar shows instead of guessing (that guess was the Claude flash).
    private var terminalProbePending = false
    /// A hide waits a moment, so passing through another app doesn't blink.
    private var pendingHide: DispatchWorkItem?

    private struct Presentation: Equatable {
        var agent: AgentKind
        var status: TouchBarController.Status
        var host: String?
        var tool: String?
        var workStart: Date? = nil
        var lastDuration: TimeInterval? = nil
        /// Model and effort for agents other than Claude.
        var models: AgentModels? = nil
        var extras = TouchBarController.Extras()
        /// The session shown, so a background one can be told apart.
        var sessionKey: String? = nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.carryOverFromClaudeTouchbar()
        setUpMenuBarItem()
        updates.start()
        KeySender.ensureTrusted()  // Allow/Reject buttons press keys in your terminal
        // Record whether we can type, so it's easy to check from the terminal.
        // Written only when it changes (or when the last write failed).
        var recorded: String?
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            let state = KeySender.isTrusted ? "trusted\n" : "NOT trusted\n"
            if state != recorded,
               (try? state.write(to: Config.directory.appendingPathComponent("accessibility.txt"),
                                 atomically: true, encoding: .utf8)) != nil {
                recorded = state
            }
            self?.watchEscapeKeyIfTrusted()
        }.fire()
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontAppChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshT3()
            self?.dropDeadSessions()
        }
        // Terminal tells us about tab switches as they happen; the timer is
        // only a slow safety net (and for Grok's log when it sends no hooks).
        terminalWatcher = TerminalWatcher { [weak self] in self?.probeTerminal() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.terminalWatcher?.isAttached != true { self.terminalWatcher?.attach() }
            let interval: TimeInterval = self.terminalWatcher?.isAttached == true ? 4 : 1
            if Date().timeIntervalSince(self.lastTerminalProbe) >= interval { self.probeTerminal() }
        }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.pruneStaleSessions()
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkEndedClaudeTurns()
        }
        touchBarController.onCycleMode = { [weak self] in self?.cycledMode() }
        touchBarController.onEscape = { [weak self] in self?.pressedEscape() }
        refreshT3()
        loadSessions()
        pruneStaleSessions()
        reevaluate()
        touchBarController.refreshClaudeModels(pid: sessions.values.first { $0.agent == .claude && $0.pid != nil }?.pid)
        let server = HookSocketServer(path: Config.socketPath) { [weak self] data in
            DispatchQueue.main.async { self?.handleHookPayload(data) }
        }
        do {
            try server.start()
            socketServer = server
        } catch {
            NSLog("Roost: could not open hook socket — \(error.localizedDescription)")
        }
    }

    // MARK: - Hook events

    private func handleHookPayload(_ data: Data) {
        guard let event = try? JSONDecoder().decode(HookEvent.self, from: data) else { return }
        let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        // From our status line script: plan usage, and this session's cost,
        // context and changed lines. Not a session event.
        // (Claude Touchbar's name for both, from before the rename, still counts.)
        if event.hookEventName == "RoostStatusLine" || event.hookEventName == "ClaudeTouchbarStatusLine" {
            if let usage = PlanUsage(statusLinePayload: data) {
                touchBarController.noteUsage(usage, for: .claude)
            }
            if let status = raw["status"] as? [String: Any] { noteStatusLine(status) }
            return
        }

        // Test hook only: never counts as a session.
        if event.hookEventName == "RoostDebug" || event.hookEventName == "ClaudeTouchbarDebug" {
            // "front:<bundle id>" pretends that app came to the front.
            if event.message == "dump" {
                let lines = sessions.map { k, s in
                    "\(k) agent=\(s.agent.displayName) host=\(s.host ?? "-") tty=\(s.tty ?? "-") pid=\(s.pid.map(String.init) ?? "-") project=\(s.project ?? "-") status=\(s.status) updated=\(Int(-s.updated.timeIntervalSinceNow))s"
                }
                try? lines.joined(separator: "\n").write(to: Config.directory.appendingPathComponent("sessions.txt"), atomically: true, encoding: .utf8)
                return
            }
            // "escape" counts as a tap on the bar's Esc, without sending the key.
            if event.message == "escape" {
                pressedEscape()
                return
            }
            // "update:v9.9" pretends that release is the latest.
            if let msg = event.message, msg.hasPrefix("update:") {
                updates.found(String(msg.dropFirst(7)))
                return
            }
            if let msg = event.message, msg.hasPrefix("front:") {
                frontBundleID = String(msg.dropFirst(6))
                terminalProbePending = false
                if frontBundleID != AgentKind.terminalBundleID { terminalTab = nil }
                reevaluate()
                return
            }
            touchBarController.debugOpenPicker(event.message ?? "model")
            return
        }

        // Without a session id we can't tell whose event it is. (Guessing the
        // newest session is how Grok's Stop used to mark Claude done.)
        guard let id = event.sessionId else { return }
        // Cursor's agent chat runs the hooks in ~/.claude/settings.json too, under
        // its own event names, and always says which Cursor sent them.
        if raw["cursor_version"] != nil {
            handleCursorChat(event, raw: raw, id: id)
            return
        }
        if event.hookEventName == "SessionEnd" {
            sessions.removeValue(forKey: id)
            if !sessions.values.contains(where: { $0.agent == .claude }) { sessionInfo.stop() }
            reevaluate()
            return
        }

        // Only real agent events make a session; anything else (tests, other
        // tools sharing the socket) would show up as a phantom one.
        guard Self.sessionEvents.contains(event.hookEventName) else { return }
        let agent: AgentKind = event.isGrok ? .grok : .claude
        var s = sessions[id] ?? LiveSession(agent: agent)
        let before = s.status
        if let host = event.touchbarHost { s.host = host }
        if let tty = event.touchbarTTY { s.tty = tty }
        if agent == .claude, let pid = event.touchbarPID, pid != s.pid {
            // A shell in between is gone as soon as the hook ends: not Claude.
            s.pid = Self.isShell(pid) ? nil : pid
        }
        if let cwd = event.cwd, !cwd.isEmpty { s.project = Self.projectName(cwd) }
        if let mode = raw["permission_mode"] as? String ?? raw["permissionMode"] as? String { s.mode = mode }
        // The transcript gives Claude's model and effort. Grok's is another format.
        if agent == .claude, let transcript = event.transcriptPath {
            sessionInfo.watch(transcriptPath: transcript)
            s.transcript = transcript
        }

        func startWork() {
            if s.workStart == nil || (s.status != .thinking && s.status != .permission && s.status != .attention) {
                s.workStart = Date()
                s.lastDuration = nil
            }
            s.status = .thinking
        }
        func finish(_ note: String?) {
            s.status = .done
            s.tool = nil
            s.activity = nil
            s.subagents = 0
            s.note = note
            if let start = s.workStart { s.lastDuration = Date().timeIntervalSince(start) }
            s.workStart = nil
        }

        switch event.hookEventName {
        case "SessionStart":
            s.status = .ready
            s.note = nil
            if agent == .claude { touchBarController.refreshClaudeModels(pid: s.pid) }
        case "UserPromptSubmit":
            startWork()
            s.note = nil
            s.activity = nil
        case "PreToolUse":
            startWork()
            s.note = nil
            let input = raw["tool_input"] as? [String: Any] ?? raw["toolInput"] as? [String: Any] ?? [:]
            s.activity = Self.activity(tool: event.toolName, input: input)
            if event.toolName == "TodoWrite", let todos = input["todos"] as? [[String: Any]] {
                s.todosTotal = todos.count
                s.todosDone = todos.filter { $0["status"] as? String == "completed" }.count
                let current = todos.first { $0["status"] as? String == "in_progress" }
                s.currentTodo = (current?["activeForm"] as? String) ?? (current?["content"] as? String)
            }
        case "PostToolUse":
            startWork()
        case "PreCompact":
            startWork()
            s.note = "Compacting…"
        case "PostCompact":
            s.note = nil
        case "PermissionRequest", "Notification":
            if event.isPermissionRequest {
                // Claude's prompt takes Allow/Reject keys from the bar; Grok's
                // has its own keys, so it only blinks.
                s.status = agent == .claude ? .permission : .attention
                s.tool = event.toolName ?? s.tool
            }
        case "Stop":
            finish(nil)
        case "StopFailure":
            finish("Failed · " + Self.words(event.errorType ?? "error"))
        case "StopCancelled":
            finish(event.reason == "permission_rejected" ? "Rejected" : "Stopped")
        case "SubagentStart":
            if agent == .claude { s.subagents += 1 }
        case "SubagentStop":
            if agent == .claude { s.subagents = max(0, s.subagents - 1) }
        default:
            break
        }
        s.updated = Date()
        sessions[id] = s
        // A new session takes the bar, whatever app is in front, until you
        // switch apps yourself.
        let source = raw["source"] as? String ?? "startup"
        let opens = event.hookEventName == "SessionStart" && (source == "startup" || source == "resume")
        if opens { preferredSession = id }

        // A session you're not looking at finished or needs you: a nudge, and
        // the badge on the icon says how many.
        if id != shown?.sessionKey, s.status != before,
           before == .thinking, s.status == .done || s.status == .permission || s.status == .attention {
            ActivityLog.write("background \(agent.displayName) \(s.status)")
            Haptics.nudge(times: s.status == .done ? 1 : 2)
        }
        reevaluate()
        if event.hookEventName == "Stop", before != .done, before != .ready, s.status == .done { celebrate(s) }
        if opens && Prefs.get(.openOnSessionStart) { touchBarController.openForNewSession() }
    }

    /// Transcript times already looked at, so a quiet file isn't read again.
    private var checkedTranscripts: [String: Date] = [:]

    /// A tap on the bar's Esc while a Claude session works. `guessed` once we
    /// took it as a cancel; `workStart` is kept in case that was wrong.
    private struct EscapeTap {
        var at: Date
        var guessed = false
        var workStart: Date?
    }
    private var escapeTaps: [String: EscapeTap] = [:]

    /// The bar's Esc went to the Claude session it shows, while it worked.
    private func pressedEscape() {
        guard let key = shown?.sessionKey, let s = sessions[key],
              s.agent == .claude, !s.isChat, s.status == .thinking else { return }
        noteEscape(for: key, from: "bar")
    }

    private func noteEscape(for key: String, from source: String) {
        guard escapeTaps[key]?.guessed != true else { return }
        escapeTaps[key] = EscapeTap(at: Date())
        ActivityLog.write("esc (\(source)) in \(sessions[key]?.project ?? key)")
        // A second is enough for Claude Code to write a cancel down, or a hook
        // to say it's still at it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.checkEscapeTaps(now: Date())
        }
    }

    private var escapeMonitor: Any?

    /// The keyboard's own Esc. macOS shows key presses in other apps only to an
    /// app with Accessibility permission. Only Esc is looked at, and only to
    /// notice a cancelled turn; no other key is read or kept.
    private func watchEscapeKeyIfTrusted() {
        guard escapeMonitor == nil, KeySender.isTrusted else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return }
            self?.keyboardEscape()
        }
        ActivityLog.write("esc key watcher: \(escapeMonitor == nil ? "FAILED" : "on")")
    }

    /// Esc pressed in another app: if it went to a working Claude session's
    /// terminal, it may have cancelled the turn.
    private func keyboardEscape() {
        guard let app = NSWorkspace.shared.frontmostApplication, let host = app.bundleIdentifier else { return }
        let working = sessions.filter {
            $0.value.agent == .claude && !$0.value.isChat && $0.value.status == .thinking && $0.value.host == host
        }
        guard !working.isEmpty else { return }
        // Which one got it: in Terminal the tab in front, elsewhere the only
        // one working there. With several, the cancel marker still tells.
        let key: String?
        if host == AgentKind.terminalBundleID, let tty = terminalTab?.tty {
            key = working.first { $0.value.tty == tty }?.key
        } else {
            key = working.count == 1 ? working.first?.key : nil
        }
        guard let key else {
            ActivityLog.write("esc (keyboard) ignored: \(working.count) working in \(host), front tab \(terminalTab?.tty ?? "-")")
            return
        }
        guard FocusedTerminal.hasFocus(in: app) else {
            ActivityLog.write("esc (keyboard) ignored: focus isn't in a terminal")
            return
        }
        noteEscape(for: key, from: "keyboard")
    }

    private func endTurn(_ t: inout LiveSession, note: String?, now: Date) {
        t.status = .done
        t.tool = nil
        t.activity = nil
        t.subagents = 0
        t.note = note
        if let start = t.workStart { t.lastDuration = now.timeIntervalSince(start) }
        t.workStart = nil
    }

    /// Claude Code runs no hook when you cancel a turn with Esc, or when a
    /// /compact ends, so the bar would say Thinking or Compacting… until the
    /// next prompt. For a Claude session that's working, look at what its
    /// transcript got after the last hook, once the file has been quiet a moment.
    private func checkEndedClaudeTurns() {
        let now = Date()
        for (id, s) in sessions where s.agent == .claude && !s.isChat && (s.status == .thinking || s.status == .permission) {
            guard let path = s.transcript,
                  let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  mtime > s.updated, now.timeIntervalSince(mtime) >= 0.25,
                  checkedTranscripts[id] != mtime else { continue }
            checkedTranscripts[id] = mtime
            guard let end = TranscriptTail.turnEnd(path: path, after: s.updated, compacting: s.note == "Compacting…"),
                  var t = sessions[id] else { continue }
            switch end {
            case .working: continue
            case .interrupted: endTurn(&t, note: "Stopped", now: now)
            case .compacted(manual: true), .compactEnded: endTurn(&t, note: nil, now: now)
            case .compacted(manual: false):
                guard t.note == "Compacting…" else { continue }
                t.note = nil      // compacted mid-turn: Claude carries on
            }
            ActivityLog.write("transcript: \(end) in \(t.project ?? id)")
            sessions[id] = t
            reevaluate()
        }
        checkedTranscripts = checkedTranscripts.filter { sessions[$0.key] != nil }
        checkEscapeTaps(now: now)
    }

    /// Esc before Claude writes anything leaves no trace at all: Claude Code
    /// puts your prompt back in the box and writes nothing. So when an Esc
    /// went to a working session and nothing happened in the next second, it
    /// stopped. If Claude then writes after all, the Esc went somewhere else:
    /// back to Thinking.
    private func checkEscapeTaps(now: Date) {
        for (id, tap) in escapeTaps {
            guard var s = sessions[id], let path = s.transcript,
                  // A hook after the tap says what happened: trust it.
                  s.updated < tap.at, now.timeIntervalSince(tap.at) < 600 else {
                escapeTaps[id] = nil
                continue
            }
            if !tap.guessed {
                // Ended some other way already (the transcript check above).
                guard s.status == .thinking else { escapeTaps[id] = nil; continue }
                guard now.timeIntervalSince(tap.at) >= 0.9 else { continue }
                let end = TranscriptTail.turnEnd(path: path, after: tap.at, compacting: false)
                if end == .working { escapeTaps[id] = nil; continue }
                guard end == nil else { continue }
                escapeTaps[id] = EscapeTap(at: tap.at, guessed: true, workStart: s.workStart)
                endTurn(&s, note: "Stopped", now: now)
                ActivityLog.write("esc: nothing since, stopped in \(s.project ?? id)")
            } else {
                guard s.status == .done,
                      TranscriptTail.turnEnd(path: path, after: tap.at, compacting: false) == .working else { continue }
                s.status = .thinking
                s.note = nil
                s.workStart = tap.workStart
                escapeTaps[id] = nil
                ActivityLog.write("esc: Claude went on, working again in \(s.project ?? id)")
            }
            sessions[id] = s
            reevaluate()
        }
    }

    /// Cursor's agent chat (Grok Build on this Mac). Cursor runs our Claude hooks
    /// as its own sessionStart, beforeSubmitPrompt, preToolUse, postToolUse,
    /// preCompact, stop and sessionEnd, with the model in each event. It has no
    /// permission hooks, and no keys the bar could press, so the bar only shows
    /// its state: Grok for Grok models, Cursor for the rest.
    private func handleCursorChat(_ event: HookEvent, raw: [String: Any], id: String) {
        let name = event.hookEventName
        if name == "sessionEnd" {
            if sessions.removeValue(forKey: id) != nil { reevaluate() }
            return
        }
        guard Self.chatEvents.contains(name) else { return }
        // Only a prompt you sent starts one: Cursor's own background runs end
        // sessions too, and would otherwise show up as phantom chats.
        guard sessions[id] != nil || name == "beforeSubmitPrompt" else { return }
        let model = (raw["model_id"] as? String) ?? (raw["model"] as? String) ?? ""
        let agent: AgentKind = model.lowercased().contains("grok") ? .grok : .cursor
        var s = sessions[id] ?? LiveSession(agent: agent)
        let before = s.status
        s.agent = agent                // you can switch models between messages
        s.chat = true
        s.host = event.touchbarHost ?? s.host ?? AgentKind.cursorBundleID
        if let root = (raw["workspace_roots"] as? [String])?.first ?? event.cwd, !root.isEmpty {
            s.project = Self.projectName(root)
        }
        func startWork() {
            if s.workStart == nil || s.status != .thinking {
                s.workStart = Date()
                s.lastDuration = nil
            }
            s.status = .thinking
        }
        switch name {
        case "sessionStart":
            if s.status != .thinking { s.status = .ready }
        case "beforeSubmitPrompt":
            startWork()
            s.note = nil
            s.activity = nil
        case "preToolUse":
            startWork()
            s.note = nil
            s.activity = Self.chatActivity(tool: raw["tool_name"] as? String, input: raw["tool_input"] as? [String: Any] ?? [:])
        case "postToolUse":
            startWork()
        case "preCompact":
            startWork()
            s.note = "Compacting…"
        case "stop":
            let result = raw["status"] as? String
            s.status = .done
            s.tool = nil
            s.activity = nil
            s.note = result == "aborted" ? "Stopped" : result == "error" ? "Failed" : nil
            if let start = s.workStart { s.lastDuration = Date().timeIntervalSince(start) }
            s.workStart = nil
        default:
            break
        }
        s.updated = Date()
        sessions[id] = s
        if id != shown?.sessionKey, before == .thinking, s.status == .done {
            ActivityLog.write("background \(agent.displayName) chat done")
            Haptics.nudge(times: 1)
        }
        reevaluate()
        if before == .thinking, s.status == .done, s.note == nil { celebrate(s) }
    }

    /// The water on the Touch Bar, for a chat that ran to its end (not one
    /// that was stopped or failed), in front or in the background.
    private func celebrate(_ s: LiveSession) {
        guard Prefs.get(.doneAnimation) else { return }
        touchBarController.celebrateDone(agent: s.agent, detail: Self.join([
            s.project.map { Self.clip($0, 24) }, s.lastDuration.map(TouchBarController.format),
        ]))
    }

    private static let chatEvents: Set<String> = [
        "sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse", "preCompact", "stop",
    ]

    /// What Cursor's agent is doing, from its tool names (Shell, Read, Write…).
    private static func chatActivity(tool: String?, input: [String: Any]) -> String? {
        guard let tool else { return nil }
        let path = ["file_path", "path", "target_file", "filePath"].lazy.compactMap { input[$0] as? String }.first
        let file = path.map { ($0 as NSString).lastPathComponent }
        switch tool {
        case "Shell", "Bash", "run_terminal_cmd":
            return (input["command"] as? String).map { "$ " + $0 } ?? "Shell"
        case "Write", "Edit", "MultiEdit", "edit_file", "search_replace":
            return file.map { "Edit · " + $0 } ?? "Editing"
        case "Read", "read_file":
            return file.map { "Read · " + $0 } ?? "Reading"
        case "Delete", "delete_file":
            return file.map { "Delete · " + $0 } ?? "Deleting"
        case "Grep", "Glob", "codebase_search", "grep_search", "file_search":
            return ((input["pattern"] as? String) ?? (input["query"] as? String)).map { "Search · " + $0 } ?? "Searching"
        default:
            return tool.hasPrefix("mcp__") ? TouchBarController.toolLabel(tool) : tool
        }
    }

    /// Cost, context and changed lines from Claude Code's status line input.
    private func noteStatusLine(_ status: [String: Any]) {
        guard let id = status["session_id"] as? String, var s = sessions[id] else { return }
        let cost = status["cost"] as? [String: Any]
        s.cost = (cost?["total_cost_usd"] as? NSNumber)?.doubleValue ?? s.cost
        s.linesAdded = (cost?["total_lines_added"] as? NSNumber)?.intValue ?? s.linesAdded
        s.linesRemoved = (cost?["total_lines_removed"] as? NSNumber)?.intValue ?? s.linesRemoved
        if let ctx = status["context_window"] as? [String: Any] {
            if let used = (ctx["used_percentage"] as? NSNumber)?.doubleValue {
                s.contextPercent = used
            } else if let size = (ctx["context_window_size"] as? NSNumber)?.doubleValue, size > 0,
                      let current = ctx["current_usage"] as? [String: Any] {
                let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                    .compactMap { (current[$0] as? NSNumber)?.doubleValue }.reduce(0, +)
                s.contextPercent = tokens / size * 100
            }
        }
        sessions[id] = s
        reevaluate()
    }

    /// "$ npm test", "Edit · AppDelegate.swift", "github · create_issue".
    private static func activity(tool: String?, input: [String: Any]) -> String? {
        guard let tool else { return nil }
        func file(_ key: String) -> String? {
            (input[key] as? String).map { ($0 as NSString).lastPathComponent }
        }
        switch tool {
        case "Bash":
            let cmd = (input["description"] as? String) ?? (input["command"] as? String).map { "$ " + $0 }
            return cmd
        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            return file("file_path").map { "Edit · " + $0 } ?? "Editing"
        case "Read":
            return file("file_path").map { "Read · " + $0 } ?? "Reading"
        case "Grep", "Glob":
            return (input["pattern"] as? String).map { "Search · " + $0 } ?? "Searching"
        case "WebFetch":
            return (input["url"] as? String).flatMap { URL(string: $0)?.host }.map { "Web · " + $0 } ?? "Web"
        case "WebSearch":
            return (input["query"] as? String).map { "Web · " + $0 } ?? "Web"
        case "Task", "Agent":
            return (input["description"] as? String).map { "Agent · " + $0 } ?? "Agent"
        case "TodoWrite":
            return nil
        default:
            if tool.hasPrefix("mcp__") { return TouchBarController.toolLabel(tool) }
            return tool
        }
    }

    private static let sessionEvents: Set<String> = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PreCompact", "PostCompact",
        "PermissionRequest", "Notification", "Stop", "StopFailure", "StopCancelled",
        "SubagentStart", "SubagentStop",
    ]

    private static var projectNames: [String: String] = [:]

    /// The repository's folder name, not the folder the shell is in: a
    /// session in ~/app/Sources/Foo is still "app".
    private static func projectName(_ cwd: String) -> String {
        if let known = projectNames[cwd] { return known }
        let fm = FileManager.default
        var dir = cwd
        var name = (cwd as NSString).lastPathComponent
        while dir != "/" && !dir.isEmpty {
            if fm.fileExists(atPath: dir + "/.git") {
                name = (dir as NSString).lastPathComponent
                break
            }
            dir = (dir as NSString).deletingLastPathComponent
        }
        projectNames[cwd] = name
        return name
    }

    /// "rate_limit" → "rate limit".
    private static func words(_ id: String) -> String { id.replacingOccurrences(of: "_", with: " ") }

    /// Claude cycles modes with Shift+Tab: default → acceptEdits → plan → back
    /// (bypassPermissions joins the cycle when it was allowed at start). Show
    /// the next mode right away; the next hook confirms it.
    private func cycledMode() {
        guard let key = shown?.sessionKey, var s = sessions[key], s.agent == .claude else { return }
        let order = ["default", "acceptEdits", "plan"]
        let now = s.mode ?? "default"
        s.mode = order[((order.firstIndex(of: now) ?? -1) + 1) % order.count]
        sessions[key] = s
        reevaluate()
    }

    /// When the Mac last started.
    private static var bootTime: Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0, tv.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1e6)
    }

    private static func isShell(_ pid: Int32) -> Bool {
        var name = [CChar](repeating: 0, count: 64)
        guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return false }
        return shells.contains(String(cString: name))
    }

    /// Claude killed or crashed (or its terminal closed) sends no SessionEnd:
    /// drop its sessions as soon as the process is gone.
    private func dropDeadSessions() {
        let dead = sessions.filter { _, s in
            guard let pid = s.pid else { return false }
            return kill(pid, 0) != 0 && errno == ESRCH
        }
        guard !dead.isEmpty else { return }
        for (id, s) in dead {
            sessions.removeValue(forKey: id)
            ActivityLog.write("dropped \(s.project ?? id): its process is gone")
        }
        if !sessions.values.contains(where: { $0.agent == .claude }) { sessionInfo.stop() }
        reevaluate()
    }

    /// Sessions whose process we don't know (Grok, Cursor's chat, an older
    /// relay) get dropped after a while instead.
    private func pruneStaleSessions() {
        // The relay caches each session's terminal by process id: drop the
        // ones whose process is gone (a later process may reuse the id).
        let ttyDir = Config.directory.appendingPathComponent("tty")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: ttyDir.path)) ?? [] {
            if let pid = Int32(name), kill(pid, 0) != 0, errno == ESRCH {
                try? FileManager.default.removeItem(at: ttyDir.appendingPathComponent(name))
            }
        }
        let now = Date()
        let before = sessions.count
        sessions = sessions.filter { _, s in
            now.timeIntervalSince(s.updated) < (s.status == .thinking ? 2 * 3600 : 8 * 3600)
        }
        if sessions.count != before { reevaluate() }
    }

    // MARK: - Front app, T3 and Terminal

    @objc private func frontAppChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        frontBundleID = app?.bundleIdentifier ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        preferredSession = nil
        if frontBundleID == AgentKind.terminalBundleID {
            terminalProbePending = true
            probeTerminal()
        } else {
            terminalProbePending = false
            terminalTab = nil
            grokState = nil
            grokSessionID = nil
        }
        reevaluate()
    }

    private func refreshT3() {
        guard !t3RefreshInFlight else { return }
        t3RefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = T3Bridge.snapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.t3RefreshInFlight = false
                let changed = snap.focused != self.t3Focused || snap.asking != self.t3Asking
                    || snap.working != self.t3Working || snap.title != self.t3Title
                    || snap.subagents != self.t3Subagents || snap.project != self.t3Project
                self.t3Focused = snap.focused
                self.t3Asking = snap.asking
                self.t3Working = snap.working
                self.t3WorkingSince = snap.workingSince
                self.t3Title = snap.title
                self.t3Project = snap.project
                self.t3Subagents = snap.subagents
                // Only T3's news: re-sending the same numbers would undo the
                // newer ones Claude's status line brought in meanwhile.
                for (agent, plan) in snap.usage where self.t3UsageSeen[agent] != plan {
                    self.t3UsageSeen[agent] = plan
                    self.touchBarController.noteUsage(plan, for: agent)
                }
                if changed || self.shown == nil { self.reevaluate() }
            }
        }
    }

    /// Reads what Terminal's selected tab runs (and, for Grok, its turn state).
    /// Tab and window switches inside Terminal don't change the front app, so
    /// this polls every second while Terminal is in front.
    private func probeTerminal() {
        guard frontBundleID == AgentKind.terminalBundleID else {
            terminalProbePending = false
            return
        }
        guard !terminalProbeInFlight else { terminalProbeAgain = true; return }
        terminalProbeInFlight = true
        lastTerminalProbe = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tab = TerminalForeground.command()
            let isGrok = tab?.name == "agent"
            let grok = isGrok ? tab.map { GrokLog.state(pid: $0.pid) } : nil
            let sid = isGrok ? tab.flatMap { GrokLog.sessionID(pid: $0.pid) } : nil
            let tokens = sid.flatMap { GrokLog.tokensLabel(session: $0) }
            let grokModels = isGrok ? AgentModels.grok() : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.terminalProbeInFlight = false
                if self.terminalProbeAgain {
                    self.terminalProbeAgain = false
                    DispatchQueue.main.async { self.probeTerminal() }
                }
                // Terminal went to the back while we were reading: drop it.
                guard self.frontBundleID == AgentKind.terminalBundleID else { return }
                let wasPending = self.terminalProbePending
                self.terminalProbePending = false
                let changed = tab != self.terminalTab || grok != self.grokState || sid != self.grokSessionID
                    || tokens != self.grokTokens || grokModels != self.grokModels
                self.terminalTab = tab
                self.grokState = grok
                self.grokSessionID = sid
                self.grokTokens = tokens
                self.grokModels = grokModels
                if isGrok { self.refreshGrokUsageIfDue() }
                if changed || wasPending { self.reevaluate() }
            }
        }
    }

    // MARK: - What the bar shows

    /// Needs-you wins, then whichever agent is in front. A session running
    /// in the background only shows as the badge on the icon.
    private func reevaluate() {
        if terminalProbePending && frontBundleID == AgentKind.terminalBundleID { return }
        let next = choosePresentation()
        bird?.isWorking = next?.status == .thinking || t3Working != nil
            || sessions.values.contains { $0.status == .thinking }
        writeStateLine(next)
        updateBackgroundBadge(shownKey: next?.sessionKey)
        touchBarController.setSessions(Prefs.get(.showSessionSwitcher) ? sessionChoices(shown: next) : [])
        if next != nil {
            pendingHide?.cancel()
            pendingHide = nil
        }
        if next == shown { return }
        if next == nil {
            guard pendingHide == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingHide = nil
                guard self.choosePresentation() == nil, self.shown != nil else { return }
                self.shown = nil
                ActivityLog.write("hide icon")
                self.watchingItem?.title = "Waiting for a focused agent"
                self.touchBarController.hideTrayIcon()
            }
            pendingHide = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            return
        }
        let changedWhat = next?.agent != shown?.agent || next?.status != shown?.status || next?.host != shown?.host
        shown = next
        if let next {
            if changedWhat {
                ActivityLog.write("show \(next.agent.displayName) \(next.status) host=\(next.host ?? "-")")
            }
            watchingItem?.title = "Showing \(next.agent.displayName)"
            touchBarController.present(agent: next.agent, status: next.status, host: next.host, tool: next.tool,
                                       workStart: next.workStart, lastDuration: next.lastDuration,
                                       models: next.models, extras: next.extras)
        }
    }

    private func choosePresentation() -> Presentation? {
        // Someone needs you, anywhere: Claude's prompt (answerable from the
        // bar), then Grok's, then T3 waiting on an answer or an approval.
        if let (id, s) = newest(where: { $0.agent == .claude && $0.status == .permission }) {
            return present(id, s)
        }
        if let (id, s) = newest(where: { $0.agent == .grok && $0.status == .attention }) {
            return present(id, s)
        }
        if let asking = t3Asking {
            return Presentation(agent: asking, status: .attention, host: AgentKind.t3BundleID, tool: nil)
        }
        if let key = preferredSession, let s = sessions[key] { return present(key, s) }
        guard let front = frontBundleID else { return fallback() }

        if front == AgentKind.terminalBundleID {
            guard let tab = terminalTab else { return fallback() }
            // A tab at a plain shell prompt runs no agent of its own.
            if Self.shells.contains(tab.name) { return fallback() }
            if tab.name == "agent" { return presentGrokTab() }
            // Claude in this tab: the session whose hooks came from its tty.
            if let (id, s) = newest(where: { $0.agent == .claude && $0.tty == tab.tty }) {
                return present(id, s)
            }
            // Hooks from an older relay carry no tty: fall back to the app.
            if tab.name == "claude", let (id, s) = newest(where: { $0.agent == .claude && $0.tty == nil && $0.host == front }) {
                return present(id, s)
            }
            // Claude runs here but hasn't sent a hook since we started.
            if tab.name == "claude" {
                return Presentation(agent: .claude, status: .ready, host: front, tool: nil)
            }
            return fallback()
        }
        if front == AgentKind.t3BundleID {
            // T3's turn table is the record of a live turn; the stream-json
            // Claude it launches can report Stop mid-turn.
            let working = t3Working == t3Focused
            var extras = TouchBarController.Extras()
            // The project and the first words of the thread title: enough to
            // know which one it is, without the whole title.
            let named = Prefs.get(.showSessionName)
            extras.detail = Self.join([named ? t3Project.map { Self.clip($0, 16) } : nil,
                                       named ? t3Title.map { Self.firstWords($0, 14) } : nil,
                                       t3Subagents > 0 ? "\(t3Subagents) agents" : nil])
            extras.focus = .t3
            if t3Focused == .claude,
               let (id, s) = newest(where: { $0.agent == .claude && ($0.host == nil || $0.host == front) }) {
                var p = present(id, s)
                if working {
                    p.status = .thinking
                    p.workStart = t3WorkingSince
                }
                p.host = s.host ?? front
                p.extras.detail = extras.detail
                p.extras.focus = .t3
                return p
            }
            return Presentation(agent: t3Focused, status: working ? .thinking : .ready, host: front, tool: nil,
                                workStart: working ? t3WorkingSince : nil, extras: extras)
        }
        // Claude or Grok running in this app's own terminal (Cursor, VS Code…).
        if let (id, s) = newest(where: { $0.host == front }) {
            // Cursor's chat and a terminal agent in the same app: show the one
            // that's working. (Only between a chat and a terminal session.)
            if s.status != .thinking,
               let (wid, ws) = newest(where: { $0.host == front && $0.status == .thinking && $0.isChat != s.isChat }) {
                return present(wid, ws)
            }
            return present(id, s)
        }
        // The Cursor window shows Cursor's cube.
        if front == AgentKind.cursorBundleID {
            return Presentation(agent: .cursor, status: .ready, host: front, tool: nil)
        }
        return fallback()
    }

    /// The front app runs no agent (Chrome, Finder…): stay on the bar anyway.
    /// The Control Strip icon and the expanded bar are system-wide, so they
    /// can stay over any app. Keep the session you last saw, with its live
    /// state; else one that's working; else the newest one.
    private func fallback() -> Presentation? {
        if let key = preferredSession, let s = sessions[key] { return present(key, s) }
        if let key = shown?.sessionKey, let s = sessions[key] {
            var p = present(key, s)
            if s.agent == .grok { p.models = shown?.models; p.extras.detail = shown?.extras.detail }
            return p
        }
        if let shown, shown.sessionKey == nil || sessions[shown.sessionKey!] == nil,
           shown.agent != .claude || shown.host == AgentKind.t3BundleID {
            // T3, Cursor, or Grok read from its log: keep what was shown.
            if shown.host == AgentKind.t3BundleID, let t3 = t3Fallback() { return t3 }
            return shown
        }
        if let (id, s) = newest(where: { $0.status == .thinking }) { return present(id, s) }
        if let (id, s) = newest(where: { _ in true }) { return present(id, s) }
        return t3Fallback()
    }

    private func t3Fallback() -> Presentation? {
        guard t3Working != nil || shown?.host == AgentKind.t3BundleID else { return nil }
        let working = t3Working == t3Focused
        return Presentation(agent: t3Focused, status: working ? .thinking : .done, host: AgentKind.t3BundleID,
                            tool: nil, workStart: working ? t3WorkingSince : nil)
    }

    /// Grok in Terminal's selected tab. Its hooks are exact (and know about
    /// permission prompts); its log fills in when no hook was seen yet.
    private func presentGrokTab() -> Presentation {
        var extras = TouchBarController.Extras()
        extras.detail = grokTokens
        if let sid = grokSessionID, let s = sessions[sid] {
            var p = present(sid, s)
            p.models = grokModels
            p.extras.detail = grokTokens
            return p
        }
        let g = grokState ?? GrokLog.State()
        let status: TouchBarController.Status = g.working ? .thinking : (g.lastDuration != nil ? .done : .ready)
        return Presentation(agent: .grok, status: status, host: AgentKind.terminalBundleID, tool: nil,
                            workStart: g.workStart, lastDuration: g.lastDuration, models: grokModels,
                            extras: extras, sessionKey: grokSessionID)
    }

    private func present(_ id: String, _ s: LiveSession) -> Presentation {
        var extras = TouchBarController.Extras()
        extras.note = s.note
        if s.agent == .claude {
            let todos = s.todosTotal > 0 && s.todosDone < s.todosTotal
                ? "\(s.todosDone)/\(s.todosTotal)" + (s.currentTodo.map { " · " + Self.clip($0, 16) } ?? "")
                : nil
            let numbers = Prefs.get(.showCost) ? Self.join([
                s.contextPercent.map { "ctx \(Int($0.rounded()))%" },
                s.cost.map { String(format: "$%.2f", $0) },
                (s.linesAdded ?? 0) + (s.linesRemoved ?? 0) > 0 ? "+\(s.linesAdded ?? 0) −\(s.linesRemoved ?? 0)" : nil,
            ]) : nil
            // The project name, then (while working) what it's doing.
            let busy = s.status == .thinking
            let doing = busy && Prefs.get(.showActivity) ? (todos ?? s.activity.map { Self.clip($0, 20) }) : nil
            extras.detail = Self.join([
                Prefs.get(.showSessionName) ? s.project.map { Self.clip($0, 16) } : nil,
                doing,
                busy ? nil : numbers,
                s.subagents > 0 ? "\(s.subagents) agent\(s.subagents == 1 ? "" : "s")" : nil,
            ])
            if Prefs.get(.showModeButton) { extras.mode = s.mode }
            if Prefs.get(.showCompactButton) { extras.contextPercent = s.contextPercent }
        }
        if s.isChat {
            extras.readOnly = true
            let doing = s.status == .thinking && Prefs.get(.showActivity) ? s.activity.map { Self.clip($0, 20) } : nil
            extras.detail = Self.join([Prefs.get(.showSessionName) ? s.project.map { Self.clip($0, 16) } : nil, doing])
        }
        extras.tty = s.tty
        extras.focus = .session(host: s.host, tty: s.tty)
        if s.agent == .grok, !s.isChat, extras.detail == nil { extras.detail = s.project.map { Self.clip($0, 16) } }
        return Presentation(agent: s.agent, status: s.status, host: s.host, tool: s.tool,
                            workStart: s.workStart, lastDuration: s.lastDuration,
                            extras: extras, sessionKey: id)
    }

    private func newest(where match: (LiveSession) -> Bool) -> (String, LiveSession)? {
        sessions.filter { match($0.value) }.max(by: { $0.value.updated < $1.value.updated }).map { ($0.key, $0.value) }
    }

    /// Every live session, for the switcher: needs-you first, then working,
    /// then the most recent.
    private func sessionChoices(shown: Presentation?) -> [TouchBarController.SessionChoice] {
        func rank(_ st: TouchBarController.Status) -> Int {
            switch st {
            case .permission, .attention: return 0
            case .thinking: return 1
            default: return 2
            }
        }
        var out: [(rank: Int, updated: Date, choice: TouchBarController.SessionChoice)] = []
        for (key, s) in sessions {
            // T3's own Claude runs show up as the T3 entry below.
            if s.host == AgentKind.t3BundleID { continue }
            let name = s.isChat ? Self.join([s.project, s.agent.displayName + " chat"]) ?? "Chat" : s.project ?? s.agent.displayName
            out.append((rank(s.status), s.updated, .init(
                key: key, title: name, agent: s.agent, status: s.status,
                focus: .session(host: s.host, tty: s.tty), isShown: key == shown?.sessionKey)))
        }
        if let title = t3Title {
            let st: TouchBarController.Status = t3Asking != nil ? .attention : (t3Working != nil ? .thinking : .done)
            let name = Self.join([t3Project.map { Self.clip($0, 14) }, Self.firstWords(title, 12)]) ?? "T3"
            out.append((rank(st), Date.distantPast, .init(
                key: "t3", title: name, agent: t3Focused, status: st, focus: .t3,
                isShown: shown?.host == AgentKind.t3BundleID)))
        }
        return out.sorted { ($0.rank, $1.updated) < ($1.rank, $0.updated) }.map(\.choice)
    }

    @objc private func togglePref(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let key = Prefs.Key(rawValue: raw) else { return }
        Prefs.toggle(key)
        sender.state = Prefs.get(key) ? .on : .off
        if key == .checkForUpdates { updates.checkIfDue() }
        reevaluate()
    }

    /// Sessions working or waiting on you, other than the one shown.
    private func updateBackgroundBadge(shownKey: String?) {
        var count = 0
        var needsYou = false
        for (key, s) in sessions where key != shownKey {
            let st: TouchBarController.Status = s.status
            if st == .thinking { count += 1 }
            if st == .permission || st == .attention { count += 1; needsYou = true }
        }
        if frontBundleID != AgentKind.t3BundleID {
            if t3Working != nil { count += 1 }
            if t3Asking != nil && shown?.host != AgentKind.t3BundleID { needsYou = true }
        }
        touchBarController.setBackground(count: count, needsYou: needsYou)
    }

    private static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? one.prefix(n - 1) + "…" : one
    }

    /// "Brand Later Follow-Up Scheduling" → "Brand Later…": whole words only.
    private static func firstWords(_ s: String, _ n: Int) -> String {
        guard s.count > n else { return s }
        var out = ""
        for word in s.split(separator: " ") {
            if out.count + word.count + 1 > n { break }
            out += (out.isEmpty ? "" : " ") + word
        }
        return (out.isEmpty ? String(s.prefix(n - 1)) : out) + "…"
    }

    private static func join(_ parts: [String?]) -> String? {
        let kept = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return kept.isEmpty ? nil : kept.joined(separator: " · ")
    }

    private static let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "login"]

    /// Grok's plan usage costs a network call, so ask at most every 2 minutes,
    /// and only while a Grok tab is in front.
    private func refreshGrokUsageIfDue() {
        if let last = grokUsageCheckedAt, Date().timeIntervalSince(last) < 120 { return }
        grokUsageCheckedAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let plan = GrokLog.planUsage() else { return }
            DispatchQueue.main.async { self?.touchBarController.noteUsage(plan, for: .grok) }
        }
    }

    /// One line describing what the bar should show, rewritten on every
    /// reevaluate, to compare against `screencapture -b`.
    private var lastStateLine = ""

    /// For checking from a terminal. Written only when it changes.
    private func writeStateLine(_ p: Presentation?) {
        let body = [
            "front=\(frontBundleID ?? "-")",
            "tab=\(terminalCommand ?? "-")",
            "t3=\(t3Focused.displayName)\(t3Working != nil ? "+running" : "")",
            p.map { "show=\($0.agent.displayName) \($0.status)" } ?? "show=none",
        ].joined(separator: " ")
        guard body != lastStateLine else { return }
        lastStateLine = body
        let line = ActivityLog.stamp.string(from: Date()) + " " + body + "\n"
        try? line.write(to: Config.directory.appendingPathComponent("state.txt"), atomically: true, encoding: .utf8)
    }

    private func setUpMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        bird = item.button.map(MenuBarBird.init)
        let menu = NSMenu()
        let watching = NSMenuItem(title: "Waiting for a focused agent", action: nil, keyEquivalent: "")
        menu.addItem(watching)
        watchingItem = watching
        menu.addItem(.separator())
        let showHeader = NSMenuItem(title: "Show on the Touch Bar", action: nil, keyEquivalent: "")
        showHeader.isEnabled = false
        menu.addItem(showHeader)
        for key in Prefs.Key.bar {
            let toggle = NSMenuItem(title: key.title, action: #selector(togglePref(_:)), keyEquivalent: "")
            toggle.target = self
            toggle.representedObject = key.rawValue
            toggle.state = Prefs.get(key) ? .on : .off
            toggle.indentationLevel = 1
            menu.addItem(toggle)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Roost \(UpdateChecker.current)", action: nil, keyEquivalent: ""))
        let updateItem = NSMenuItem(title: "", action: #selector(openUpdatePage), keyEquivalent: "")
        updateItem.target = self
        updateItem.isHidden = true
        menu.addItem(updateItem)
        updates.onChange = { version in
            updateItem.title = version.map { "Update to Roost \($0)…" } ?? ""
            updateItem.isHidden = version == nil
        }
        let checkItem = NSMenuItem(title: Prefs.Key.checkForUpdates.title, action: #selector(togglePref(_:)), keyEquivalent: "")
        checkItem.target = self
        checkItem.representedObject = Prefs.Key.checkForUpdates.rawValue
        checkItem.state = Prefs.get(.checkForUpdates) ? .on : .off
        menu.addItem(checkItem)
        menu.addItem(.separator())
        let logItem = NSMenuItem(title: "Show Activity Log", action: #selector(showActivityLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)
        menu.addItem(.separator())
        let uninstallItem = NSMenuItem(title: "Uninstall Roost…", action: #selector(uninstall), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)
        menu.addItem(NSMenuItem(title: "Quit Roost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    @objc private func openUpdatePage() { updates.openPage() }

    /// Opens a Terminal window that follows the activity log live.
    @objc private func showActivityLog() {
        let log = Config.directory.appendingPathComponent("activity.log").path
        if !FileManager.default.fileExists(atPath: log) { ActivityLog.write("log started") }
        let script = Config.directory.appendingPathComponent("show-log.command")
        let body = "#!/bin/zsh\nclear\necho 'Roost activity (Ctrl+C to stop)'\ntail -n 30 -f '\(log)'\n"
        try? body.write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        NSWorkspace.shared.open([script], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }


    /// Removes the hooks, login item and settings folder, moves the app to
    /// the Trash, and quits.
    @objc private func uninstall() {
        let alert = NSAlert()
        alert.messageText = "Uninstall Roost?"
        alert.informativeText = "This removes its hooks from your Claude Code settings, stops it starting at login, deletes ~/.roost, and moves the app to the Trash."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try HookInstaller.uninstall()
        } catch {
            let failed = NSAlert()
            failed.messageText = "Couldn't remove the hooks"
            failed.informativeText = "\(error)"
            failed.runModal()
            return
        }
        let appURL = Bundle.main.bundleURL
        NSWorkspace.shared.recycle([appURL]) { _, error in
            DispatchQueue.main.async {
                if error != nil {
                    // Installed by the .pkg, the app belongs to the system, so
                    // macOS needs your password to trash it: let Finder do that.
                    NSWorkspace.shared.activateFileViewerSelecting([appURL])
                    let done = NSAlert()
                    done.messageText = "Almost done"
                    done.informativeText = "Roost is disconnected from Claude Code. Drag it from Applications to the Trash to finish (macOS may ask for your password)."
                    done.runModal()
                }
                NSApp.terminate(nil)
            }
        }
    }

}
