import Foundation

/// One event forwarded from a hook. Claude Code pipes JSON to hook commands
/// on stdin, and so does Grok (which also runs the hooks in
/// ~/.claude/settings.json). Our relay passes it on and adds `touchbar_*`
/// fields. Grok sends camelCase keys plus Claude's snake_case aliases.
/// See https://docs.anthropic.com/en/docs/claude-code/hooks and
/// ~/.grok/docs/user-guide/10-hooks.md.
struct HookEvent: Decodable {
    let hookEventName: String
    let sessionId: String?
    let transcriptPath: String?
    let cwd: String?
    /// Present on Notification events, e.g.
    /// "Claude needs your permission to use Bash".
    let message: String?
    /// Bundle id of the app the session runs in, added by our relay.
    let touchbarHost: String?
    /// "grok" when Grok ran the hook (our relay reads GROK_HOOK_EVENT).
    let touchbarAgent: String?
    /// The session's terminal, e.g. "/dev/ttys003", added by our relay.
    let touchbarTTY: String?
    /// The process that ran the hook (Claude Code itself), added by our relay.
    let touchbarPID: Int32?
    /// The tool being asked about, on PermissionRequest / tool events.
    let toolName: String?
    /// Notification kind: permission_prompt, idle_prompt, …
    let notificationType: String?
    /// StopFailure: rate_limit, server_error, …
    let errorType: String?
    /// StopCancelled: user_interrupt, permission_rejected, …; Stop: end_turn.
    let reason: String?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func string(_ keys: String...) -> String? {
            for k in keys {
                if let v = try? c.decodeIfPresent(String.self, forKey: Key(k)) { return v }
            }
            return nil
        }
        guard let name = string("hook_event_name") else {
            throw DecodingError.keyNotFound(Key("hook_event_name"), .init(codingPath: [], debugDescription: "no event name"))
        }
        hookEventName = name
        sessionId = string("session_id", "sessionId")
        transcriptPath = string("transcript_path", "transcriptPath")
        cwd = string("cwd")
        message = string("message")
        touchbarHost = string("touchbar_host")
        touchbarAgent = string("touchbar_agent")
        touchbarTTY = string("touchbar_tty")
        touchbarPID = string("touchbar_pid").flatMap { Int32($0) }
        toolName = string("tool_name", "toolName")
        notificationType = string("notification_type", "notificationType")
        errorType = string("error_type", "errorType")
        reason = string("reason", "stop_reason", "stopReason")
    }

    var isGrok: Bool { touchbarAgent == "grok" }

    var isPermissionRequest: Bool {
        if hookEventName == "PermissionRequest" { return true }
        guard hookEventName == "Notification" else { return false }
        if let type = notificationType { return type == "permission_prompt" }
        // Older Claude Code: the "needs your permission" notification text.
        return message?.localizedCaseInsensitiveContains("permission") ?? false
    }
}
