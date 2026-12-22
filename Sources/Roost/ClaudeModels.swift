import Foundation

/// The models Claude Code offers, so new ones show up in the picker by
/// themselves. Asked from Claude Code itself, the way the Agent SDK's
/// `supportedModels()` does: its start-up handshake lists what `/model` shows.
/// No prompt is sent, so it costs nothing.
///
/// If it can't be asked, the last answer is used (~/.roost/models.json), and
/// before any answer the family names, which Claude Code always points at the
/// newest version.
final class ClaudeModels {
    struct Option: Codable, Equatable {
        /// What `/model` takes: "opus", or a full id.
        var value: String
        /// The model it stands for, as transcripts name it: "claude-opus-5-5".
        var model: String
        var name: String

        /// Whether a session on `current` runs this option.
        func runs(_ current: String) -> Bool {
            func plain(_ id: String) -> String { id.components(separatedBy: "[").first ?? id }  // "…[1m]"
            return plain(current) == plain(model) || current.hasPrefix("claude-\(model)-")
        }
    }

    private static let families = ["opus", "sonnet", "fable", "haiku"].map {
        Option(value: $0, model: $0, name: SessionInfo.displayName($0))
    }

    private(set) var options: [Option]
    /// The list changed. Called on the main queue.
    var onChange: (() -> Void)?

    private let queue = DispatchQueue(label: "roost.claude-models", qos: .utility)
    private var asking = false
    private var answeredAt: Date?

    init() {
        let saved = (try? Data(contentsOf: Self.savedURL)).flatMap { try? JSONDecoder().decode([Option].self, from: $0) }
        options = saved.flatMap { $0.isEmpty ? nil : $0 } ?? Self.families
    }

    private static var savedURL: URL { Config.directory.appendingPathComponent("models.json") }

    /// Ask again, unless it answered in the last few minutes. `pid` is a running
    /// Claude Code, which shows where it's installed.
    func refresh(pid: Int32? = nil) {
        if asking { return }
        if let answeredAt, Date().timeIntervalSince(answeredAt) < 300 { return }
        asking = true
        queue.async { [weak self] in
            let answer = Self.executable(pid: pid).flatMap { Self.ask($0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.asking = false
                guard let answer else {
                    ActivityLog.write("models: Claude Code didn't answer, keeping \(self.options.map(\.name))")
                    return
                }
                self.answeredAt = Date()
                guard answer != self.options else { return }
                self.options = answer
                ActivityLog.write("models: \(answer.map(\.name))")
                if let data = try? JSONEncoder().encode(answer) { try? data.write(to: Self.savedURL, options: .atomic) }
                self.onChange?()
            }
        }
    }

    // MARK: - Asking Claude Code

    static func ask(_ executable: String, timeout: TimeInterval = 20) -> [Option]? {
        let request = #"{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}"# + "\n"
        // No hooks (they would look like a new session), no MCP servers, nothing saved.
        let arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--no-session-persistence", "--strict-mcp-config", "--settings", #"{"disableAllHooks":true}"#]
        var options: [Option]?
        run(executable, arguments, input: request, timeout: timeout) { line in
            guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  message["type"] as? String == "control_response" else { return false }
            let body = (message["response"] as? [String: Any])?["response"] as? [String: Any]
            options = parse(body?["models"] as? [[String: Any]] ?? [])
            return true
        }
        return options.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The models `/model` lists first; older ones are marked `overflow`.
    static func parse(_ models: [[String: Any]]) -> [Option] {
        let all: [Option] = models.compactMap { m in
            guard let value = m["value"] as? String, !value.isEmpty,
                  m["overflow"] as? Bool != true else { return nil }
            let model = m["resolvedModel"] as? String
            let name = value == "default" ? model.map(SessionInfo.displayName) : m["displayName"] as? String
            return Option(value: value, model: model ?? value, name: name ?? SessionInfo.displayName(value))
        }
        // "Default" repeats a model that is listed too, except in versions that
        // list the default model only that way.
        return all.filter { o in
            o.value != "default" || !all.contains { $0.value != "default" && $0.model == o.model }
        }
    }

    // MARK: - Finding it

    /// The app starts without your shell's PATH, so look where the running
    /// session's Claude Code is, then the usual places, then ask your shell.
    private static func executable(pid: Int32?) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var places = [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                      home + "/.claude/local/claude"]
        if let pid {
            var buffer = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
                let path = String(cString: buffer)
                // An npm install can run as "node": that isn't Claude Code itself.
                if path.hasSuffix("/claude") { places.insert(path, at: 0) }
            }
        }
        if let found = places.first(where: FileManager.default.isExecutableFile(atPath:)) { return found }

        var found: String?
        run(ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh", ["-lic", "command -v claude"], timeout: 10) { line in
            let path = String(decoding: line, as: UTF8.self)
            guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return false }
            found = path
            return true
        }
        return found
    }

    /// Run a program and hand over its output line by line until `onLine` has
    /// what it needs. Then its input closes, which ends Claude Code normally.
    private static func run(_ executable: String, _ arguments: [String], input: String? = nil,
                            timeout: TimeInterval, onLine: (Data) -> Bool) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.currentDirectoryURL = Config.directory
        var environment = ProcessInfo.processInfo.environment
        // npm installs need `node`, which sits next to them.
        environment["PATH"] = [(executable as NSString).deletingLastPathComponent, "/opt/homebrew/bin", "/usr/local/bin",
                               environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        environment["DISABLE_AUTOUPDATER"] = "1"
        task.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        // If it quits before reading, fail the write instead of killing the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? task.run()) != nil else { return }
        let giveUp = DispatchWorkItem { if task.isRunning { kill(task.processIdentifier, SIGKILL) } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: giveUp)

        if let input { try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        else { try? stdin.fileHandleForWriting.close() }
        var buffer = Data(), done = false
        while case let chunk = stdout.fileHandleForReading.availableData, !chunk.isEmpty {
            if done { continue }   // let it finish writing
            buffer.append(chunk)
            while !done, let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                done = onLine(Data(buffer[buffer.startIndex..<end]))
                buffer.removeSubrange(buffer.startIndex...end)
            }
            if done { try? stdin.fileHandleForWriting.close() }
        }
        task.waitUntilExit()
        giveUp.cancel()
    }
}
