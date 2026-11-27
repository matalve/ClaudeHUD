import Foundation

// Port of Simple-Claude-Widget's emitter/hook.js: reads the hook payload on
// stdin and updates the per-session state file the widget polls.

private let staleMs = 24 * 60 * 60 * 1000 // prune session files older than a day

// Map a tool invocation to a display state.
private func toolState(_ toolName: String?, _ input: [String: Any])
    -> (state: String, detail: [String: Any])
{
    switch toolName {
    case "AskUserQuestion":
        // Claude is asking the user something — that's an incoming call.
        let questions = (input["questions"] as? [[String: Any]] ?? [])
            .compactMap { $0["question"] as? String }
            .joined(separator: " / ")
        let message = truncate(questions, 140)
        return ("permission", ["message": message.isEmpty ? "Claude has a question" : message])
    case "Bash":
        return ("bash", [
            "command": truncate(input["command"], 120),
            "description": truncate(input["description"], 80),
        ])
    case "Edit":
        return ("editing", [
            "file": basename(input["file_path"]),
            "added": countLines(input["new_string"]),
            "removed": countLines(input["old_string"]),
        ])
    case "Write":
        return ("editing", [
            "file": basename(input["file_path"]),
            "added": countLines(input["content"]),
            "removed": 0,
        ])
    case "NotebookEdit":
        return ("editing", [
            "file": basename(input["notebook_path"]),
            "added": countLines(input["new_source"]),
            "removed": 0,
        ])
    case "Read", "Glob", "Grep":
        let target = (input["file_path"] ?? input["pattern"]) as? String ?? ""
        return ("reading", ["target": truncate((target as NSString).lastPathComponent, 60)])
    case "WebSearch":
        return ("web", ["query": truncate(input["query"], 80)])
    case "WebFetch":
        return ("web", ["url": truncate(input["url"], 80)])
    case "TodoWrite":
        // surface the step Claude is currently on, not the whole list
        let todos = input["todos"] as? [[String: Any]] ?? []
        let active = todos.first { $0["status"] as? String == "in_progress" }
            ?? todos.first { $0["status"] as? String != "completed" }
        let step = (active?["activeForm"] ?? active?["content"]) as? String ?? ""
        return ("planning", ["step": truncate(step, 90)])
    case "ExitPlanMode":
        // a finished plan is blocking on the user — ring it like a permission
        return ("permission", ["plan": true, "message": truncate(input["plan"], 140)])
    case "Agent", "Task":
        return ("tool", ["name": "Subagent", "info": truncate(input["description"], 60)])
    default:
        // MCP tools arrive as mcp__<server>__<tool>; show them as "server: tool"
        if let name = toolName, name.hasPrefix("mcp__") {
            let parts = name.split(separator: "__", omittingEmptySubsequences: false).map(String.init)
            let server = parts.count > 1 ? parts[1] : ""
            let tool = parts.count > 2 ? parts[2...].joined(separator: "__") : ""
            return ("tool", [
                "name": server.isEmpty ? name : "\(server): \(tool)",
                "info": "",
                "mcp": true,
            ])
        }
        return ("tool", ["name": toolName ?? "", "info": ""])
    }
}

private func basename(_ value: Any?) -> String {
    ((value as? String ?? "?") as NSString).lastPathComponent
}

// One-line recap of the current state, kept as "last action" once it finishes.
private func summarize(_ s: [String: Any]) -> String {
    let d = s["detail"] as? [String: Any] ?? [:]
    switch s["state"] as? String {
    case "bash":
        return "$ " + (d["command"] as? String ?? "")
    case "editing":
        return "✎ \(d["file"] as? String ?? "") +\(d["added"] as? Int ?? 0) −\(d["removed"] as? Int ?? 0)"
    case "reading":
        return "read " + (d["target"] as? String ?? "")
    case "web":
        if let q = d["query"] as? String, !q.isEmpty { return "searched " + q }
        return "fetched " + (d["url"] as? String ?? "")
    case "planning":
        if let step = d["step"] as? String, !step.isEmpty { return "📋 " + step }
        return "planning"
    case "tool":
        return d["name"] as? String ?? ""
    default:
        return s["last_action"] as? String ?? ""
    }
}

private func pruneStale() {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(
        at: Monitor.sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey]
    ) else { return }
    let cutoff = Date().addingTimeInterval(-Double(staleMs) / 1000)
    // a session Claude Code still has open keeps its file, however quiet
    let live = liveSessionIDs()
    for file in entries where !live.contains(file.deletingPathExtension().lastPathComponent) {
        if let mtime = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate, mtime < cutoff
        {
            try? fm.removeItem(at: file)
        }
    }
}

func selfExecutable() -> URL {
    URL(fileURLWithPath: CommandLine.arguments[0])
        .resolvingSymlinksInPath()
        .absoluteURL
}

func runHook() {
    guard let p = readStdinJSON(), let id = p["session_id"] as? String else { return }
    // Read, merge and write as one unit: sibling hook processes are updating
    // the same file at the same moment, and a plain read-modify-write loses
    // whatever they wrote in between.
    withMonitorLock { updateSession(id, p) }
}

private func updateSession(_ id: String, _ p: [String: Any]) {
    let event = p["hook_event_name"] as? String
    // Subagent events describe the subagent, not the session: their effort,
    // transcript and model belong to the subagent and must not overwrite the
    // main agent's — that would show e.g. the subagent's model on the card.
    let isSubagentEvent = event == "SubagentStart" || event == "SubagentStop"

    var s = readJSONObject(Monitor.sessionFile(id)) ?? [:]

    // Claude Code can compact beside the turn — the desktop app fires
    // PreCompact on a session that finished its turn an hour ago, and no
    // later event says it is over. Nobody is waiting on that compaction, so
    // leave a resting card exactly as it was, timestamp included.
    let resting: Set<String> = ["done", "interrupted", "idle", "ended"]
    if event == "PreCompact", resting.contains(s["state"] as? String ?? "idle") { return }

    s["session_id"] = id
    if let cwd = p["cwd"] as? String { s["cwd"] = cwd }
    if !isSubagentEvent {
        // needed by the widget to tail the transcript for interrupt markers — no
        // hook fires on user interrupt or permission denial, so the trailing
        // "[Request interrupted by user]" entry is the only signal
        if let tp = p["transcript_path"] as? String { s["transcript_path"] = tp }
        if let effort = (p["effort"] as? [String: Any])?["level"] as? String { s["effort"] = effort }
    }
    s["updated_at"] = nowMs()

    // A SubagentStop that never arrives (crash, force-quit) would otherwise
    // leave a subagent listed as running forever.
    if let running = s["subagents"] as? [[String: Any]], !running.isEmpty {
        let cutoff = nowMs() - 6 * 60 * 60 * 1000
        let alive = running.filter { ($0["started_at"] as? Int ?? 0) > cutoff }
        if alive.count != running.count { s["subagents"] = alive }
    }

    // Re-read the model from the transcript on every event, so a card shows
    // the right model even for a session whose first prompt ran against a
    // still-empty transcript, and follows a mid-session model switch instead
    // of waiting for the turn to end. Costs one tail read per event, which is
    // noise next to spawning this process.
    if let model = detectModel(s["transcript_path"]) {
        s["model"] = model
    }
    // Same for the title: prefer the name Claude Code gave the session (it
    // renames sessions as they take shape), then the enclosing repo. Only
    // fall back to the working directory's name, which for a session started
    // at home is just the username.
    if let title = detectTitle(s["transcript_path"]) {
        s["title"] = title
    } else if s["title"] == nil {
        s["title"] = (p["session_title"] as? String)
            ?? gitRepoName(p["cwd"] ?? s["cwd"])
            ?? { let b = basename(p["cwd"]); return b.isEmpty ? "session" : b }()
    }

    let mainAgent = p["agent_id"] == nil || p["agent_type"] as? String == "main"

    switch event {
    case "SubagentStart":
        // A backgrounded subagent returns from its tool call immediately, so
        // without this the card shows nothing while it works.
        if let agentID = p["agent_id"] as? String {
            var running = s["subagents"] as? [[String: Any]] ?? []
            running.removeAll { $0["id"] as? String == agentID }
            let name = (p["agent_type"] ?? p["subagent_type"]) as? String ?? "subagent"
            running.append([
                "id": agentID,
                "name": name,
                "description": truncate(p["description"], 60),
                "started_at": nowMs(),
            ])
            s["subagents"] = running
        }
    case "SubagentStop":
        if let agentID = p["agent_id"] as? String {
            var running = s["subagents"] as? [[String: Any]] ?? []
            running.removeAll { $0["id"] as? String == agentID }
            s["subagents"] = running
        }
    case "SessionStart":
        if let model = p["model"] as? String {
            s["model"] = prettyModel(model)
        } else if let model = (p["model"] as? [String: Any])?["display_name"] as? String {
            s["model"] = model
        }
        // Switching conversations in VS Code spawns placeholder sessions that
        // may never receive a prompt — start hidden ('idle') and only surface
        // on real activity. A mid-conversation restart (compact/resume) keeps
        // the live card as-is.
        if s["state"] == nil || s["state"] as? String == "idle" || s["ended"] as? Bool == true {
            s["state"] = "idle"
            s["detail"] = [String: Any]()
        }
        s["ended"] = false
        pruneStale()
    case "UserPromptSubmit":
        s["state"] = "thinking"
        s["detail"] = [String: Any]()
        if s["model"] == nil, let model = detectModel(s["transcript_path"]) { s["model"] = model }
    case "PreToolUse":
        // Ignore subagent tool churn so the tracker reflects the main agent.
        if mainAgent {
            let (state, detail) = toolState(p["tool_name"] as? String, p["tool_input"] as? [String: Any] ?? [:])
            s["state"] = state
            s["detail"] = detail
        }
    case "PostToolUse", "PostToolUseFailure":
        if mainAgent {
            s["last_action"] = summarize(s)
            s["state"] = "thinking"
            s["detail"] = [String: Any]()
        }
    case "PermissionDenied":
        // the auto-mode classifier refused the call; Claude carries on with
        // the denial, so leave the card working rather than stuck on the tool
        if mainAgent {
            s["last_action"] = "⛔ denied: " + (p["tool_name"] as? String ?? "tool")
            s["state"] = "thinking"
            s["detail"] = [String: Any]()
        }
    case "PermissionRequest":
        // Fires when a permission prompt is about to be shown — the reliable
        // "Claude is calling" signal (Notification doesn't fire in VS Code).
        let ti = p["tool_input"] as? [String: Any] ?? [:]
        let what = (ti["command"] ?? ti["file_path"] ?? ti["description"]) as? String ?? ""
        let message = truncate(
            [p["tool_name"] as? String, what.isEmpty ? nil : what]
                .compactMap { $0 }.joined(separator: ": "),
            140
        )
        s["state"] = "permission"
        s["detail"] = ["message": message.isEmpty ? "approval needed" : message]
    case "Notification":
        if p["notification_type"] as? String == "permission_prompt" {
            s["state"] = "permission"
            s["detail"] = ["message": truncate(p["message"], 120)]
        } else {
            s["state"] = "waiting"
            s["detail"] = ["message": truncate(p["message"], 120)]
        }
    case "Stop":
        s["state"] = "done"
        s["detail"] = ["message": truncate(p["last_assistant_message"], 100)]
        if let model = detectModel(s["transcript_path"]) { s["model"] = model }
    case "PreCompact":
        // compaction can stall a turn for a while — say so instead of looking
        // hung, and remember what the card said so PostCompact can put it back
        if s["state"] as? String != "compacting" {
            s["pre_compact_state"] = s["state"] ?? "thinking"
            s["pre_compact_detail"] = s["detail"] ?? [String: Any]()
        }
        s["state"] = "compacting"
        s["detail"] = [String: Any]()
    case "PostCompact":
        if s["state"] as? String == "compacting" {
            s["state"] = s["pre_compact_state"] ?? "thinking"
            s["detail"] = s["pre_compact_detail"] ?? [String: Any]()
        }
        s["pre_compact_state"] = nil
        s["pre_compact_detail"] = nil
    case "SessionEnd":
        s["ended"] = true
        s["state"] = "ended"
    default:
        break
    }

    atomicWriteJSON(s, to: Monitor.sessionFile(id))
    // Rate limits are refreshed by the app (UsageFetcher) — hooks don't spawn
    // a usage fetch.
}
