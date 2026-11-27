import Foundation

// Shared paths and JSON plumbing for the emitter subcommands.
// State layout matches Simple-Claude-Widget's emitter:
//   ~/.claude/monitor/limits.json           (gauge data)
//   ~/.claude/monitor/sessions/<id>.json    (tracker data)

enum Monitor {
    static let claudeDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude")
    static let dir = claudeDir.appendingPathComponent("monitor")
    static let sessionsDir = dir.appendingPathComponent("sessions")
    static let limitsFile = dir.appendingPathComponent("limits.json")
    static let lockFile = dir.appendingPathComponent(".lock")

    static func sessionFile(_ id: String) -> URL {
        sessionsDir.appendingPathComponent(id + ".json")
    }
}

/// Session ids whose Claude Code process is running. Claude Code registers
/// every interactive process in ~/.claude/sessions/<pid>.json — the desktop
/// app keeps one alive for each session it has open, however long it has
/// been quiet.
func liveSessionIDs() -> Set<String> {
    let dir = Monitor.claudeDir.appendingPathComponent("sessions")
    let files = (try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: nil
    )) ?? []
    var ids = Set<String>()
    for file in files where file.pathExtension == "json" {
        guard let entry = readJSONObject(file),
              let id = entry["sessionId"] as? String,
              let pid = (entry["pid"] as? Int) ?? Int(file.deletingPathExtension().lastPathComponent),
              pid > 0
        else { continue }
        // signal 0 only checks that the process exists; EPERM still means it does
        if kill(pid_t(pid), 0) == 0 || errno == EPERM { ids.insert(id) }
    }
    return ids
}

func nowMs() -> Int {
    Int(Date().timeIntervalSince1970 * 1000)
}

func readJSONObject(_ url: URL) -> [String: Any]? {
    guard
        let data = try? Data(contentsOf: url),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return obj
}

// .atomic is write-to-temp + rename, which is what the widget's poller
// depends on — it must never observe a half-written file.
func atomicWriteJSON(_ obj: [String: Any], to url: URL) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try? data.write(to: url, options: .atomic)
}

// Hooks are wired async, so Claude Code spawns several emitter processes at
// the same instant — spawning a subagent fires PreToolUse, SubagentStart and
// PostToolUse within the same millisecond. Each one reads the session file,
// changes its own field and writes the whole object back, so without a lock
// the last writer silently drops what the others added. The atomic write above
// prevents a torn file; it does nothing about a lost update. Measured before
// this lock existed: the subagent list survived a spawn in 7 tries out of 20.
//
// One lock for the whole monitor directory. Updates take microseconds, so
// contention costs nothing, and the kernel drops the lock when a process dies —
// a crashed hook can't wedge the next one.
func withMonitorLock<T>(_ body: () throws -> T) rethrows -> T {
    try? FileManager.default.createDirectory(at: Monitor.dir, withIntermediateDirectories: true)
    let fd = open(Monitor.lockFile.path, O_CREAT | O_RDWR, 0o644)
    // Nowhere to put the lock (read-only home, full disk): a racy update still
    // beats no update.
    guard fd >= 0 else { return try body() }
    defer {
        flock(fd, LOCK_UN)
        close(fd)
    }
    while flock(fd, LOCK_EX) != 0, errno == EINTR {}
    return try body()
}

func readStdinJSON() -> [String: Any]? {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func truncate(_ value: Any?, _ n: Int) -> String {
    guard let s = value as? String else { return "" }
    let collapsed = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if collapsed.count > n {
        return String(collapsed.prefix(n - 1)) + "…"
    }
    return collapsed
}

func countLines(_ value: Any?) -> Int {
    guard let s = value as? String, !s.isEmpty else { return 0 }
    return s.components(separatedBy: "\n").count
}

// claude-opus-4-8 -> "Opus 4.8", claude-fable-5 -> "Fable 5",
// claude-haiku-4-5-20251001 -> "Haiku 4.5"
func prettyModel(_ id: String) -> String {
    var stripped = id.replacingOccurrences(of: "^claude-", with: "", options: .regularExpression)
    stripped = stripped.replacingOccurrences(of: "-\\d{8,}$", with: "", options: .regularExpression)
    var parts = stripped.split(separator: "-").map(String.init)
    guard !parts.isEmpty else { return id }
    let name = parts.removeFirst()
    let version = parts.joined(separator: ".")
    return name.prefix(1).uppercased() + name.dropFirst() + (version.isEmpty ? "" : " " + version)
}

// Claude Code names each session (the title shown in its own UI) and records
// it in the transcript as a "custom-title" entry. That beats any name we
// could derive: a session started in the home directory would otherwise be
// named after that directory, i.e. the account name.
func detectTitle(_ transcriptPath: Any?) -> String? {
    forEachTranscriptEntry(transcriptPath) { obj in
        guard obj["type"] as? String == "custom-title",
              let title = obj["customTitle"] as? String,
              !title.isEmpty
        else { return nil }
        return title
    }
}

// Falls back to the enclosing git repository's name, so a session working in
// a subdirectory still shows the project rather than the subdirectory.
func gitRepoName(_ cwd: Any?) -> String? {
    guard let start = cwd as? String, !start.isEmpty else { return nil }
    var dir = URL(fileURLWithPath: start)
    for _ in 0..<25 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
            return dir.lastPathComponent
        }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { break }
        dir = parent
    }
    return nil
}

// Walks transcript entries newest-first, returning the first non-nil result.
private func forEachTranscriptEntry(
    _ transcriptPath: Any?, _ pick: ([String: Any]) -> String?
) -> String? {
    guard let path = transcriptPath as? String,
          let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    let len = min(size, 131_072)
    try? handle.seek(toOffset: size - len)
    guard let data = try? handle.readToEnd() else { return nil }
    // Decode leniently: the fixed-size tail cut can land mid-character, and
    // strict UTF-8 decoding would then fail and lose everything.
    let text = String(decoding: data, as: UTF8.self)
    for line in text.split(separator: "\n").reversed() {
        guard
            let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
            let found = pick(obj)
        else { continue }
        return found
    }
    return nil
}

// The statusline (which would carry the model name) never runs under the
// VS Code extension, but transcripts record the model of every assistant
// message — read the tail of the file and take the most recent one.
func detectModel(_ transcriptPath: Any?) -> String? {
    // Take the main agent's latest model, so a subagent running a different
    // model doesn't hijack the card.
    forEachTranscriptEntry(transcriptPath) { obj in
        guard obj["type"] as? String == "assistant",
              obj["isSidechain"] as? Bool != true,
              let model = (obj["message"] as? [String: Any])?["model"] as? String
        else { return nil }
        return prettyModel(model)
    }
}
