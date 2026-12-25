import SwiftUI
import AppKit
import CryptoKit
import AVFoundation
import ApplicationServices

struct Stats {
    var prompt = ""
    var startMs = 0.0
    var endMs = 0.0
    var out = 0
    var fresh = 0
    var cached = 0
    var ctx = 0
    var tools = 0
    var files = 0
    var model = ""
    var topTools: [String] = []
    var open = false          // turn still in progress (no end marker yet)
    var askID = ""            // which question is waiting, so "Mark done" clears only that one
    var blocked = false       // Claude can't go on until you answer (not just an optional follow-up)
    var planDone = 0
    var planTotal = 0
    var planItems: [String] = []
    var typical = 0.0         // median seconds of this chat's previous turns
    var ask = ""             // a question/approval waiting on the user
    var actions: [String] = []
    var bg = 0               // background tasks launched but not yet reported finished
    var bgSinceMs = 0.0      // when the newest pending one started
}

struct Chat: Identifiable {
    let id: String          // local_xxx session id (used for the claude:// link)
    let cli: String
    let title: String
    let cwd: String
    let status: Status
    let activity: Double
    let edge: Double
    let turns: Int
    let mode: String
    let effort: String
    let summary: String
    let group: String
    var stats: Stats?
    let isNew: Bool
    var cwdFull = ""
    var optional = false    // finished, with a question you may answer or wave off
    enum Status { case working, action, done }
}

func stripReminders(_ t: String) -> String {
    var s = t
    while let r = s.range(of: "<system-reminder>"), let e = s.range(of: "</system-reminder>", range: r.lowerBound..<s.endIndex) {
        s.removeSubrange(r.lowerBound..<e.upperBound)
    }
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}

func isoMs(_ s: String) -> Double {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d.timeIntervalSince1970 * 1000 }
    f.formatOptions = [.withInternetDateTime]
    return (f.date(from: s)?.timeIntervalSince1970 ?? 0) * 1000
}

func findTranscript(_ cli: String) -> String? {
    let base = NSHomeDirectory() + "/.claude/projects"
    let fm = FileManager.default
    for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
        let p = "\(base)/\(d)/\(cli).jsonl"
        if fm.fileExists(atPath: p) { return p }
    }
    return nil
}

func realPrompt(_ e: [String: Any]) -> String? {
    guard (e["type"] as? String) == "user", (e["isMeta"] as? Bool) != true, (e["isSidechain"] as? Bool) != true,
          let m = e["message"] as? [String: Any] else { return nil }
    var text = ""
    if let c = m["content"] as? String { text = c }
    else if let arr = m["content"] as? [[String: Any]] {
        if arr.contains(where: { ($0["type"] as? String) == "tool_result" }) { return nil }
        text = arr.compactMap { $0["text"] as? String }.joined(separator: " ")
    }
    let clean = stripReminders(text)
    if clean.isEmpty { return nil }
    // what /compact and other local commands leave behind is not a request: no reply follows, so it would look "Running"
    if (e["isCompactSummary"] as? Bool) == true || clean.hasPrefix("This session is being continued from a previous conversation")
        || clean.hasPrefix("<local-command-") || clean.hasPrefix("<command-name>/compact") || clean.hasPrefix("<command-name>/autocompact") { return nil }
    return clean.hasPrefix("<task-notification>") ? "⚙ background task finished" : clean.replacingOccurrences(of: "\n", with: " ")
}

func analyze(path: String) -> Stats? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    var chunk: UInt64 = 3_000_000
    let markerSubtypes: Set<String> = ["stop_hook_summary", "turn_duration"]
    for _ in 0..<4 {
        let n = min(chunk, size)
        try? fh.seek(toOffset: size - n)
        guard let data = try? fh.read(upToCount: Int(n)) else { return nil }
        var lines = data.split(separator: 10, omittingEmptySubsequences: true).map { Data($0) }
        if size > n, !lines.isEmpty { lines.removeFirst() }
        var entries: [[String: Any]] = []
        // a finished background task is announced by a <task-notification>; depending on timing it is recorded as a
        // user message or only as a queued event, so read it from the raw line whatever its entry type
        var notified = Set<String>()
        let tn = Data("<task-notification>".utf8)
        let idRx = try? NSRegularExpression(pattern: "<task-id>([A-Za-z0-9_-]+)</task-id>")
        for l in lines {
            if l.count > 2_000_000 { continue }
            if l.range(of: tn) != nil, let rx = idRx {
                let t = String(decoding: l, as: UTF8.self)
                for m in rx.matches(in: t, range: NSRange(t.startIndex..., in: t)) { if let r = Range(m.range(at: 1), in: t) { notified.insert(String(t[r])) } }
            }
            let head = l.prefix(30000)
            guard head.range(of: Data("\"type\":\"assistant\"".utf8)) != nil || head.range(of: Data("\"type\":\"user\"".utf8)) != nil
                    || head.range(of: Data("\"type\":\"system\"".utf8)) != nil else { continue }
            if let o = try? JSONSerialization.jsonObject(with: l) as? [String: Any] { entries.append(o) }
        }
        var prompts: [(i: Int, ts: Double, text: String)] = []
        var markers: [(i: Int, ts: Double)] = []
        for (i, e) in entries.enumerated() {
            if let t = realPrompt(e) { prompts.append((i, isoMs((e["timestamp"] as? String) ?? ""), t)) }
            else if (e["type"] as? String) == "system", let sub = e["subtype"] as? String, markerSubtypes.contains(sub) {
                markers.append((i, isoMs((e["timestamp"] as? String) ?? "")))
            }
        }
        guard let last = prompts.last else { if size <= n { return nil }; chunk *= 4; continue }
        var st = Stats()
        st.prompt = String(last.text.prefix(110))
        st.startMs = last.ts
        st.endMs = last.ts
        if let m = markers.first(where: { $0.i > last.i }) { st.open = false; st.endMs = m.ts } else { st.open = true }
        // typical duration of this chat's earlier turns
        var durs: [Double] = []
        for k in 0..<(prompts.count - 1) {
            if let m = markers.first(where: { $0.i > prompts[k].i && $0.i < prompts[k + 1].i }) {
                let d = (m.ts - prompts[k].ts) / 1000
                if d > 4 && d < 6 * 3600 { durs.append(d) }
            }
        }
        durs = Array(durs.suffix(8)).sorted()
        if !durs.isEmpty { st.typical = durs[durs.count / 2] }
        // aggregate the current turn + plan tracking over the whole tail
        var byMsg: [String: [String: Int]] = [:]
        var seenTools = Set<String>(), files = Set<String>(), counts: [String: Int] = [:]
        var items: [String] = [], done = 0, planInTurn = false
        var uses: [(id: String, name: String, input: [String: Any])] = []
        var resolved = Set<String>()
        for (i, e) in entries.enumerated() where i >= last.i && (e["type"] as? String) == "user" {
            if let m = e["message"] as? [String: Any], let arr = m["content"] as? [[String: Any]] {
                for b in arr where (b["type"] as? String) == "tool_result" { if let id = b["tool_use_id"] as? String { resolved.insert(id) } }
            }
        }
        for (i, e) in entries.enumerated() {
            guard (e["type"] as? String) == "assistant", let m = e["message"] as? [String: Any] else { continue }
            if (e["isSidechain"] as? Bool) == true { continue }
            let cur = i >= last.i
            let ts = isoMs((e["timestamp"] as? String) ?? "")
            if cur {
                if st.open && ts > st.endMs { st.endMs = ts }
                if let mm = m["model"] as? String, !mm.hasPrefix("<") { st.model = mm }
                if let u = m["usage"] as? [String: Any], let id = m["id"] as? String {
                    var c = byMsg[id] ?? [:]
                    for (k, key) in [("o", "output_tokens"), ("i", "input_tokens"), ("cc", "cache_creation_input_tokens"), ("cr", "cache_read_input_tokens")] {
                        c[k] = max(c[k] ?? 0, (u[key] as? Int) ?? 0)
                    }
                    byMsg[id] = c
                    st.ctx = (c["i"] ?? 0) + (c["cc"] ?? 0) + (c["cr"] ?? 0)
                }
            }
            for blk in (m["content"] as? [[String: Any]]) ?? [] where (blk["type"] as? String) == "tool_use" {
                let name = (blk["name"] as? String) ?? "?"
                let inp = (blk["input"] as? [String: Any]) ?? [:]
                if name.hasSuffix("update_plan") {
                    if cur { planInTurn = true }
                    if let arr = inp["items"] as? [[String: Any]] {
                        items = arr.compactMap { $0["content"] as? String }
                        done = arr.filter { ($0["status"] as? String) == "completed" }.count
                    }
                    if (inp["advance"] as? Bool) == true { done += 1 }
                    if let d = inp["done"] as? [Any] { done += d.count }
                } else if name == "TodoWrite", let todos = inp["todos"] as? [[String: Any]] {
                    if cur { planInTurn = true }
                    items = todos.compactMap { $0["content"] as? String }
                    done = todos.filter { ($0["status"] as? String) == "completed" }.count
                }
                if cur {
                    let id = (blk["id"] as? String) ?? UUID().uuidString
                    if seenTools.insert(id).inserted {
                        uses.append((id, name, inp))
                        counts[name, default: 0] += 1
                        if ["Edit", "Write", "NotebookEdit", "MultiEdit"].contains(name),
                           let fp = (inp["file_path"] as? String) ?? (inp["notebook_path"] as? String) { files.insert(fp) }
                    }
                }
            }
        }
        for (_, v) in byMsg { st.out += v["o"] ?? 0; st.fresh += (v["i"] ?? 0) + (v["cc"] ?? 0); st.cached += v["cr"] ?? 0 }
        st.tools = seenTools.count
        st.files = files.count
        st.topTools = counts.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key.replacingOccurrences(of: "mcp__", with: "").prefix(14)) \($0.value)" }
        // background tasks: a launch returns "running in background with ID: x" and the turn ends;
        // the task is finished only when a <task-notification> naming that id arrives later
        var pendingBg: [String: Double] = [:]
        if let rx = try? NSRegularExpression(pattern: "running in background with ID: ([A-Za-z0-9_-]+)"),
           let ix = try? NSRegularExpression(pattern: "<task-id>([A-Za-z0-9_-]+)</task-id>"),
           // a task Claude stops itself sends no notification: TaskStop's own reply is the only record
           let sx = try? NSRegularExpression(pattern: "^\\{\"message\":\"Successfully stopped task: ([A-Za-z0-9_-]+)") {
            func textOf(_ c: Any?) -> String {
                if let t = c as? String { return t }
                if let arr = c as? [[String: Any]] { return arr.map { textOf($0["content"] ?? $0["text"]) }.joined(separator: " ") }
                return ""
            }
            func ids(_ r: NSRegularExpression, _ t: String) -> [String] {
                r.matches(in: t, range: NSRange(t.startIndex..., in: t)).compactMap { m in
                    Range(m.range(at: 1), in: t).map { String(t[$0]) }
                }
            }
            for e in entries where (e["type"] as? String) == "user" && (e["isSidechain"] as? Bool) != true {
                guard let m = e["message"] as? [String: Any] else { continue }
                let ts = isoMs((e["timestamp"] as? String) ?? "")
                if let arr = m["content"] as? [[String: Any]] {
                    for b in arr where (b["type"] as? String) == "tool_result" {
                        // only the launch message itself: a file or log that merely quotes these words is not a task
                        for id in ids(rx, String(textOf(b["content"]).trimmingCharacters(in: .whitespacesAndNewlines).prefix(90))) where textOf(b["content"]).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Command running in background") { pendingBg[id] = ts }
                        for id in ids(sx, String(textOf(b["content"]).prefix(200))) { pendingBg[id] = nil }
                    }
                }
                let t = textOf(m["content"])
                if t.contains("<task-notification>") { for id in ids(ix, t) { pendingBg[id] = nil } }
            }
        }
        for id in notified { pendingBg[id] = nil }
        st.bg = pendingBg.count
        st.bgSinceMs = pendingBg.values.max() ?? 0
        // what is waiting on the user
        for u in uses.reversed() {
            if u.name.hasSuffix("wrap_up") {
                if let ask = u.input["ask"] as? String, !ask.isEmpty {
                    st.ask = ask; st.askID = u.id; st.blocked = (u.input["blocked"] as? Bool) == true
                    st.actions = ((u.input["actions"] as? [[String: Any]]) ?? []).compactMap { ($0["label"] as? String) ?? ($0["action"] as? String) }
                }
                break
            }
        }
        if st.ask.isEmpty && st.open {
            for u in uses.reversed() where !resolved.contains(u.id) {
                if u.name == "AskUserQuestion" {
                    let q = ((u.input["questions"] as? [[String: Any]])?.first?["question"] as? String) ?? "Claude is asking you a question"
                    st.ask = q; st.askID = u.id; st.blocked = true; break
                }
                if u.name == "ExitPlanMode" { st.ask = "Plan ready — waiting for your approval"; st.askID = u.id; st.blocked = true; st.actions = ["Approve", "Revise"]; break }
                if u.name.hasSuffix("start_session") { st.ask = "Waiting for you to start a new session"; st.askID = u.id; st.blocked = true; break }
            }
        }
        if planInTurn && !items.isEmpty { st.planItems = items; st.planTotal = items.count; st.planDone = min(done, items.count) }
        return st
    }
    return nil
}

// MARK: - Compact with a handoff

let handoffMarker = "<!-- NOT YET COMPLETED BY CLAUDE -->"

/// Hides anything that looks like a secret before it is written to the handoff file.
func redactSecrets(_ s: String) -> String {
    var t = s
    let rules: [(String, String)] = [
        ("(?i)(authorization:\\s*(bearer|basic)\\s+)[^\\s\"']+", "$1[hidden]"),
        ("(?i)\\b([A-Z0-9_]*(password|passwd|secret|token|api[_-]?key|private[_-]?key)[A-Z0-9_]*\\s*[=:]\\s*)(\"[^\"]*\"|'[^']*'|[^\\s;&]+)", "$1[hidden]"),
        ("\\b(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{20,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,})", "[hidden]"),
        ("(://[^/\\s:@]+:)[^/\\s@]+@", "$1[hidden]@")]
    for (p, r) in rules { t = t.replacingOccurrences(of: p, with: r, options: .regularExpression) }
    return t
}

/// The log Code Beacon can write on its own, read from the transcript. Claude completes the top sections.
func buildHandoff(_ c: Chat) -> String {
    guard let path = findTranscript(c.cli), let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return "" }
    var turns: [(prompt: String, reply: String)] = []
    var files: [String] = [], cmds: [String] = []
    let a = Data("\"type\":\"assistant\"".utf8), u = Data("\"type\":\"user\"".utf8)
    for l in data.split(separator: 10, omittingEmptySubsequences: true) {
        if l.count > 3_000_000 { continue }
        let head = l.prefix(30000)
        if head.range(of: a) == nil && head.range(of: u) == nil { continue }
        guard let e = try? JSONSerialization.jsonObject(with: Data(l)) as? [String: Any], (e["isSidechain"] as? Bool) != true else { continue }
        let type = e["type"] as? String
        if type == "user", let p = realPrompt(e) {
            if p.hasPrefix("⚙") || p.hasPrefix("This session is being continued") { continue }
            turns.append((p, ""))
        } else if type == "assistant", let m = e["message"] as? [String: Any], let arr = m["content"] as? [[String: Any]] {
            for b in arr {
                if (b["type"] as? String) == "text", let t = b["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !turns.isEmpty {
                    turns[turns.count - 1].reply = t
                } else if (b["type"] as? String) == "tool_use", let name = b["name"] as? String, let inp = b["input"] as? [String: Any] {
                    if ["Edit", "Write", "NotebookEdit", "MultiEdit"].contains(name), let fp = (inp["file_path"] as? String) ?? (inp["notebook_path"] as? String) {
                        files.removeAll { $0 == fp }; files.append(fp)
                    } else if name == "Bash", let cmd = inp["command"] as? String {
                        let one = clip(redactSecrets(String(cmd.prefix(1200))), 220)
                        cmds.removeAll { $0 == one }; cmds.append(one)
                    }
                }
            }
        }
    }
    guard !turns.isEmpty else { return "" }
    let home = NSHomeDirectory()
    func short(_ p: String) -> String { p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }
    func said(_ s: String, _ n: Int) -> String { clip(redactSecrets(String(s.prefix(n * 2))), n) }
    let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm"
    var o = "# Handoff: \(c.title)\n\(handoffMarker)\n\nSaved by Code Beacon on \(df.string(from: Date())) · folder: \(short(c.cwdFull.isEmpty ? c.cwd : c.cwdFull)) · \(turns.count) requests\n\n"
    o += "## Goal\n\n## Decisions and why\n\n## Rules and preferences I was given\n\n## Done and verified\n\n## Open items and next step\n\n## Gotchas (what failed, what to avoid)\n\n"
    o += "---\n# Automatic log (read from the transcript)\n\n## Every request, in order\n"
    for (i, t) in turns.enumerated() { o += "\(i + 1). \(said(t.prompt, turns.count > 80 && i < turns.count - 30 ? 180 : 600))\n" }
    o += "\n## Latest results (newest last)\n"
    for i in max(0, turns.count - 6)..<turns.count where !turns[i].reply.isEmpty { o += "\n### After request \(i + 1)\n\(redactSecrets(String(turns[i].reply.prefix(1800))))\n" }
    if !files.isEmpty { o += "\n## Files created or edited (most recent last)\n"; for f in files.suffix(60) { o += "- \(short(f))\n" } }
    if !cmds.isEmpty { o += "\n## Recent commands\n"; for x in cmds.suffix(30) { o += "- `\(x.replacingOccurrences(of: "`", with: "'"))`\n" } }
    if let st = c.stats {
        if !st.planItems.isEmpty { o += "\n## Last task list (\(st.planDone) of \(st.planTotal) done)\n"; for p in st.planItems { o += "- \(p)\n" } }
        if !st.ask.isEmpty { o += "\n## Question waiting on the user\n\(st.ask)\n" }
    }
    return o
}

/// Writes the handoff into the chat's folder (ignored by git), or into Code Beacon's own folder if that isn't possible.
func saveHandoff(_ c: Chat, _ text: String) -> String? {
    let fm = FileManager.default
    let slug = String(String(c.title.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }).prefix(40))
    let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd-HHmm"
    var isDir: ObjCBool = false
    var places = [NSHomeDirectory() + "/Library/Application Support/CodeBeacon/handoffs"]
    if !c.cwdFull.isEmpty && c.cwdFull != NSHomeDirectory() && fm.fileExists(atPath: c.cwdFull, isDirectory: &isDir) && isDir.boolValue {
        places.insert(c.cwdFull + "/claude-handoffs", at: 0)
    }
    for dir in places {
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: dir + "/.gitignore") { try "*\n".write(toFile: dir + "/.gitignore", atomically: true, encoding: .utf8) }
            let p = "\(dir)/\(df.string(from: Date()))-\(slug).md"
            try text.write(toFile: p, atomically: true, encoding: .utf8)
            return p
        } catch { continue }
    }
    return nil
}

func completePrompt(_ path: String) -> String {
    "Before this chat is compacted, complete the handoff file at \(path). Fill in every empty section at the top from what you know in this conversation: goal, decisions and why, rules and preferences I gave you, what is done and verified, open items with the exact next step, and gotchas. Include exact paths, commands, IDs and numbers that would be expensive to rediscover. Never write passwords, keys or tokens into it. Check the automatic log below those sections and correct anything wrong. When it is complete, delete the line \(handoffMarker) and reply with just: Handoff ready."
}

func compactPrompt(_ path: String) -> String {
    "/compact Keep every decision, rule, open item, file path and command. The full handoff is saved at \(path) : read it before doing anything else."
}

/// How full a chat is: the size of its latest request, read from the end of its transcript. nil right after a compaction.
func contextSize(_ path: String) -> (tokens: Int, model: String)? {
    guard let h = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > 4_000_000 ? size - 4_000_000 : 0)
    for l in ((try? h.readToEnd()) ?? Data()).split(separator: 10).reversed() {
        guard let e = (try? JSONSerialization.jsonObject(with: Data(l))) as? [String: Any], (e["isSidechain"] as? Bool) != true else { continue }
        if (e["subtype"] as? String) == "compact_boundary" { return nil }
        guard (e["type"] as? String) == "assistant", let m = e["message"] as? [String: Any], let u = m["usage"] as? [String: Any] else { continue }
        let n = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].reduce(0) { $0 + ((u[$1] as? Int) ?? 0) }
        if n > 0 { return (n, (m["model"] as? String) ?? "") }
    }
    return nil
}

/// The auto-compact window one model uses, or nil when it is Claude's own "auto".
func compactWindow(model: String, _ file: String = claudeSettingsPath) -> Int? {
    guard let data = FileManager.default.contents(atPath: file), let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    let own = ((j["modelSettings"] as? [String: Any])?[model] as? [String: Any])?["autoCompactWindow"]
    return (own ?? j["autoCompactWindow"]) as? Int
}

/// The first compaction written into a transcript after `offset` bytes.
func compaction(in path: String, after offset: UInt64) -> (time: Date, auto: Bool)? {
    guard let h = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? h.close() }
    try? h.seek(toOffset: offset)
    let key = Data("compact_boundary".utf8)
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for l in ((try? h.readToEnd()) ?? Data()).split(separator: 10) where l.range(of: key) != nil {
        // only the real entry counts, not a message that merely mentions it
        guard let e = (try? JSONSerialization.jsonObject(with: Data(l))) as? [String: Any], (e["subtype"] as? String) == "compact_boundary",
              let t = (e["timestamp"] as? String).flatMap({ f.date(from: $0) }) else { continue }
        return (t, ((e["compactMetadata"] as? [String: Any])?["trigger"] as? String) == "auto")
    }
    return nil
}

/// Room a handoff needs: writing one costs a few tens of thousands of tokens, and auto-compact starts a little under the window.
let handoffHeadroom = 60_000

/// Runs the two steps of a chat's Compact button and remembers which step each chat is on.
final class Compactor: ObservableObject {
    static let shared = Compactor()
    @Published var pending: [String: String] = (UserDefaults.standard.dictionary(forKey: "handoffs") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(pending, forKey: "handoffs") }
    }
    @Published var ready: Set<String> = []
    /// Chats that were compacted after their handoff was started, once the notes are complete.
    @Published var compacted: [String: (notesFirst: Bool, auto: Bool)] = [:]
    /// Per chat: the transcript's size when the handoff was started, and when its notes were completed.
    private var marks: [String: [String: Double]] = (UserDefaults.standard.dictionary(forKey: "handoffMarks") as? [String: [String: Double]]) ?? [:] {
        didSet { UserDefaults.standard.set(marks, forKey: "handoffMarks") }
    }
    private var found: [String: (time: Date, auto: Bool)] = [:]
    private var scanned: [String: UInt64] = [:]
    var say: (String) -> Void = { _ in }
    private var askedAccess = false
    private init() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
    }
    /// A handoff is ready once Claude has removed the marker line.
    func refresh() {
        var r = Set<String>(), gone: [String] = []
        for (cli, p) in pending {
            guard let t = try? String(contentsOfFile: p, encoding: .utf8) else { gone.append(cli); continue }
            if !t.contains(handoffMarker) { r.insert(cli) }
        }
        for g in gone { forget(g) }
        if r != ready { ready = r }
        var done: [String: (notesFirst: Bool, auto: Bool)] = [:]
        for (cli, p) in pending {
            guard let offset = marks[cli]?["offset"] else { continue }
            if r.contains(cli) && marks[cli]?["done"] == nil, let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date {
                marks[cli]?["done"] = m.timeIntervalSince1970
            }
            if found[cli] == nil, let t = findTranscript(cli), let size = (try? FileManager.default.attributesOfItem(atPath: t))?[.size] as? UInt64, size != scanned[cli] {
                scanned[cli] = size
                found[cli] = compaction(in: t, after: UInt64(offset))
            }
            if r.contains(cli), let c = found[cli], let d = marks[cli]?["done"] { done[cli] = (d <= c.time.timeIntervalSince1970, c.auto) }
        }
        if done.keys.sorted() != compacted.keys.sorted() { compacted = done }
    }

    private func forget(_ cli: String) {
        pending[cli] = nil; marks[cli] = nil; found[cli] = nil; scanned[cli] = nil; compacted[cli] = nil; ready.remove(cli)
    }

    /// Asks first when the chat is so full that auto-compact is likely to start while the handoff is written.
    private func confirmRoom(_ c: Chat, _ transcript: String?) -> Bool {
        guard let t = transcript, let now = contextSize(t), let window = compactWindow(model: now.model), now.tokens >= window - handoffHeadroom else { return true }
        let a = NSAlert()
        a.messageText = "This chat is nearly full"
        a.informativeText = "“\(c.title)” is at about \(tok(now.tokens)) of its \(tok(window)) auto-compact window, so Claude may compact it on its own while writing the handoff.\n\nCode Beacon saves its own log of the chat first, and will tell you whether the notes were finished before any compaction."
        a.addButton(withTitle: "Continue")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    func press(_ c: Chat) {
        refresh()
        if ready.contains(c.cli), let p = pending[c.cli] {
            if let done = compacted[c.cli] {
                let file = (p as NSString).lastPathComponent
                if done.notesFirst {
                    say("✅ “\(c.title)” was already compacted after the handoff was saved, so there is nothing more to run. If it loses track, ask it to read \(file).")
                } else {
                    say("⚠️ \(done.auto ? "Auto-compact ran" : "The chat was compacted") before the notes were finished, so they were written from a summary. Check them against the log in \(file).")
                    NSWorkspace.shared.open(URL(fileURLWithPath: p))
                }
                forget(c.cli)
                return
            }
            deliver(compactPrompt(p), to: c, what: "The /compact command") { [weak self] in self?.forget(c.cli) }
            return
        }
        let transcript = findTranscript(c.cli)
        guard confirmRoom(c, transcript) else { return }
        // asked again before Claude finished: keep watching from where the first ask started
        if marks[c.cli] == nil || pending[c.cli] == nil, let t = transcript, let size = (try? FileManager.default.attributesOfItem(atPath: t))?[.size] as? UInt64 {
            marks[c.cli] = ["offset": Double(size)]; found[c.cli] = nil; scanned[c.cli] = nil
        }
        say("Saving a handoff for “\(c.title)”…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // asked again before Claude finished: reuse the same file
            var path = (UserDefaults.standard.dictionary(forKey: "handoffs") as? [String: String])?[c.cli]
            if path == nil || !FileManager.default.fileExists(atPath: path!) {
                let t = buildHandoff(c)
                path = t.isEmpty ? nil : saveHandoff(c, t)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let p = path else { self.say("Couldn't save a handoff for that chat."); return }
                self.pending[c.cli] = p
                self.deliver(completePrompt(p), to: c, what: "The handoff prompt") {}
            }
        }
    }

    /// Opens the chat and pastes the text into it. Enter is never pressed: that is always the user's.
    func deliver(_ text: String, to c: Chat, what: String, done: @escaping () -> Void) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if let u = URL(string: "claude://claude.ai/epitaxy/\(c.id.split(separator: "|")[0])") { NSWorkspace.shared.open(u) }
        guard AXIsProcessTrusted() else {
            if !askedAccess { askedAccess = true; _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
            say("✅ \(what) is copied. Click the chat's message box, press ⌘V, then Enter. (Allow Accessibility and Code Beacon pastes it for you.)")
            done(); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.anthropic.claudefordesktop" else {
                self?.say("\(what) is copied, but Claude didn't come to the front. Open the chat, press ⌘V, then Enter.")
                return
            }
            let src = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: down)    // V
                e?.flags = .maskCommand
                e?.postToPid(app.processIdentifier)
            }
            self?.say("✅ \(what) is pasted into “\(c.title)”. Check it, then press Enter. If the box is empty, click it and press ⌘V.")
            done()
        }
    }
}

// MARK: - Auto-compact window (Claude Code's own setting, in ~/.claude/settings.json)

let claudeSettingsPath = NSHomeDirectory() + "/.claude/settings.json"

/// The window in use, in tokens: nil when unset, "auto", or different from model to model.
func compactWindow(_ file: String = claudeSettingsPath) -> Int? {
    guard let data = FileManager.default.contents(atPath: file), let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var seen = Set<Int>()
    if let v = j["autoCompactWindow"] as? Int { seen.insert(v) }
    for (_, m) in (j["modelSettings"] as? [String: Any]) ?? [:] { if let v = (m as? [String: Any])?["autoCompactWindow"] { seen.insert((v as? Int) ?? 0) } }
    return seen.count == 1 && seen.first! > 0 ? seen.first : nil
}

/// Sets the window for every model (nil = Claude's own "auto"). Keeps a copy of the old file. Returns an error text, or nil.
func setCompactWindow(_ tokens: Int?, _ file: String = claudeSettingsPath) -> String? {
    let fm = FileManager.default
    let real = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
    var j: [String: Any] = [:]
    let old = fm.contents(atPath: real)
    if let d = old {
        guard let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return "Claude's settings file couldn't be read, so nothing was changed." }
        j = parsed
    }
    let value: Any = tokens.map { $0 as Any } ?? "auto"
    var models = (j["modelSettings"] as? [String: Any]) ?? [:]
    for k in models.keys { var m = (models[k] as? [String: Any]) ?? [:]; m["autoCompactWindow"] = value; models[k] = m }
    if !models.isEmpty { j["modelSettings"] = models }
    j["autoCompactWindow"] = value
    do {
        let out = try JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .withoutEscapingSlashes])
        try fm.createDirectory(atPath: (real as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let mode = (try? fm.attributesOfItem(atPath: real))?[.posixPermissions]
        if let d = old { try d.write(to: URL(fileURLWithPath: real + ".codebeacon-backup")) }
        try out.write(to: URL(fileURLWithPath: real), options: .atomic)
        if let m = mode { try fm.setAttributes([.posixPermissions: m], ofItemAtPath: real) }
    } catch { return "Couldn't save Claude's settings (\(error.localizedDescription))." }
    return nil
}

func compactWindowMenu() -> NSMenuItem {
    let now = compactWindow()
    let item = NSMenuItem(title: "Auto-compact at" + (now.map { ": \(tok($0))" } ?? ""), action: nil, keyEquivalent: "")
    let sub = NSMenu()
    for (name, v) in [("600k tokens", 600_000 as Int?), ("1M tokens", 1_000_000), ("Claude's automatic setting", nil)] {
        sub.addItem(blockItem(name, on: v != nil && v == now) {
            Compactor.shared.say(setCompactWindow(v) ?? "✅ Auto-compact set to \(name) for every model. New chats use it; a chat already open may need reopening.")
        })
    }
    let note = NSMenuItem(title: "Changes ~/.claude/settings.json (a backup is kept)", action: nil, keyEquivalent: ""); note.isEnabled = false
    sub.addItem(.separator()); sub.addItem(note)
    item.submenu = sub
    return item
}

// MARK: - Smart context

var smartContextHandler: ((Chat) -> Void)?
var markDoneHandler: ((Chat) -> Void)?

extension Chat {
    var markedDone: Chat {
        var c = Chat(id: id, cli: cli, title: title, cwd: cwd, status: .done, activity: activity, edge: edge, turns: turns,
                     mode: mode, effort: effort, summary: summary, group: group, stats: stats, isNew: false)
        c.cwdFull = cwdFull
        return c
    }
}
var storageHandler: ((Chat, @escaping () -> Void) -> Void)?

func clip(_ s: String, _ n: Int) -> String {
    let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    return t.count > n ? String(t.prefix(n)) + "…" : t
}

/// A compact record of a whole chat: goal, every request, recent results, files touched, what is open.
func buildBrief(_ c: Chat) -> String {
    guard let path = findTranscript(c.cli), let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return "" }
    var turns: [(prompt: String, reply: String)] = []
    var files: [String] = [], seen = Set<String>()
    let a = Data("\"type\":\"assistant\"".utf8), u = Data("\"type\":\"user\"".utf8)
    for l in data.split(separator: 10, omittingEmptySubsequences: true) {
        if l.count > 3_000_000 { continue }
        let head = l.prefix(30000)
        if head.range(of: a) == nil && head.range(of: u) == nil { continue }
        guard let e = try? JSONSerialization.jsonObject(with: Data(l)) as? [String: Any], (e["isSidechain"] as? Bool) != true else { continue }
        let type = e["type"] as? String
        if type == "user", let p = realPrompt(e) {
            if p.hasPrefix("⚙") || p.hasPrefix("This session is being continued") { continue }
            turns.append((p, ""))
        } else if type == "assistant", let m = e["message"] as? [String: Any], let arr = m["content"] as? [[String: Any]] {
            for b in arr {
                if (b["type"] as? String) == "text", let t = b["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !turns.isEmpty {
                    turns[turns.count - 1].reply = t
                } else if (b["type"] as? String) == "tool_use", let name = b["name"] as? String,
                          ["Edit", "Write", "NotebookEdit", "MultiEdit"].contains(name),
                          let inp = b["input"] as? [String: Any], let fp = (inp["file_path"] as? String) ?? (inp["notebook_path"] as? String) {
                    if seen.contains(fp) { files.removeAll { $0 == fp } }
                    seen.insert(fp); files.append(fp)
                }
            }
        }
    }
    guard !turns.isEmpty else { return "" }
    let home = NSHomeDirectory()
    var o = "# Context brief: continuing a previous chat\n"
    o += "Chat: “\(c.title)” · folder: \(c.cwdFull.isEmpty ? c.cwd : c.cwdFull) · \(turns.count) requests so far\n"
    o += "This is a compressed record, not the full history. The files on disk are the source of truth: read them before relying on anything below.\n\n"
    o += "## Original goal\n\(clip(turns[0].prompt, 700))\n\n"
    o += "## Requests in order\n"
    var idx = Array(0..<turns.count)
    var omitted = 0
    if turns.count > 14 { omitted = turns.count - 14; idx = Array(0..<4) + Array((turns.count - 10)..<turns.count) }
    for (n, i) in idx.enumerated() {
        if omitted > 0 && n == 4 { o += "… (\(omitted) middle requests omitted)\n" }
        o += "\(i + 1). \(clip(turns[i].prompt, 230))\n"
    }
    o += "\n## Where it stands (latest results, newest last)\n"
    for i in max(0, turns.count - 3)..<turns.count where !turns[i].reply.isEmpty {
        o += "- After request \(i + 1): \(clip(turns[i].reply, 520))\n"
    }
    if !files.isEmpty {
        o += "\n## Files created or edited (most recent last)\n"
        for f in files.suffix(25) { o += "- \(f.hasPrefix(home) ? "~" + f.dropFirst(home.count) : f)\n" }
    }
    if let st = c.stats, !st.ask.isEmpty {
        o += "\n## Open question waiting on the user\n\(st.ask)" + (st.actions.isEmpty ? "" : " (options: \(st.actions.joined(separator: ", ")))") + "\n"
    }
    o += "\n## Latest request\n\(clip(turns[turns.count - 1].prompt, 900))\n\n"
    o += "Continue from here. Check the files above first, and ask only if something is unclear."
    return o.count > 11000 ? String(o.prefix(11000)) : o
}

func pct(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
}

final class Prefs: ObservableObject {
    /// 0 = free-floating window, -1 / 1 = left / right edge, 2 / -2 = bottom / top edge,
    /// 3 = pops up over the Dock icon, 4 = drops down from the menu bar icon, 5 = the notch island
    @Published var dock: Int { didSet { UserDefaults.standard.set(dock, forKey: "dockSide"); stay = false; hovering = false; syncRender(); onChange?() } }
    /// Floating: shrunk to a pill. Docked: auto-hides to a slim strip that flies out on hover.
    @Published var collapsed: Bool { didSet { UserDefaults.standard.set(collapsed, forKey: "collapsed"); syncRender(); onChange?() } }
    @Published var hovering = false { didSet { syncRender(); onChange?() } }
    var hoverWork: DispatchWorkItem?
    @Published var stay = false                  // pop-up modes: pinned open
    var keepOpen: (() -> Bool)?                  // true while the pointer is still on the panel or its trigger
    var showDockMenu: (() -> Void)?              // the "more places to dock" menu
    var isPop: Bool { dock == 3 || dock == 4 }
    var isIsland: Bool { dock == 5 }
    // what the island is drawing: set only once its window is big enough, so the shape grows from the screen's edge
    @Published var shown = false
    @Published var shownAlert: IslandAlert? = nil
    @Published var alert: IslandAlert? = nil { didSet { if alert != oldValue { onChange?() } } }
    var isHoriz: Bool { dock == 2 || dock == -2 }
    /// Seconds the pointer must rest on a docked edge before it opens (0 = instantly). Set from the menu bar item.
    var openDelay: Double { UserDefaults.standard.double(forKey: "openDelay") }
    func setHover(_ h: Bool) {
        hoverWork?.cancel()
        if h {
            if hovering { return }
            let d = openDelay
            if d <= 0 { hovering = true; return }
            let w = DispatchWorkItem { [weak self] in self?.hovering = true }
            hoverWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: w)
        } else if !hovering {
            return                                  // left before it opened: nothing to close
        } else {
            let w = DispatchWorkItem { [weak self] in
                if self?.keepOpen?() == true { return }
                self?.hovering = false
            }
            hoverWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + (isIsland ? 0.05 : 0.35), execute: w)
        }
    }
    @Published var collapsedIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedIDs") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedIDs), forKey: "collapsedIDs") }
    }
    @Published var tab: Int = UserDefaults.standard.integer(forKey: "tab") { didSet { UserDefaults.standard.set(tab, forKey: "tab") } }
    @Published var rendSlim = false     // what is drawn: the slim strip / pill or the full panel
    func syncRender() { if rendSlim != slim { rendSlim = slim } }
    var onChange: (() -> Void)?
    init() {
        let d = UserDefaults.standard
        // v1 of the floating window: start expanded once
        if !d.bool(forKey: "floatingV1") { d.set(true, forKey: "floatingV1"); d.set(false, forKey: "collapsed"); d.removeObject(forKey: "docked") }
        dock = d.integer(forKey: "dockSide")
        collapsed = d.bool(forKey: "collapsed")
        rendSlim = collapsed
        if dock == 5 { rendSlim = true }     // the island starts closed
    }
    var slim: Bool { isPop || isIsland ? !hovering : collapsed && (dock == 0 || !hovering) }
}

// MARK: - Storage

struct Entry: Identifiable, Hashable {
    let path: String
    let kb: Int
    let isDir: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

/// Is a sub-project folder finished? Has final videos, nothing running on it, no active chat on it, untouched for 2h.
struct Finished {
    var done: Bool
    var why: String          // when not done: what is holding it
    var videos: Int
    var videoKB: Int
}

func runText(_ exe: String, _ args: [String]) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: d, as: UTF8.self)
}

/// Command lines and working folders of processes that are actually doing work: busy on the CPU, or a known
/// render / encode / upload tool. Idle servers and leftover helper daemons are ignored.
func liveProcessText() -> String {
    let workers = ["ffmpeg", "remotion", "aerender", "render", "upload", "yt-dlp", "streamlink", "whisper", "handbrake", "magick", "sox"]
    var busy = Set<Int>(), out: [String] = []
    for l in runText("/bin/ps", ["-axo", "pid=,%cpu=,command="]).split(separator: "\n") {
        let parts = l.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let pid = Int(parts[0]), let cpu = Double(parts[1]) else { continue }
        let cmd = String(parts[2]), low = cmd.lowercased()
        if low.contains("crashpad") || low.contains("googleupdater") { continue }
        if cpu >= 3 || workers.contains(where: { low.contains($0) }) { busy.insert(pid); out.append(cmd) }
    }
    var pid = 0, skip = false
    for l in runText("/usr/sbin/lsof", ["-d", "cwd", "-Fpcn"]).split(separator: "\n") {
        if l.hasPrefix("p") { pid = Int(l.dropFirst()) ?? 0; skip = false }
        else if l.hasPrefix("c") { let c = l.lowercased(); skip = c.contains("crashpad") || c.contains("googleupdater") }
        else if l.hasPrefix("n"), !skip, busy.contains(pid) { out.append(String(l.dropFirst())) }
    }
    return out.joined(separator: "\n")
}

func chatMentions(_ cli: String, _ needle: String) -> Bool {
    guard !cli.isEmpty, let path = findTranscript(cli), let fh = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    let n = min(size, 3_000_000)
    try? fh.seek(toOffset: size - n)
    guard let data = try? fh.read(upToCount: Int(n)) else { return false }
    return data.range(of: Data(needle.utf8)) != nil
}

func assessFinished(_ path: String, kb: Int, live: String, activeCLIs: [String]) -> Finished? {
    guard kb >= 50_000 else { return nil }
    let vid: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v"]
    let skip: Set<String> = ["node_modules", ".git", ".venv", "venv", ".cache", "__pycache__"]
    let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
    guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys, options: []) else { return nil }
    var videos = 0, vkb = 0, newest = Date.distantPast
    while let u = en.nextObject() as? URL {
        let v = try? u.resourceValues(forKeys: Set(keys))
        if v?.isDirectory == true { if skip.contains(u.lastPathComponent) { en.skipDescendants() }; continue }
        if u.lastPathComponent != ".DS_Store", let m = v?.contentModificationDate, m > newest { newest = m }
        if vid.contains(u.pathExtension.lowercased()) {
            let k = ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024
            if k >= 1000 { videos += 1; vkb += k }
        }
    }
    guard videos > 0 else { return nil }
    let name = (path as NSString).lastPathComponent
    let idle = Date().timeIntervalSince(newest)
    var why = ""
    if live.contains(path + "/") || live.contains(path + " ") || live.contains(path + "\n") { why = "in use: a process is running on it" }
    else if activeCLIs.contains(where: { chatMentions($0, name) }) { why = "in use: a running chat is working on it" }
    else if idle < 900 { why = "touched \(dur(idle)) ago, give it a bit" }
    return Finished(done: why.isEmpty, why: why, videos: videos, videoKB: vkb)
}

// MARK: - Clear media only (keeps scripts, code and documents)

/// What a "clear finished project" removes: videos, audio, big images and rebuildable folders. Everything else stays.
struct MediaSweep {
    var units: [Entry] = []          // files and whole folders that hold nothing but media / cache
    var rawKept: [Entry] = []        // raw footage and source audio that was left in place
    var kb: Int { units.reduce(0) { $0 + $1.kb } }
    var rawKB: Int { rawKept.reduce(0) { $0 + $1.kb } }
    var count: Int { units.count }
}

func sweepMedia(_ proj: String, includeRaw: Bool) -> MediaSweep {
    let fm = FileManager.default
    let vid: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "mpg", "mpeg", "prores"]
    let aud: Set<String> = ["wav", "aif", "aiff", "flac", "m4a", "aac", "mp3", "ogg", "caf"]
    let img: Set<String> = ["png", "jpg", "jpeg", "webp", "tif", "tiff", "bmp", "heic", "exr", "gif"]
    let junk: Set<String> = ["node_modules", ".next", ".turbo", ".parcel-cache", "__pycache__", ".cache", ".venv", "venv"]
    let raw: Set<String> = ["download", "downloads", "raw", "source", "sources", "input", "inputs", "footage", "capture", "captures", "dl", "reference", "references", "stems", "voice", "voices", "takes"]
    let assets: Set<String> = ["public", "assets", "static", "src", "img", "images", "photos", "pictures", "gallery", "icons", "fonts", "docs"]
    var out = MediaSweep()
    let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey]
    /// (everything inside can go, its size in KB)
    func visit(_ path: String, _ parts: [String], top: Bool) -> (all: Bool, kb: Int) {
        let name = (path as NSString).lastPathComponent
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: Set(keys))
        let kb = ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024
        if v?.isDirectory != true {
            if name == ".DS_Store" { return (true, kb) }
            let ext = (name as NSString).pathExtension.lowercased()
            let isMedia = vid.contains(ext) || aud.contains(ext) || (img.contains(ext) && kb >= 100 && !parts.contains { assets.contains($0) })
            if !isMedia { return (false, kb) }
            if !includeRaw && parts.contains(where: { raw.contains($0) }) { out.rawKept.append(Entry(path: path, kb: kb, isDir: false)); return (false, kb) }
            return (true, kb)
        }
        if name == ".git" { return (false, 0) }
        let lname = name.lowercased()
        if !top && (junk.contains(lname) || lname.hasPrefix(".venv") || fm.fileExists(atPath: path + "/pyvenv.cfg")) {
            return (true, runDUDirs(path).first { $0.0 == path }?.1 ?? 0)
        }
        let kids = ((try? fm.contentsOfDirectory(atPath: path)) ?? []).sorted()
        var all = !kids.isEmpty, total = 0
        var mine: [Entry] = []
        let before = out.units.count
        for k in kids {
            let p = path + "/" + k
            let r = visit(p, top ? [] : parts + [lname], top: false)
            total += r.kb
            if r.all {
                var d: ObjCBool = false; fm.fileExists(atPath: p, isDirectory: &d)
                if k != ".DS_Store" { mine.append(Entry(path: p, kb: r.kb, isDir: d.boolValue)) }
            } else { all = false }
        }
        if all && !top && !mine.isEmpty && out.units.count == before && !out.rawKept.contains(where: { $0.path.hasPrefix(path + "/") }) { return (true, total) }
        out.units.append(contentsOf: mine)
        return (false, total)
    }
    _ = visit(proj, [], top: true)
    out.units.sort { $0.kb > $1.kb }
    return out
}

/// Moves a sweep to the Trash. Returns (freed KB, error texts).
func clearMedia(_ proj: String, includeRaw: Bool) -> (Int, [String]) {
    var freed = 0, errs: [String] = []
    for u in sweepMedia(proj, includeRaw: includeRaw).units where u.path.hasPrefix(proj + "/") {
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: u.path), resultingItemURL: nil); freed += u.kb }
        catch { errs.append("\(u.name): \(error.localizedDescription)") }
    }
    return (freed, errs)
}

// MARK: - Safe files (frees space without making a project slow to change)

/// A file that can go with no real cost, and the proof for it.
struct SafeFile { let path: String; let kb: Int; let why: String }

/// One command's media files: what went in (after -i) and what it wrote (the last media file not used as an input).
struct MediaStep { var inputs: [String] = []; var output: String? ; var ffmpeg = false }

func mediaSteps(_ text: String) -> [MediaStep] {
    guard let re = try? NSRegularExpression(pattern: "(?<![\\w-])-i(?![\\w-])|[^\\s\"'`,\\[\\]()=<>|;]+\\.(?:wav|mp3|m4a|aac|flac|aiff?|mp4|mov|mkv)(?![\\w.])", options: [.caseInsensitive]) else { return [] }
    var out: [MediaStep] = []
    let joined = text.replacingOccurrences(of: "\\\n", with: " ").replacingOccurrences(of: "&&", with: "\n").replacingOccurrences(of: ";", with: "\n")
    for line in joined.split(separator: "\n") {
        let s = String(line.prefix(2000)), ns = s as NSString
        let hits = re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        if hits.isEmpty { continue }
        var step = MediaStep(), next = false
        step.ffmpeg = s.contains("ffmpeg")
        for h in hits {
            if h == "-i" { next = true; continue }
            let name = (h as NSString).lastPathComponent
            if next { step.inputs.append(name); next = false; step.output = nil } else { step.output = name }
        }
        // "-i $SRC out.wav": an input we can't name still counts as an input
        let flags = hits.filter { $0 == "-i" }.count
        let plain = s.components(separatedBy: " -i ").count - 1
        while step.inputs.count < max(flags, plain) { step.inputs.append("?") }
        out.append(step)
    }
    return out
}

/// Fast byte search (Foundation's own is slow on transcripts of hundreds of MB).
func contains(_ hay: Data, _ needle: Data) -> Bool {
    hay.withUnsafeBytes { h in needle.withUnsafeBytes { n in
        h.baseAddress != nil && memmem(h.baseAddress!, h.count, n.baseAddress!, n.count) != nil } }
}

/// The text of a project's own scripts.
func projectScripts(_ proj: String) -> String {
    var all = ""
    if let en = FileManager.default.enumerator(atPath: proj) {
        while let rel = en.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if ["node_modules", ".git", ".venv", "venv"].contains(name) { en.skipDescendants(); continue }
            guard ["sh", "py", "mjs", "js", "ts", "tsx", "jsx"].contains((name as NSString).pathExtension.lowercased()),
                  let t = try? String(contentsOfFile: proj + "/" + rel, encoding: .utf8), t.count < 500_000 else { continue }
            all += t + "\n"
        }
    }
    return all
}

/// The commands behind a project: its own scripts, plus what Claude ran in chats that mention the folder.
func projectSteps(_ proj: String) -> [MediaStep] {
    let fm = FileManager.default
    var steps = mediaSteps(projectScripts(proj))
    let base = NSHomeDirectory() + "/.claude/projects"
    let tail = proj.split(separator: "/").suffix(2).joined(separator: "/")
    let needle = Data(tail.utf8), bash = Data("\"name\":\"Bash\"".utf8)
    for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
        for f in (try? fm.contentsOfDirectory(atPath: base + "/" + d)) ?? [] where f.hasSuffix(".jsonl") {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: base + "/" + d + "/" + f), options: .alwaysMapped), contains(data, needle) else { continue }
            for l in data.split(separator: 10, omittingEmptySubsequences: true) {
                if l.count > 400_000 || !contains(l, bash) { continue }
                guard let e = try? JSONSerialization.jsonObject(with: Data(l)) as? [String: Any], let m = e["message"] as? [String: Any] else { continue }
                for b in (m["content"] as? [[String: Any]]) ?? [] where (b["name"] as? String) == "Bash" {
                    if let c = (b["input"] as? [String: Any])?["command"] as? String { steps += mediaSteps(c) }
                }
            }
        }
    }
    return steps
}

/// Files with a copy of the same size in the user's delivery places, found once per run.
func outsideBySize(excluding proj: String) -> [Int: [String]] {
    var out: [Int: [String]] = [:]
    for top in ["Desktop", "Downloads", "Movies"] {
        let root = NSHomeDirectory() + "/" + top
        guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
        while let u = en.nextObject() as? URL {
            if en.level > 4 { en.skipDescendants(); continue }
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true, let n = v?.fileSize, n >= 1_000_000, !u.path.hasPrefix(proj + "/") { out[n, default: []].append(u.path) }
        }
    }
    return out
}

func audioFacts(_ path: String) -> (seconds: Double, rate: Double)? {
    guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
    let r = f.fileFormat.sampleRate
    return r > 0 ? (Double(f.length) / f.processingFormat.sampleRate, r) : nil
}

/// Only files with a reason that can be shown. When in doubt a file is not listed.
func safeFiles(_ proj: String) -> [SafeFile] {
    let fm = FileManager.default
    let vid: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm"]
    let aud: Set<String> = ["wav", "aif", "aiff", "flac", "m4a", "aac", "mp3"]
    let lossless: Set<String> = ["wav", "aif", "aiff", "flac"]
    // folders a render reads from: nothing in them is ever "safe"
    let inputs: Set<String> = ["public", "assets", "static", "src", "raw", "source", "sources", "input", "inputs", "footage"]
    struct F { let path: String; let name: String; let ext: String; let kb: Int; let bytes: Int; let mod: Date; let parts: [String] }
    var files: [F] = []
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey]
    guard let en = fm.enumerator(at: URL(fileURLWithPath: proj), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
    while let u = en.nextObject() as? URL {
        let v = try? u.resourceValues(forKeys: Set(keys))
        if v?.isDirectory == true { if ["node_modules", "venv"].contains(u.lastPathComponent) { en.skipDescendants() }; continue }
        let ext = u.pathExtension.lowercased()
        if v?.isSymbolicLink == true || !(vid.contains(ext) || aud.contains(ext)) { continue }
        let rel = String(u.path.dropFirst(proj.count + 1)).lowercased()
        files.append(F(path: u.path, name: u.lastPathComponent, ext: ext, kb: ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024,
                       bytes: v?.fileSize ?? 0, mod: v?.contentModificationDate ?? .distantPast, parts: rel.split(separator: "/").dropLast().map(String.init)))
    }
    if files.isEmpty { return [] }
    let outside = outsideBySize(excluding: proj)
    let steps = projectSteps(proj)
    let scripts = projectScripts(proj)
    let produced = Set(steps.compactMap { $0.output })
    var byName: [String: [F]] = [:]
    for f in files { byName[f.name, default: []].append(f) }
    var facts: [String: (seconds: Double, rate: Double)] = [:]
    for f in files where aud.contains(f.ext) { if let a = audioFacts(f.path) { facts[f.path] = a } }
    // earlier stage: ffmpeg read exactly this one file and wrote a later file of the same length and no lower quality
    var nextStage: [String: F] = [:]
    for s in steps where s.ffmpeg && s.inputs.count == 1 {
        guard let o = s.output, let i = s.inputs.first, i != o, produced.contains(i),
              byName[i]?.count == 1, byName[o]?.count == 1, let a = byName[i]?.first, let b = byName[o]?.first,
              lossless.contains(a.ext), lossless.contains(b.ext), b.mod >= a.mod,
              let fa = facts[a.path], let fb = facts[b.path], abs(fa.seconds - fb.seconds) <= 0.5, fb.rate >= fa.rate else { continue }
        nextStage[a.path] = b
    }
    let chainEnds = Set(nextStage.values.map { $0.path })
    let now = Date()
    var out: [SafeFile] = []
    for f in files {
        if now.timeIntervalSince(f.mod) < 600 || f.parts.contains(where: { inputs.contains($0) }) { continue }
        let stem = (f.name as NSString).deletingPathExtension
        // 1. the same bytes are saved on the Desktop, Downloads or Movies
        if !scripts.contains(f.name) && !chainEnds.contains(f.path), let same = outside[f.bytes], let h = sha256File(f.path), let copy = same.first(where: { sha256File($0) == h }) {
            out.append(SafeFile(path: f.path, kb: f.kb, why: "same file is saved at ~" + copy.dropFirst(NSHomeDirectory().count))); continue
        }
        // 2. an earlier stage of a chain whose later file is here
        if var end = nextStage[f.path] {
            var seen: Set<String> = [f.path]
            while let n = nextStage[end.path], !seen.contains(end.path) { seen.insert(end.path); end = n }
            if end.path != f.path { out.append(SafeFile(path: f.path, kb: f.kb, why: "earlier stage of \(end.name), which stays")); continue }
        }
        // 3. a low-rate copy made for transcription, with the full-quality audio beside it
        if f.ext == "wav", let a = facts[f.path], a.rate <= 16000 {
            let dir = (f.path as NSString).deletingLastPathComponent
            if files.contains(where: { o in o.path != f.path && (o.path as NSString).deletingLastPathComponent == dir && (facts[o.path].map { $0.rate >= 44100 && $0.seconds >= a.seconds - 0.5 } ?? false) }) {
                out.append(SafeFile(path: f.path, kb: f.kb, why: "16 kHz copy for transcription; full-quality audio stays")); continue
            }
        }
        // 4. a test render, by name
        if hasWord(stem, ["test", "tmp", "temp", "draft", "preview", "scratch"]) && !hasWord(stem, ["final", "master", "clean"]) {
            out.append(SafeFile(path: f.path, kb: f.kb, why: "test render (name)"))
        }
    }
    return out.sorted { $0.kb > $1.kb }
}

/// Newest change anywhere in a project (not counting caches).
func lastChanged(_ proj: String) -> Date {
    var newest = Date.distantPast
    guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: proj), includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return newest }
    while let u = en.nextObject() as? URL {
        let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
        if v?.isDirectory == true { if ["node_modules", "venv"].contains(u.lastPathComponent) { en.skipDescendants() }; continue }
        if let m = v?.contentModificationDate, m > newest { newest = m }
    }
    return newest
}

// MARK: - Finals (the render and cover worth keeping)

struct Finals {
    var videos: [String] = []
    var covers: [String] = []
    var basis = ""           // how they were recognised
    var kb = 0
    var isEmpty: Bool { videos.isEmpty && covers.isEmpty }
    var count: Int { videos.count + covers.count }
}

/// Finds the final render(s) and cover photo of a project, ignoring test renders and intermediates.
/// Order of trust: files in a delivery `batch` folder, then anything named "final", then the newest render in out/.
func findFinals(_ proj: String) -> Finals {
    let vidExt: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv"], imgExt: Set<String> = ["jpg", "jpeg", "png", "webp"]
    let skip: Set<String> = ["node_modules", ".git", ".venv", "venv", ".cache", "__pycache__", "frames", "tmp", "temp"]
    let work: Set<String> = ["remotion", "public", "download", "downloads", "study", "audio", "raw", "assets", "src", "gen", "capture", "cap"]
    let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
    guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: proj), includingPropertiesForKeys: keys, options: []) else { return Finals() }
    typealias F = (path: String, rel: String, kb: Int, mod: Date)
    var vids: [F] = [], imgs: [F] = []
    while let u = en.nextObject() as? URL {
        let v = try? u.resourceValues(forKeys: Set(keys))
        if v?.isDirectory == true { if skip.contains(u.lastPathComponent.lowercased()) { en.skipDescendants() }; continue }
        let ext = u.pathExtension.lowercased()
        let kb = ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024
        let f: F = (u.path, String(u.path.dropFirst(proj.count + 1)), kb, v?.contentModificationDate ?? .distantPast)
        if vidExt.contains(ext) && kb >= 1000 { vids.append(f) }
        else if imgExt.contains(ext) && kb >= 20 { imgs.append(f) }
    }
    func parts(_ f: F) -> [String] { f.rel.lowercased().split(separator: "/").dropLast().map(String.init) }
    func inWork(_ f: F) -> Bool { parts(f).contains { work.contains($0) } }
    func newest(_ a: [F]) -> F? { a.max { $0.mod < $1.mod } }
    var out = Finals()
    // videos
    let batchV = vids.filter { parts($0).contains("batch") }
    if !batchV.isEmpty { out.videos = batchV.map { $0.path }.sorted(); out.basis = "the delivery batch" }
    else {
        let named = vids.filter { !inWork($0) && ($0.path as NSString).lastPathComponent.lowercased().contains("final") }
        if let n = newest(named) { out.videos = [n.path]; out.basis = "named final" }
        else {
            let bad = ["voiceonly", "test", "temp", "tmp", "draft", "preview", "sample", "wip"]
            let renders = vids.filter { f in !inWork(f) && parts(f).contains { ["out", "output", "export", "exports", "render", "renders"].contains($0) } }
            let clean = renders.filter { f in !bad.contains { ($0 as String).isEmpty ? false : (f.path as NSString).lastPathComponent.lowercased().contains($0) } }
            if let n = newest(clean.isEmpty ? renders : clean) { out.videos = [n.path]; out.basis = "newest render" }
        }
    }
    // cover photo
    let batchI = imgs.filter { parts($0).contains("batch") }
    if !batchI.isEmpty { out.covers = batchI.map { $0.path }.sorted() }
    else {
        let named = imgs.filter { f in !inWork(f) && ["cover", "thumb", "poster"].contains { (f.path as NSString).lastPathComponent.lowercased().contains($0) } }
        if let n = newest(named) { out.covers = [n.path] }
    }
    let all = Set(out.videos + out.covers)
    out.kb = (vids + imgs).filter { all.contains($0.path) }.reduce(0) { $0 + $1.kb }
    return out
}

/// "2026-11-23_gta6-purple-mclaren" -> "gta6-purple-mclaren"
func tidyName(_ s: String) -> String {
    var t = s
    if let r = t.range(of: "^\\d{4}-\\d{2}-\\d{2}[_ -]+", options: .regularExpression) { t.removeSubrange(r) }
    t = t.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        .trimmingCharacters(in: CharacterSet(charactersIn: "-_ "))
    return t.isEmpty ? s : t
}

let plainDirs: Set<String> = ["out", "output", "export", "exports", "render", "renders"]

/// A readable name for the Desktop folder: the batch / video name, not the random project id.
func finalsName(_ proj: String, _ f: Finals) -> String {
    if let p = f.videos.map({ ($0 as NSString).deletingLastPathComponent }).last {
        let n = (p as NSString).lastPathComponent
        if !plainDirs.contains(n) && p != proj { return tidyName(n) }
    }
    if let v = f.videos.first {
        let stem = ((v as NSString).lastPathComponent as NSString).deletingPathExtension
        let cut = stem.replacingOccurrences(of: "[-_ ](final|v\\d+|voiceonly|main)$", with: "", options: [.regularExpression, .caseInsensitive])
        return tidyName(cut)
    }
    return (proj as NSString).lastPathComponent
}

/// File name inside that folder: "gta6-purple-mclaren.mp4" and "gta6-purple-mclaren.jpg" (a variant tag only when a batch has several).
func finalFileName(_ src: String, _ proj: String, _ f: Finals) -> String {
    let ns = src as NSString
    let parent = ns.deletingLastPathComponent, parentName = (parent as NSString).lastPathComponent
    let stem = (ns.lastPathComponent as NSString).deletingPathExtension, ext = ns.pathExtension
    func sameParent(_ a: [String]) -> Int { a.filter { ($0 as NSString).deletingLastPathComponent == parent }.count }
    let several = sameParent(f.videos) > 1 || sameParent(f.covers) > 1
    let base = (plainDirs.contains(parentName) || parent == proj) ? tidyName(stem) : tidyName(parentName)
    return (several ? base + "-" + stem : base) + "." + ext
}

/// Copies the finals to ~/Desktop/Code Beacon Finals/<readable name>/ and checks every copy. Returns an error text, or nil when all is safe.
func saveFinals(_ proj: String, _ f: Finals) -> String? {
    let fm = FileManager.default
    let root = NSHomeDirectory() + "/Desktop/Code Beacon Finals/" + finalsName(proj, f)
    do { try fm.createDirectory(atPath: root, withIntermediateDirectories: true) }
    catch { return "couldn't create the Desktop folder (\(error.localizedDescription))" }
    func size(_ p: String) -> UInt64 { ((try? fm.attributesOfItem(atPath: p))?[.size] as? UInt64) ?? 0 }
    for src in f.videos + f.covers {
        let file = (src as NSString).lastPathComponent
        let name = finalFileName(src, proj, f)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var dst = root + "/" + name, n = 2
        while fm.fileExists(atPath: dst) && size(dst) != size(src) { dst = root + "/" + stem + " \(n)." + ext; n += 1 }
        if !fm.fileExists(atPath: dst) {
            do { try fm.copyItem(atPath: src, toPath: dst) } catch { return "couldn't copy \(file) (\(error.localizedDescription))" }
        }
        if size(dst) != size(src) || size(src) == 0 { return "the copy of \(file) didn't match the original" }
    }
    return nil
}

func sizeStr(_ kb: Int) -> String {
    let b = Double(kb) * 1024
    if b >= 1e12 { return String(format: "%.2f TB", b / 1e12) }
    if b >= 1e9 { return String(format: b >= 1e10 ? "%.0f GB" : "%.1f GB", b / 1e9) }
    if b >= 1e6 { return String(format: "%.0f MB", b / 1e6) }
    return String(format: "%.0f KB", b / 1e3)
}

/// Sizes of everything directly inside `path` → [(path, kilobytes)], plus the folder itself as a last row.
/// (`du -d 1` lists sub-folders and the total; loose files are added from the file system.)
func runDU(_ path: String) -> [(String, Int)] {
    var out = runDUDirs(path)
    let fm = FileManager.default
    let listed = Set(out.map { $0.0 })
    for n in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
        let full = path + "/" + n
        if listed.contains(full) { continue }
        let u = URL(fileURLWithPath: full)
        guard let v = try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isDirectoryKey]), v.isDirectory != true else { continue }
        out.append((full, ((v.totalFileAllocatedSize ?? 0) + 1023) / 1024))
    }
    return out
}

func runDUDirs(_ path: String) -> [(String, Int)] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
    p.arguments = ["-k", "-d", "1", path]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    var out: [(String, Int)] = []
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        guard let tab = line.firstIndex(of: "\t"), let kb = Int(line[..<tab]) else { continue }
        out.append((String(line[line.index(after: tab)...]), kb))
    }
    return out
}

/// The folder that holds the user's projects. Override with:  defaults write CodeBeacon projectsRoot "/path"
/// Otherwise: the closest common parent of the folders their Claude Code chats use.
func detectProjectsRoot() -> String {
    if let o = UserDefaults.standard.string(forKey: "projectsRoot"), !o.isEmpty {
        return ((o as NSString).expandingTildeInPath as NSString).standardizingPath
    }
    let base = NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"
    let fm = FileManager.default
    var cwds: [String] = []
    for a in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
        for b in (try? fm.contentsOfDirectory(atPath: "\(base)/\(a)")) ?? [] {
            let dir = "\(base)/\(a)/\(b)"
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("local_") && f.hasSuffix(".json") {
                guard let data = fm.contents(atPath: "\(dir)/\(f)"),
                      let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (d["isArchived"] as? Bool) != true, let cwd = d["cwd"] as? String,
                      cwd.hasPrefix(NSHomeDirectory() + "/"), cwd != NSHomeDirectory() else { continue }
                cwds.append(cwd)
            }
        }
    }
    func comps(_ p: String) -> [String] { p.split(separator: "/").map(String.init) }
    // biggest group sharing the same first three folders (/Users/name/Something)
    let groups = Dictionary(grouping: cwds, by: { comps($0).prefix(3).joined(separator: "/") })
    guard let best = groups.max(by: { $0.value.count < $1.value.count })?.value else { return NSHomeDirectory() + "/Documents" }
    var common = comps(best[0])
    for c in best.dropFirst() {
        let cc = comps(c)
        var n = 0
        while n < common.count && n < cc.count && common[n] == cc[n] { n += 1 }
        common = Array(common.prefix(n))
    }
    return "/" + common.joined(separator: "/")
}

struct ChatDir: Identifiable {
    let id: String
    let title: String
    let cwd: String
    let activity: Double
    var cli = ""
}

/// Top-level project folders a chat actually worked in (from the file paths in its transcript).
func touchedTops(_ cli: String, root: String) -> [String] {
    guard let path = findTranscript(cli), let fh = FileHandle(forReadingAtPath: path) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    let n = min(size, 40_000_000)
    try? fh.seek(toOffset: size - n)
    guard let data = try? fh.read(upToCount: Int(n)) else { return [] }
    let str = String(decoding: data, as: UTF8.self)
    guard let re = try? NSRegularExpression(pattern: "\"(?:file_path|notebook_path)\"\\s*:\\s*\"" + NSRegularExpression.escapedPattern(for: root + "/") + "([^/\"\\\\ ]+)/") else { return [] }
    var counts: [String: Int] = [:]
    let ns = str as NSString
    re.enumerateMatches(in: str, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
        guard let r = m?.range(at: 1) else { return }
        counts[ns.substring(with: r), default: 0] += 1
    }
    var isDir: ObjCBool = false
    return counts.filter { $0.value >= 3 && FileManager.default.fileExists(atPath: root + "/" + $0.key, isDirectory: &isDir) && isDir.boolValue }
        .sorted { $0.value > $1.value }.prefix(3).map { $0.key }
}

func duSize(_ path: String) -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
    p.arguments = ["-sk", path]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return 0 }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Int(String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == "\t" || $0 == " " }).first ?? "") ?? 0
}

func entries(from rows: [(String, Int)], excluding root: String) -> [Entry] {
    let fm = FileManager.default
    return rows.filter { $0.0 != root }.map { r in
        var d: ObjCBool = false
        fm.fileExists(atPath: r.0, isDirectory: &d)
        return Entry(path: r.0, kb: r.1, isDir: d.boolValue)
    }.sorted { $0.kb > $1.kb }
}

let junkNames: Set<String> = ["node_modules", ".next", "dist", "build", "out", "__pycache__", ".cache", "cache", ".venv", "venv",
                              "tmp", "temp", ".turbo", ".parcel-cache", "renders", "render", "output", "outputs", "frames",
                              "_backups", "backup", "backups", "old", "trash", "downloads", "dl"]
let mediaExts: Set<String> = ["mp4", "mov", "mkv", "avi", "wav", "aif", "aiff", "mp3", "m4a", "zip", "gz", "tar", "dmg", "webm", "gif"]

/// A hint that something is probably safe to delete (never automatic, just a nudge).
func hint(_ e: Entry) -> String? {
    let n = e.name.lowercased()
    if junkNames.contains(n) { return "Cache / build" }
    for w in ["render", "export", "tmp", "temp", "copy", "backup", "old", "draft", "test", "preview", "frames"] where n.contains(w) { return "Likely leftover" }
    if !e.isDir, mediaExts.contains((n as NSString).pathExtension) { return "Render / archive" }
    return nil
}

private var freeDiskCache: (Date, Double?) = (.distantPast, nil)
func freeDiskGB() -> Double? {
    if Date().timeIntervalSince(freeDiskCache.0) < 30 { return freeDiskCache.1 }     // the panel redraws often; ask the disk twice a minute
    let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    let r = v?.volumeAvailableCapacityForImportantUsage.map { Double($0) / 1e9 }
    freeDiskCache = (Date(), r)
    return r
}

// MARK: - Smart clean (remove test renders, keep finals)

struct Cand: Identifiable {
    let path: String
    let kb: Int
    let isDir: Bool
    let reason: String
    var on: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

struct Plan {
    var items: [Cand]
    var keeps: [Entry]
    var keepCount: Int
    var keepKB: Int
    var onKB: Int { items.filter { $0.on }.reduce(0) { $0 + $1.kb } }
    var onCount: Int { items.filter { $0.on }.count }
}

func stemOf(_ file: String) -> String {
    var s = (file as NSString).deletingPathExtension.lowercased()
    let pats = ["[-_ ]?v\\d+$", "[-_ ]?(test|draft|preview|final|wip|copy|old|fixed)\\d*$", "\\s*\\(\\d+\\)$"]
    var changed = true
    while changed {
        changed = false
        for p in pats {
            if let r = s.range(of: p, options: .regularExpression), r.lowerBound != s.startIndex { s.removeSubrange(r); changed = true }
        }
    }
    return s
}

/// Finds test renders and build junk inside a project, and the finals it will keep.
func buildPlan(_ proj: String) -> Plan {
    let fm = FileManager.default
    let junkDirs: Set<String> = ["node_modules", ".next", ".turbo", ".parcel-cache", "__pycache__", ".cache", "frames", "tmp", "temp", ".venv", "venv"]
    let vid: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v"]
    let testWords = ["test", "tmp", "temp", "draft", "preview", "sample", "wip", "scratch", "old", "attempt", "backup", "copy"]
    func isTest(_ s: String) -> Bool { let l = s.lowercased(); return testWords.contains { l.contains($0) } }
    var cands: [Cand] = []
    var vids: [(path: String, kb: Int, mod: Date, rel: String)] = []
    let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
    guard let en = fm.enumerator(at: URL(fileURLWithPath: proj), includingPropertiesForKeys: keys, options: []) else { return Plan(items: [], keeps: [], keepCount: 0, keepKB: 0) }
    while let u = en.nextObject() as? URL {
        let name = u.lastPathComponent
        let v = try? u.resourceValues(forKeys: Set(keys))
        if v?.isDirectory == true {
            if name == ".git" { en.skipDescendants(); continue }
            if junkDirs.contains(name.lowercased()) {
                en.skipDescendants()
                let kb = runDUDirs(u.path).first { $0.0 == u.path }?.1 ?? 0
                if kb > 20_000 { cands.append(Cand(path: u.path, kb: kb, isDir: true, reason: "cache / build folder, can be regenerated", on: true)) }
                continue
            }
            // a folder that is mostly numbered images (f0001.png, frame_0002.jpg…) is a frame dump
            // made while building the video: intermediate, and can be re-extracted from the source
            let imgExt: Set<String> = ["png", "jpg", "jpeg", "exr", "tif", "tiff", "bmp", "webp", "dpx"]
            let names = (try? fm.contentsOfDirectory(atPath: u.path)) ?? []
            if names.count >= 20 {
                let numbered = names.filter { n in
                    let ns = n as NSString
                    guard imgExt.contains(ns.pathExtension.lowercased()) else { return false }
                    return ns.deletingPathExtension.last?.isNumber == true
                }.count
                if Double(numbered) >= Double(names.count) * 0.9 {
                    en.skipDescendants()
                    let mod = v?.contentModificationDate ?? .distantPast
                    let kb = runDUDirs(u.path).first { $0.0 == u.path }?.1 ?? 0
                    if kb > 20_000 && mod < Date().addingTimeInterval(-7200) {
                        let l = name.lowercased()
                        let rel = String(u.path.dropFirst(proj.count + 1)).lowercased()
                        let parts = rel.split(separator: "/").map(String.init)
                        let superseded = ["old", "bad", "backup", "copy", "test", "tmp", "temp", "draft"].contains { l.contains($0) }
                        let deliver = ["final", "export", "deliver", "release", "upload"].contains { l.contains($0) } || parts.contains("out") || parts.contains("output")
                        // frames kept where a build reads them (Remotion public/, capture, raw, assets) are inputs, not leftovers
                        let inputDirs: Set<String> = ["public", "capture", "cap", "assets", "static", "raw", "src", "source", "sources", "input", "inputs", "img", "images", "photos", "pictures", "gallery"]
                        let isInput = !superseded && parts.contains { inputDirs.contains($0) || $0.hasSuffix("-raw") || $0.hasSuffix("-site") }
                        let on = !deliver && !isInput
                        let why = isInput ? "input frames the reel/site build reads, re-capture needed to re-render"
                                : deliver ? "numbered frames, might be an export, check first"
                                : superseded ? "numbered frames from an old/test take"
                                : "\(numbered) numbered frames, intermediate (re-extractable from the source video)"
                        cands.append(Cand(path: u.path, kb: kb, isDir: true, reason: why, on: on))
                    }
                    continue
                }
            }
            continue
        }
        guard vid.contains(u.pathExtension.lowercased()) else { continue }
        let kb = ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024
        if kb < 5_000 { continue }
        let rel = String(u.path.dropFirst(proj.count + 1))
        vids.append((u.path, kb, v?.contentModificationDate ?? .distantPast, rel))
    }
    var keep: [(path: String, kb: Int, mod: Date, rel: String)] = []
    var flagged: [Cand] = []
    var groups: [String: [(path: String, kb: Int, mod: Date, rel: String)]] = [:]
    let recent = Date().addingTimeInterval(-7200)
    for f in vids {
        let name = (f.path as NSString).lastPathComponent
        let dirParts = (f.rel as NSString).deletingLastPathComponent
        if f.mod > recent { keep.append(f); continue }                       // touched in the last 2h: leave alone
        if name.lowercased().contains("final") && !isTest(dirParts) { groups[(f.path as NSString).deletingLastPathComponent + "|" + stemOf(name), default: []].append(f); continue }
        if isTest(dirParts) { flagged.append(Cand(path: f.path, kb: f.kb, isDir: false, reason: "inside a test / temp folder", on: true)); continue }
        groups[(f.path as NSString).deletingLastPathComponent + "|" + stemOf(name), default: []].append(f)
    }
    var singlesTest: [Cand] = []
    for (_, g) in groups {
        if g.count == 1 {
            let f = g[0], name = (f.path as NSString).lastPathComponent
            if isTest(name) && !name.lowercased().contains("final") { singlesTest.append(Cand(path: f.path, kb: f.kb, isDir: false, reason: "test render (name)", on: true)) }
            else { keep.append(f) }
            continue
        }
        let finals = g.filter { ($0.path as NSString).lastPathComponent.lowercased().contains("final") }
        let k = (finals.isEmpty ? g : finals).max { $0.mod < $1.mod }!
        keep.append(k)
        for f in g where f.path != k.path {
            flagged.append(Cand(path: f.path, kb: f.kb, isDir: false, reason: "older take, keeping \((k.path as NSString).lastPathComponent)", on: true))
        }
    }
    // a lone test-named render is only flagged when something else in the project is being kept
    if !keep.isEmpty { flagged += singlesTest }
    else { for c in singlesTest { if let f = vids.first(where: { $0.path == c.path }) { keep.append(f) } } }
    let all = (cands + flagged).sorted { $0.kb > $1.kb }
    let ks = keep.sorted { $0.kb > $1.kb }
    return Plan(items: Array(all.prefix(80)),
                keeps: ks.prefix(12).map { Entry(path: $0.path, kb: $0.kb, isDir: false) },
                keepCount: ks.count, keepKB: ks.reduce(0) { $0 + $1.kb })
}

// MARK: - Purge (choose what kinds of leftovers to remove; finals and source are always kept)

enum PurgeKind: String, CaseIterable, Identifiable {
    case testVideos, olderVideos, intermediates, oldAudio, testImages, frames, duplicates, rawVideo, rawAudio, cache, finished
    var id: String { rawValue }
    var title: String {
        switch self {
        case .finished: return "Finished projects (media only)"
        case .testVideos: return "Test videos"
        case .olderVideos: return "Older versions"
        case .intermediates: return "Intermediate renders"
        case .oldAudio: return "Test & old audio"
        case .testImages: return "Test images"
        case .frames: return "Frame dumps"
        case .duplicates: return "Duplicate files"
        case .cache: return "Caches & build folders"
        case .rawVideo: return "Raw video"
        case .rawAudio: return "Raw audio"
        }
    }
    var blurb: String {
        switch self {
        case .finished: return "Videos, audio, images and build folders of projects that are done. Scripts, code and documents stay. The final render and cover are saved to Desktop › Code Beacon Finals first."
        case .testVideos: return "Drafts, previews and samples rendered along the way."
        case .olderVideos: return "Earlier cuts (v1, voice-only…) once a newer or final render exists."
        case .intermediates: return "Renders left by build tools that the final was made from."
        case .oldAudio: return "Test takes and earlier versions of voice or music files."
        case .testImages: return "Check frames, previews, contact sheets and study screenshots."
        case .frames: return "Folders of numbered stills that can be pulled from the video again."
        case .duplicates: return "Identical copies. The one in your delivery folder is kept."
        case .cache: return "node_modules, build output and other things that rebuild themselves."
        case .rawVideo: return "Downloaded and source footage the final was made from."
        case .rawAudio: return "Voice takes, music and stems used in the mix."
        }
    }
    var symbol: String {
        switch self {
        case .finished: return "checkmark.seal"
        case .testVideos: return "film"
        case .olderVideos: return "clock.arrow.circlepath"
        case .intermediates: return "gearshape.2"
        case .oldAudio: return "waveform.badge.minus"
        case .testImages: return "photo"
        case .frames: return "rectangle.stack"
        case .duplicates: return "doc.on.doc"
        case .cache: return "shippingbox"
        case .rawVideo: return "video"
        case .rawAudio: return "waveform"
        }
    }
    /// Part of the Quick clean preset: leftovers that can be rebuilt or are superseded.
    var quick: Bool { switch self { case .rawVideo, .rawAudio, .finished: return false; default: return true } }
    /// The warning tag shown next to the title, if any.
    var warning: String? {
        switch self {
        case .rawVideo, .rawAudio: return "can't be re-created"
        case .finished: return "keeps scripts and code"
        default: return nil
        }
    }
    var careful: Bool { self == .rawVideo || self == .rawAudio }
    /// Ticked in "What should Purge look for?" until the user changes it: old and test media only.
    var onByDefault: Bool { switch self { case .rawVideo, .rawAudio, .cache, .finished: return false; default: return true } }
}

/// How the kinds are grouped on the first screen of the Purge window.
let purgeGroups: [(title: String, note: String, kinds: [PurgeKind])] = [
    ("Video", "", [.testVideos, .olderVideos, .intermediates]),
    ("Audio", "", [.oldAudio]),
    ("Images & copies", "", [.testImages, .frames, .duplicates]),
    ("Off unless you turn them on", "These can be needed again.", [.rawVideo, .rawAudio, .cache, .finished]),
]

struct PurgeItem: Identifiable {
    let path: String
    let kb: Int
    let isDir: Bool
    let kind: PurgeKind
    let project: String      // the folder that was scanned
    let why: String
    var on: Bool
    var sweep = false        // a finished project: only its media is cleared, the rest of the folder stays
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var rel: String { path.hasPrefix(project + "/") ? String(path.dropFirst(project.count + 1)) : path }
}

struct PurgeKeep: Identifiable {
    let path: String
    let kb: Int
    let isCover: Bool
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
}

struct PurgeScan {
    var items: [PurgeItem] = []
    var keeps: [PurgeKeep] = []
    var units: [String] = []          // each project/sub-project root that has finals, for the optional backup
    var busy: [String] = []           // folders skipped because a render or process is running in them
}

func sha256File(_ path: String) -> String? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    var h = SHA256()
    while let d = try? fh.read(upToCount: 4 << 20), !d.isEmpty { h.update(data: d) }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: - What Claude worked on

/// Which folders and files Claude has actually touched, read from the chat transcripts. Purge only ever lists these,
/// so your own footage that happens to sit in a project folder is never offered.
struct ClaudeIndex {
    var pairs: [String: [String]] = [:]      // top-level folder -> second-level names Claude's chats mention (all lowercased)
    var epoch = Date.distantPast             // the day of the first Claude chat: nothing older was made with Claude
    var chats = 0
    func related(_ path: String, root: String, created: Date) -> Bool {
        guard created >= epoch, path.hasPrefix(root + "/") else { return false }
        let comps = path.dropFirst(root.count + 1).split(separator: "/", maxSplits: 2).map { String($0).lowercased() }
        guard comps.count >= 2, let list = pairs[comps[0]] else { return false }
        return list.contains { $0 == comps[1] || $0.hasPrefix(comps[1] + " ") }
    }
}

/// Every "<root>/<folder>/<name>" that appears in one transcript, found with a fast byte search.
func claudePairs(file: String, root: String) -> Set<String> {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .alwaysMapped) else { return [] }
    let needle = Array((root + "/").utf8)
    let stop: Set<UInt8> = [0x22, 0x5c, 0x27, 0x3c, 0x3e, 0x7c, 0x60, 0x29, 0x3b, 0x26, 0x0a, 0x0d, 0x09, 0x7d, 0x5d, 0x00]
    var out = Set<String>()
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let base = raw.baseAddress else { return }
        let n = raw.count
        var off = 0
        needle.withUnsafeBytes { nb in
            while off < n, let hit = memmem(base + off, n - off, nb.baseAddress!, needle.count) {
                let pos = base.distance(to: UnsafeRawPointer(hit)) + needle.count
                var bytes: [UInt8] = []
                var i = pos
                while i < n, bytes.count < 160, !stop.contains(raw[i]) { bytes.append(raw[i]); i += 1 }
                if let str = String(bytes: bytes, encoding: .utf8) {
                    let parts = str.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                    if parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty { out.insert((parts[0] + "/" + parts[1]).lowercased()) }
                }
                off = pos
            }
        }
    }
    return out
}

/// Builds (and caches, per transcript) the index of what Claude has worked on under `root`.
func buildClaudeIndex(root: String) -> ClaudeIndex {
    let fm = FileManager.default
    let base = NSHomeDirectory() + "/.claude/projects"
    let cachePath = NSHomeDirectory() + "/Library/Application Support/CodeBeacon/claude-index.json"
    var cache: [String: [String: Any]] = [:]
    if let d = try? Data(contentsOf: URL(fileURLWithPath: cachePath)), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       (j["root"] as? String) == root, let f = j["files"] as? [String: [String: Any]] { cache = f }
    var idx = ClaudeIndex(), all = Set<String>(), fresh: [String: [String: Any]] = [:]
    var earliest = Date()
    for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
        for f in (try? fm.contentsOfDirectory(atPath: base + "/" + d)) ?? [] where f.hasSuffix(".jsonl") {
            let path = base + "/" + d + "/" + f
            guard let at = try? fm.attributesOfItem(atPath: path) else { continue }
            let size = (at[.size] as? UInt64) ?? 0, mtime = ((at[.modificationDate] as? Date) ?? .distantPast).timeIntervalSince1970
            if let c = at[.creationDate] as? Date, c < earliest { earliest = c }
            idx.chats += 1
            var pairs: [String]
            if let c = cache[path], (c["size"] as? UInt64) == size || (c["size"] as? Int).map({ UInt64($0) }) == size,
               (c["mtime"] as? Double) == mtime, let p = c["pairs"] as? [String] { pairs = p }
            else { pairs = Array(claudePairs(file: path, root: root)) }
            fresh[path] = ["size": size, "mtime": mtime, "pairs": pairs]
            all.formUnion(pairs)
        }
    }
    for p in all {
        let parts = p.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2 { idx.pairs[parts[0], default: []].append(parts[1]) }
    }
    idx.epoch = earliest.addingTimeInterval(-86400)
    try? fm.createDirectory(atPath: (cachePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    if let d = try? JSONSerialization.data(withJSONObject: ["root": root, "files": fresh]) { try? d.write(to: URL(fileURLWithPath: cachePath)) }
    return idx
}

/// Names Claude's chats mention inside a folder like ~/Desktop (lowercased, with whatever followed the name on that line).
func claudeMentions(dirFragment: String) -> [String] {
    let fm = FileManager.default
    let base = NSHomeDirectory() + "/.claude/projects"
    let needle = Array(dirFragment.utf8)
    let stop: Set<UInt8> = [0x22, 0x5c, 0x27, 0x3c, 0x3e, 0x7c, 0x60, 0x3b, 0x26, 0x0a, 0x0d, 0x09, 0x7d, 0x5d, 0x00]
    var out = Set<String>()
    for d in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
        for f in (try? fm.contentsOfDirectory(atPath: base + "/" + d)) ?? [] where f.hasSuffix(".jsonl") {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: base + "/" + d + "/" + f), options: .alwaysMapped) else { continue }
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let b = raw.baseAddress else { return }
                let n = raw.count; var off = 0
                needle.withUnsafeBytes { nb in
                    while off < n, let hit = memmem(b + off, n - off, nb.baseAddress!, needle.count) {
                        let pos = b.distance(to: UnsafeRawPointer(hit)) + needle.count
                        var bytes: [UInt8] = []; var i = pos
                        while i < n, bytes.count < 120, !stop.contains(raw[i]) { bytes.append(raw[i]); i += 1 }
                        if let str = String(bytes: bytes, encoding: .utf8), !str.isEmpty { out.insert(str.lowercased()) }
                        off = pos
                    }
                }
            }
        }
    }
    return Array(out)
}

/// Finished videos Claude delivered to Desktop / Downloads (v1, v2 … v8): keeps the final or newest, lists the earlier cuts.
/// Only files whose exact name appears in a Claude chat are considered, so your own videos there are never listed.
func scanDelivered(live: String) -> PurgeScan {
    let fm = FileManager.default
    let vidExt: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]
    let recent = Date().addingTimeInterval(-7200)
    var items: [PurgeItem] = [], keeps: [PurgeKeep] = []
    for dirName in ["Desktop", "Downloads"] {
        let dir = NSHomeDirectory() + "/" + dirName
        let mentions = claudeMentions(dirFragment: "/" + dirName + "/")
        if mentions.isEmpty { continue }
        typealias F = (path: String, name: String, kb: Int, mod: Date, ext: String)
        var files: [F] = []
        for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !n.hasPrefix(".") {
            let ext = (n as NSString).pathExtension.lowercased()
            guard vidExt.contains(ext) else { continue }
            let low = n.lowercased()
            guard mentions.contains(where: { $0 == low || $0.hasPrefix(low) || $0.hasPrefix(low.replacingOccurrences(of: " ", with: "\\ ")) }) else { continue }
            let path = dir + "/" + n
            guard let at = try? fm.attributesOfItem(atPath: path) else { continue }
            let bytes = (at[.size] as? UInt64) ?? 0
            files.append((path, n, Int(bytes / 1024), (at[.modificationDate] as? Date) ?? .distantPast, ext))
        }
        var fam: [String: [F]] = [:]
        for f in files where f.kb >= 1000 { fam[stemOf(f.name) + "|" + f.ext, default: []].append(f) }
        func ver(_ n: String) -> Int {
            let s = (n as NSString).deletingPathExtension.lowercased()
            guard let r = s.range(of: "v(\\d+)$", options: .regularExpression) else { return -1 }
            return Int(s[r].dropFirst()) ?? -1
        }
        for (_, g) in fam where g.count > 1 {
            let best = g.first { hasWord(($0.name as NSString).deletingPathExtension, ["final"]) }
                ?? g.max { (ver($0.name), $0.mod) < (ver($1.name), $1.mod) }!
            keeps.append(PurgeKeep(path: best.path, kb: best.kb, isCover: false))
            for f in g where f.path != best.path && (f.mod <= recent || f.mod < best.mod) {   // a newer cut exists, so this one is superseded even if made tonight
                items.append(PurgeItem(path: f.path, kb: f.kb, isDir: false, kind: .olderVideos, project: dir, why: "older version, keeping \(best.name)", on: true))
            }
        }
    }
    return PurgeScan(items: items.sorted { $0.kb > $1.kb }, keeps: keeps, units: [], busy: [])
}

/// Whole-word match, so "test" flags "test-render" and "tests" but not "latest" or "contest".
func hasWord(_ s: String, _ words: [String]) -> Bool {
    for tok in s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
        let t = String(tok).trimmingCharacters(in: .decimalDigits)
        for w in words where t == w || t == w + "s" || t == w + "ing" || t == w + "ed" { return true }
    }
    return false
}

/// For very large files: size plus three 4 MB samples (start, middle, end). Fast, and good enough to say "looks identical".
func sampleHash(_ path: String, _ bytes: Int) -> String? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    var h = SHA256()
    h.update(data: Data("\(bytes)".utf8))
    for off in [0, max(0, bytes / 2 - 2 << 20), max(0, bytes - 4 << 20)] {
        try? fh.seek(toOffset: UInt64(off))
        if let d = try? fh.read(upToCount: 4 << 20) { h.update(data: d) }
    }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Looks through one folder (a project, or an umbrella of projects) and sorts every leftover into a kind.
/// Never flags: finals and covers, anything changed in the last 2 hours, code, documents, or site/app assets.
func scanPurge(_ proj: String, live: String, index: ClaudeIndex? = nil, root: String = "", active: [String] = [], want: Set<PurgeKind> = Set(PurgeKind.allCases)) -> PurgeScan {
    let fm = FileManager.default
    let vidExt: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm"]
    let audExt: Set<String> = ["wav", "aif", "aiff", "flac", "m4a", "aac", "mp3", "ogg", "caf"]
    let imgExt: Set<String> = ["png", "jpg", "jpeg", "webp", "tif", "tiff", "bmp", "heic"]
    let junkDirs: Set<String> = ["node_modules", ".next", ".turbo", ".parcel-cache", "__pycache__", ".cache", ".venv", "venv", "tmp", "temp"]
    let testWords = ["test", "tmp", "temp", "draft", "preview", "wip", "scratch", "old", "attempt", "backup", "copy", "check"]
    let imgTestWords = ["check", "test", "preview", "draft", "tmp", "temp", "compare", "contact", "mock", "wip", "scratch", "diff"]
    let imgTestDirs: Set<String> = ["study", "tmp", "temp", "preview", "previews", "scratch", "review", "checks"]
    let rawDirs: Set<String> = ["download", "downloads", "raw", "source", "sources", "input", "inputs", "footage", "capture", "captures", "dl", "reference", "references", "stems", "voice", "voices", "takes"]
    let renderDirs: Set<String> = ["out", "output", "outputs", "export", "exports", "render", "renders"]
    let codeExt: Set<String> = ["py", "js", "mjs", "ts", "tsx", "jsx", "sh", "swift", "md", "html", "css", "php"]
    let assetDirs: Set<String> = ["public", "assets", "static", "src", "img", "images", "photos", "pictures", "gallery", "icons", "fonts"]
    let inputDirs: Set<String> = ["public", "capture", "cap", "assets", "static", "raw", "src", "source", "sources", "input", "inputs", "img", "images", "photos", "pictures", "gallery"]
    let recent = Date().addingTimeInterval(-7200)

    // units: each sub-project of an umbrella folder (reel-xxx/ with out, batch, remotion…), or the folder itself
    var units: [String] = []
    let marks = ["out", "batch", "remotion"]
    if !marks.contains(where: { fm.fileExists(atPath: proj + "/" + $0) }) {            // an umbrella, not a project itself
        for n in (try? fm.contentsOfDirectory(atPath: proj)) ?? [] where !n.hasPrefix(".") {
            let p = proj + "/" + n
            if marks.contains(where: { fm.fileExists(atPath: p + "/" + $0) }) { units.append(p) }
        }
    }
    if units.isEmpty { units = [proj] }
    var finalsByUnit: [String: Finals] = [:]
    var protected = Set<String>()
    var keeps: [PurgeKeep] = []
    var finalUnits: [String] = []
    for u in units {
        let f = findFinals(u)
        finalsByUnit[u] = f
        if !f.isEmpty { finalUnits.append(u) }
        for p in f.videos + f.covers where protected.insert(p).inserted {
            let kb = (((try? fm.attributesOfItem(atPath: p))?[.size] as? UInt64).map { Int($0 / 1024) }) ?? 0
            keeps.append(PurgeKeep(path: p, kb: kb, isCover: f.covers.contains(p)))
        }
    }
    func unitOf(_ path: String) -> String { units.first { path.hasPrefix($0 + "/") } ?? proj }
    func unitHasFinal(_ path: String) -> Bool { !(finalsByUnit[unitOf(path)]?.isEmpty ?? true) }
    /// Finals that came from a delivery (batch) folder mean everything in out/ was a step on the way there.
    func unitDelivered(_ path: String) -> Bool { finalsByUnit[unitOf(path)]?.basis == "the delivery batch" }

    let keys: [URLResourceKey] = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
    guard let en = fm.enumerator(at: URL(fileURLWithPath: proj), includingPropertiesForKeys: keys, options: []) else { return PurgeScan() }
    /// Only things Claude made or worked on are ever listed.
    func claudeMade(_ path: String, _ created: Date?) -> Bool { index == nil || index!.related(path, root: root, created: created ?? .distantPast) }
    typealias F = (path: String, rel: String, parts: [String], name: String, kb: Int, bytes: Int, mod: Date, ext: String)
    var files: [F] = []
    var childKB: [String: Int] = [:]                 // size of each immediate sub-folder, to spot finished sub-projects
    var items: [PurgeItem] = []
    func add(_ path: String, _ kb: Int, _ isDir: Bool, _ kind: PurgeKind, _ why: String) {
        items.append(PurgeItem(path: path, kb: kb, isDir: isDir, kind: kind, project: proj, why: why, on: kind != .rawVideo && kind != .rawAudio && kind != .finished))
    }
    while let u = en.nextObject() as? URL {
        let name = u.lastPathComponent, lname = name.lowercased()
        let v = try? u.resourceValues(forKeys: Set(keys))
        let rel = String(u.path.dropFirst(proj.count + 1))
        let parts = rel.lowercased().split(separator: "/").dropLast().map(String.init)
        if v?.isDirectory == true {
            if name == ".git" { en.skipDescendants(); continue }
            let mod = v?.contentModificationDate ?? .distantPast
            // build caches and Python virtual environments (any folder with a pyvenv.cfg, whatever it is called)
            let isVenv = lname.hasPrefix(".venv") || lname.hasPrefix("venv") || fm.fileExists(atPath: u.path + "/pyvenv.cfg")
            if junkDirs.contains(lname) || isVenv {
                en.skipDescendants()
                if mod < recent && claudeMade(u.path, v?.creationDate) {
                    let kb = runDUDirs(u.path).first { $0.0 == u.path }?.1 ?? 0
                    if kb > 20_000 { add(u.path, kb, true, .cache, isVenv ? "Python environment, reinstalls with pip" : "rebuilds itself") }
                }
                continue
            }
            // a folder that is mostly numbered images is a frame dump (unless something builds from it)
            let names = (try? fm.contentsOfDirectory(atPath: u.path)) ?? []
            if names.count >= 20 {
                let numbered = names.filter { n in
                    let ns = n as NSString
                    return imgExt.contains(ns.pathExtension.lowercased()) && ns.deletingPathExtension.last?.isNumber == true
                }.count
                if Double(numbered) >= Double(names.count) * 0.9 && !names.contains(where: { codeExt.contains(($0 as NSString).pathExtension.lowercased()) }) {
                    en.skipDescendants()
                    let kb = runDUDirs(u.path).first { $0.0 == u.path }?.1 ?? 0
                    let superseded = ["old", "bad", "backup", "copy", "test", "tmp", "temp", "draft"].contains { lname.contains($0) }
                    let isInput = !superseded && (parts + [lname]).contains { inputDirs.contains($0) || $0.hasSuffix("-raw") || $0.hasSuffix("-site") }
                    let deliver = ["final", "export", "deliver", "release", "upload"].contains { lname.contains($0) } || (parts + [lname]).contains("out")
                    if kb > 20_000 && mod < recent && !isInput && !deliver && claudeMade(u.path, v?.creationDate) { add(u.path, kb, true, .frames, "\(numbered) numbered frames") }
                    continue
                }
            }
            continue
        }
        let ext = u.pathExtension.lowercased()
        if let slash = rel.firstIndex(of: "/") { childKB[String(rel[..<slash]), default: 0] += ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024 }
        guard vidExt.contains(ext) || audExt.contains(ext) || imgExt.contains(ext) else { continue }
        if !claudeMade(u.path, v?.creationDate) { continue }                 // not Claude's: never listed, never hashed
        let kb = ((v?.totalFileAllocatedSize ?? 0) + 1023) / 1024
        files.append((u.path, rel, parts, lname, kb, v?.fileSize ?? 0, v?.contentModificationDate ?? .distantPast, ext))
    }

    // 1. identical copies: group same-size media files and compare their content
    var dupReason: [String: String] = [:]
    let cand = files.filter { f in
        f.bytes >= 1_000_000 && (!imgExt.contains(f.ext) || !(f.parts.contains { assetDirs.contains($0) || inputDirs.contains($0) || $0.hasSuffix("-site") || $0.hasSuffix("-raw") }))
    }
    var bySize: [Int: [F]] = [:]
    for f in cand { bySize[f.bytes, default: []].append(f) }
    for (_, g) in bySize where g.count > 1 && want.contains(.duplicates) {
        var byHash: [String: [F]] = [:]
        for f in g { if let h = (f.bytes > 200_000_000 ? sampleHash(f.path, f.bytes) : sha256File(f.path)) { byHash[h, default: []].append(f) } }
        for (_, same) in byHash where same.count > 1 {
            // keep: a protected final, else the copy in a delivery (batch) folder, else the shortest path
            let keeper = same.first { protected.contains($0.path) } ?? same.first { $0.parts.contains("batch") }
                ?? same.min { $0.rel.count < $1.rel.count }!
            for f in same where f.path != keeper.path && !protected.contains(f.path) {
                dupReason[f.path] = "identical to \((keeper.path as NSString).lastPathComponent)" + (f.bytes > 200_000_000 ? " (matched by sampling)" : "")
            }
        }
    }

    // earlier versions of an audio file in the same folder (voice-v1, voice-v2): keep the final or newest
    var audioOld: [String: String] = [:]
    var audioFam: [String: [F]] = [:]
    for f in files where audExt.contains(f.ext) && !f.parts.contains("batch") {
        audioFam[(f.path as NSString).deletingLastPathComponent + "|" + stemOf(f.name) + "|" + f.ext, default: []].append(f)
    }
    for (_, g) in audioFam where g.count > 1 {
        func ver(_ n: String) -> Int {
            let s = (n as NSString).deletingPathExtension
            guard let r = s.range(of: "v(\\d+)$", options: .regularExpression) else { return -1 }
            return Int(s[r].dropFirst()) ?? -1
        }
        let best = g.first { hasWord(($0.name as NSString).deletingPathExtension, ["final"]) } ?? g.max { (ver($0.name), $0.mod) < (ver($1.name), $1.mod) }!
        for f in g where f.path != best.path { audioOld[f.path] = "older version, keeping \(best.name)" }
    }
    // 2. everything else, in order of trust
    for f in files {
        if protected.contains(f.path) || f.mod > recent { continue }
        if f.parts.contains("batch") { continue }                               // a delivery folder is always kept whole
        let isVid = vidExt.contains(f.ext), isAud = audExt.contains(f.ext), isImg = imgExt.contains(f.ext)
        let stem = (f.name as NSString).deletingPathExtension
        let dirParts = f.parts.enumerated().filter { !($0.offset == 0 && ["test", "tests"].contains($0.element)) }.map { $0.element }
        let testy = hasWord(stem, testWords) || dirParts.contains { hasWord($0, testWords) }
        let nameKeep = hasWord(stem, ["cover", "thumb", "thumbnail", "poster", "final", "logo", "icon"])
        if let why = dupReason[f.path] {
            add(f.path, f.kb, false, .duplicates, why)
            if isImg || f.bytes > 200_000_000, let i = items.indices.last { items[i].on = false }
            continue
        }
        if isVid && f.kb >= 1000 {
            if testy && !nameKeep { add(f.path, f.kb, false, .testVideos, "test / draft in its name or folder"); continue }
            if f.parts.contains("remotion") {
                if f.parts.contains("public") { add(f.path, f.kb, false, .rawVideo, "an input of the Remotion build"); continue }
                add(f.path, f.kb, false, .intermediates, "render left by the build tool"); continue
            }
            if f.parts.contains(where: { rawDirs.contains($0) }) { add(f.path, f.kb, false, .rawVideo, "source / downloaded footage"); continue }
            if f.parts.contains(where: { renderDirs.contains($0) }) && unitDelivered(f.path) {
                add(f.path, f.kb, false, .olderVideos, "the delivered final is kept"); continue
            }
            continue
        }
        if isAud && f.kb >= 500 {
            if testy && !nameKeep { add(f.path, f.kb, false, .oldAudio, "test / draft audio"); continue }
            if let why = audioOld[f.path] { add(f.path, f.kb, false, .oldAudio, why); continue }
            if unitHasFinal(f.path) { add(f.path, f.kb, false, .rawAudio, "used in the mix; the final is kept"); continue }
        }
        if isImg {
            if f.parts.contains(where: { assetDirs.contains($0) || $0.hasSuffix("-site") }) { continue }       // app and site assets are never touched
            let looksTest = hasWord(stem, imgTestWords) || dirParts.contains { imgTestDirs.contains($0) || hasWord($0, imgTestWords) }
            if looksTest && !nameKeep { add(f.path, f.kb, false, .testImages, "check / preview / study image"); continue }
        }
    }
    // version families (same folder, same name apart from v1 / v2 / final / draft): keep the final or newest, flag the rest.
    // A different word in the name (alpha, green, vertical, 4k) is a different deliverable and is left alone.
    var fam: [String: [F]] = [:]
    for f in files where vidExt.contains(f.ext) && f.kb >= 1000 && !f.parts.contains("batch") {
        // same format only: a .mov and an .mp4 of one shot are two deliverables, not versions
        fam[(f.path as NSString).deletingLastPathComponent + "|" + stemOf(f.name) + "|" + f.ext, default: []].append(f)
    }
    let claimedNow = Set(items.map { $0.path })
    for (_, g) in fam where g.count > 1 {
        let best = g.first { protected.contains($0.path) } ?? g.first { hasWord(($0.name as NSString).deletingPathExtension, ["final"]) } ?? g.max { $0.mod < $1.mod }!
        for f in g where f.path != best.path && !protected.contains(f.path) && f.mod <= recent && !claimedNow.contains(f.path) {
            add(f.path, f.kb, false, .olderVideos, "older version, keeping \(best.name)")
        }
    }
    // finished sub-projects: a whole folder with final videos, nothing running on it, no chat working on it, idle for a while
    for (name, kb0) in childKB where want.contains(.finished) && kb0 >= 50_000 && !name.hasPrefix(".") {
        let p = proj + "/" + name
        let created = (try? fm.attributesOfItem(atPath: p))?[.creationDate] as? Date
        guard claudeMade(p, created) else { continue }
        let kb = runDUDirs(p).first { $0.0 == p }?.1 ?? kb0
        guard let fin = assessFinished(p, kb: kb, live: live, activeCLIs: active), fin.done else { continue }
        let f = findFinals(p)
        let sw = sweepMedia(p, includeRaw: false)
        if sw.count == 0 { continue }
        var item = PurgeItem(path: p, kb: sw.kb, isDir: false, kind: .finished, project: proj, why: "\(fin.videos) video\(fin.videos == 1 ? "" : "s"), nothing running. Clears media only" + (f.isEmpty ? "; no final recognised, so none can be saved first" : "; final saved to Desktop first") + (sw.rawKB > 0 ? "; raw footage (\(sizeStr(sw.rawKB))) stays" : ""), on: false)
        item.sweep = true
        items.append(item)
    }
    // skip units where a render or process is running right now
    var busy: [String] = []
    for u in units where u != proj && (live.contains(u + "/") || live.contains(u + " ") || live.contains(u + "\n")) { busy.append(u) }
    if units == [proj] && (live.contains(proj + "/") || live.contains(proj + " ")) { busy.append(proj) }
    if !busy.isEmpty { items.removeAll { it in busy.contains { it.path.hasPrefix($0 + "/") || it.path == $0 } } }
    items.removeAll { !want.contains($0.kind) }
    items.sort { $0.kb > $1.kb }
    return PurgeScan(items: items, keeps: keeps.sorted { $0.kb > $1.kb }, units: finalUnits, busy: busy)
}

/// Everything the Purge window needs: what was found, what is selected, and doing the work.
final class PurgeModel: ObservableObject {
    enum Phase { case setup, scanning, review, purging, done }
    @Published var phase: Phase = .setup
    @Published var want: Set<PurgeKind> = PurgeModel.savedTypes()
    @Published var status = "Looking through your folders…"
    @Published var items: [PurgeItem] = []
    @Published var keeps: [PurgeKeep] = []
    @Published var busy: [String] = []
    @Published var units: [String] = []
    @Published var backup = false
    @Published var preset = 0                        // 0 quick, 1 deep, 2 custom
    @Published var expanded: Set<PurgeKind> = []
    @Published var progress = 0.0
    @Published var freedKB = 0
    @Published var trashed = 0
    @Published var failures: [String] = []
    @Published var chatsRead = 0
    let projects: [String]
    let title: String
    let allowedRoot: String
    var onFinished: (() -> Void)?
    private let q = DispatchQueue(label: "purge", qos: .utility)

    init(projects: [String], title: String, allowedRoot: String) {
        self.projects = projects; self.title = title; self.allowedRoot = allowedRoot
    }

    /// The types ticked last time. Whole projects are never remembered: they have to be chosen each time.
    static func savedTypes() -> Set<PurgeKind> {
        guard let a = UserDefaults.standard.stringArray(forKey: "purgeTypes") else { return Set(PurgeKind.allCases.filter { $0.onByDefault }) }
        return Set(a.compactMap { PurgeKind(rawValue: $0) }.filter { $0 != .finished })
    }
    func saveTypes() { UserDefaults.standard.set(want.filter { $0 != .finished }.map { $0.rawValue }.sorted(), forKey: "purgeTypes") }

    func scan() {
        phase = .scanning
        let active = activeCLIsNow()
        let want = self.want
        preset = 0; expanded = []
        q.async { [weak self] in
            guard let self = self else { return }
            let live = liveProcessText()
            DispatchQueue.main.async { self.status = "Reading what Claude worked on…" }
            let idx = buildClaudeIndex(root: self.allowedRoot)
            DispatchQueue.main.async { self.chatsRead = idx.chats }
            var all = PurgeScan()
            for (i, p) in self.projects.enumerated() {
                DispatchQueue.main.async { self.status = "Looking through \((p as NSString).lastPathComponent) (\(i + 1) of \(self.projects.count))…" }
                let r = scanPurge(p, live: live, index: idx, root: self.allowedRoot, active: active, want: want)
                all.items += r.items; all.keeps += r.keeps; all.units += r.units; all.busy += r.busy
            }
            if self.title.hasPrefix("All Claude") && want.contains(.olderVideos) {
                DispatchQueue.main.async { self.status = "Checking Desktop and Downloads for older cuts…" }
                let r = scanDelivered(live: live)
                all.items += r.items; all.keeps += r.keeps
            }
            all.items.sort { $0.kb > $1.kb }
            DispatchQueue.main.async {
                self.items = all.items; self.keeps = all.keeps; self.units = all.units; self.busy = all.busy
                self.phase = .review
            }
        }
    }

    // MARK: selection
    func items(_ k: PurgeKind) -> [PurgeItem] { items.filter { $0.kind == k } }
    func kb(_ k: PurgeKind) -> Int { items(k).reduce(0) { $0 + $1.kb } }
    func selectedKB(_ k: PurgeKind) -> Int { selected.filter { $0.kind == k }.reduce(0) { $0 + $1.kb } }
    /// What will actually be trashed: anything inside a selected folder goes with that folder, so it isn't counted twice.
    var selected: [PurgeItem] {
        let on = items.filter { $0.on }
        let dirs = on.filter { $0.isDir || $0.sweep }.map { $0.path + "/" }
        return on.filter { it in !dirs.contains { it.path.hasPrefix($0) } }
    }
    var selectedKB: Int { selected.reduce(0) { $0 + $1.kb } }
    var totalKB: Int { items.reduce(0) { $0 + $1.kb } }
    /// 1 all selected, 0.5 some, 0 none
    func state(_ k: PurgeKind) -> Double {
        let a = items(k); if a.isEmpty { return 0 }
        let n = a.filter { $0.on }.count
        return n == 0 ? 0 : n == a.count ? 1 : 0.5
    }
    func setKind(_ k: PurgeKind, _ on: Bool) {
        for i in items.indices where items[i].kind == k { items[i].on = on }
        preset = 2
    }
    func toggleKind(_ k: PurgeKind) { setKind(k, state(k) < 1) }
    func toggle(_ id: String) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].on.toggle(); preset = 2 }
    }
    func applyPreset(_ p: Int) {
        preset = p
        if p == 2 { return }
        for i in items.indices { items[i].on = items[i].kind == .finished ? false : p == 1 ? true : items[i].kind.quick }   // whole projects are only ever ticked by hand
    }

    // MARK: doing it
    func purge() {
        let home = NSHomeDirectory()
        let todo = selected.filter { $0.path.hasPrefix(allowedRoot + "/") || $0.path.hasPrefix(home + "/Desktop/") || $0.path.hasPrefix(home + "/Downloads/") }
        if todo.isEmpty { return }
        phase = .purging; progress = 0; freedKB = 0; trashed = 0; failures = []
        let total = Double(todo.count)
        let backup = self.backup, units = self.units
        q.async { [weak self] in
            guard let self = self else { return }
            var blocked = Set<String>()
            if backup {
                for u in units where todo.contains(where: { $0.path.hasPrefix(u + "/") }) {
                    if let err = saveFinals(u, findFinals(u)) {
                        blocked.insert(u)
                        DispatchQueue.main.async { self.failures.append("\((u as NSString).lastPathComponent): couldn't back up the finals (\(err)), so nothing was deleted there") }
                    }
                }
            }
            var savedFinals = false
            for it in todo where it.kind == .finished {
                let f = findFinals(it.path)
                if f.isEmpty { continue }
                if let err = saveFinals(it.path, f) {
                    blocked.insert(it.path)
                    DispatchQueue.main.async { self.failures.append("\(it.name): couldn't save the final (\(err)), so it was kept") }
                } else { savedFinals = true }
            }
            var done = 0, freed = 0, n = 0
            for it in todo {
                n += 1
                if blocked.contains(where: { it.path == $0 || it.path.hasPrefix($0 + "/") }) { continue }
                if it.sweep {
                    let (kb, errs) = clearMedia(it.path, includeRaw: false)
                    freed += kb; if kb > 0 { done += 1 }
                    for e in errs { DispatchQueue.main.async { self.failures.append(e) } }
                } else if FileManager.default.fileExists(atPath: it.path) {
                    do { try FileManager.default.trashItem(at: URL(fileURLWithPath: it.path), resultingItemURL: nil); done += 1; freed += it.kb }
                    catch { DispatchQueue.main.async { self.failures.append("\(it.name): \(error.localizedDescription)") } }
                }
                if n % 3 == 0 || n == todo.count { DispatchQueue.main.async { self.progress = Double(n) / total; self.freedKB = freed; self.trashed = done } }
            }
            DispatchQueue.main.async {
                self.freedKB = freed; self.trashed = done; self.progress = 1; self.phase = .done
                self.onFinished?()
                if savedFinals { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: NSHomeDirectory() + "/Desktop/Code Beacon Finals")]) }
            }
        }
    }
}

final class Store: ObservableObject {
    @Published var toast = ""
    @Published var chatDirs: [ChatDir] = []
    @Published var dirKB: [String: Int] = [:]
    @Published var plans: [String: Plan] = [:]
    @Published var planning: Set<String> = []
    @Published var chats: [Chat] = []
    @Published var hiddenReviewed = 0
    @Published var now = Date()
    // storage
    @Published var storage: [Entry] = []
    @Published var totalKB = 0
    @Published var scanning = false
    @Published var scannedAt: Date? = nil
    @Published var kids: [String: [Entry]] = [:]
    @Published var loadingKids: Set<String> = []
    @Published var fin: [String: Finished] = [:]
    @Published var focusDir: String? = nil                  // the folder a chat's Clear storage button jumped to
    @Published var finishedBusy: [String: String] = [:]     // what "Clear media" is doing, per parent folder
    let projectsRoot = detectProjectsRoot()
    let sq = DispatchQueue(label: "scan", qos: .background)
    let kq = DispatchQueue(label: "kids", qos: .utility)
    var pendingRescan = false

    let root = NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"
    var timer: Timer?
    var cache: [String: (UInt64, Stats?)] = [:]
    var jcache: [String: (Date, UInt64, [String: Any])] = [:]      // parsed session files, re-read only when they change
    let q = DispatchQueue(label: "load", qos: .utility)
    var busy = false

    init() {
        let d = UserDefaults.standard
        if let p = d.stringArray(forKey: "stPaths"), let k = d.array(forKey: "stKB") as? [Int], p.count == k.count, !p.isEmpty {
            storage = zip(p, k).map { Entry(path: $0, kb: $1, isDir: true) }
            totalKB = d.integer(forKey: "stTotal")
            scannedAt = d.object(forKey: "stAt") as? Date
        }
        smartContextHandler = { [weak self] c in self?.smartContext(c) }
        markDoneHandler = { [weak self] c in
            guard let id = c.stats?.askID, !id.isEmpty else { return }
            var all = UserDefaults.standard.dictionary(forKey: "doneAsks") ?? [:]
            all[c.cli] = id; UserDefaults.standard.set(all, forKey: "doneAsks")
            if let i = self?.chats.firstIndex(where: { $0.id == c.id }) { withAnimation { self?.chats[i] = c.markedDone } }
            self?.load()
        }
        storageHandler = { [weak self] c, switchTab in self?.showStorage(c, switchTab: switchTab) }
        Compactor.shared.say = { [weak self] t in self?.say(t) }
        dirKB = (d.dictionary(forKey: "stDirKB") as? [String: Int]) ?? [:]
        chatDirs = readChatDirs().chats
        load()
        scanStorage()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.load() }
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.scanStorage() }
    }

    /// Every non-archived chat tied to a folder under PROJECTS. Chats started at the PROJECTS root are
    /// matched to the folders they edited (cached; refreshed when `scan` is true).
    func readChatDirs(scan: Bool = false) -> (chats: [ChatDir], used: Set<String>) {
        var cds: [ChatDir] = [], used = Set<String>()
        let fm = FileManager.default
        let ud = UserDefaults.standard
        var touch = (ud.dictionary(forKey: "stTouch") as? [String: [String]]) ?? [:]
        for a in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            for b in (try? fm.contentsOfDirectory(atPath: "\(root)/\(a)")) ?? [] {
                let dir = "\(root)/\(a)/\(b)"
                for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("local_") && f.hasSuffix(".json") {
                    guard let data = fm.contents(atPath: "\(dir)/\(f)"),
                          let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let cwd = d["cwd"] as? String, cwd == projectsRoot || cwd.hasPrefix(projectsRoot + "/") else { continue }
                    if cwd != projectsRoot, let top = cwd.dropFirst(projectsRoot.count + 1).split(separator: "/").first { used.insert(projectsRoot + "/" + top) }
                    if (d["isArchived"] as? Bool) == true { continue }
                    let id = (d["sessionId"] as? String) ?? f
                    let title = (d["title"] as? String) ?? "Untitled"
                    let act = (d["lastActivityAt"] as? Double) ?? 0
                    let cli = (d["cliSessionId"] as? String) ?? ""
                    // folders a chat wrote into, wherever it was started (a chat opened in one project can build in another)
                    let ownTop = cwd == projectsRoot ? "" : String(cwd.dropFirst(projectsRoot.count + 1).split(separator: "/").first ?? "")
                    if !cli.isEmpty {
                        if scan { touch[cli] = touchedTops(cli, root: projectsRoot) }
                        let tops = (touch[cli] ?? []).filter { $0 != ownTop }
                        for t in tops {
                            used.insert(projectsRoot + "/" + t)
                            cds.append(ChatDir(id: id + "|" + t, title: title, cwd: projectsRoot + "/" + t, activity: act, cli: cli))
                        }
                        if cwd == projectsRoot && !tops.isEmpty { continue }
                    }
                    cds.append(ChatDir(id: id, title: title, cwd: cwd, activity: act, cli: cli))
                }
            }
        }
        if scan { ud.set(touch, forKey: "stTouch") }
        return (cds, used)
    }

    func scanStorage() {
        if scanning { pendingRescan = true; return }
        scanning = true
        sq.async { [weak self] in
            guard let self = self else { return }
            let rows = runDU(self.projectsRoot)
            // only folders that Claude Code chats have actually used as their working directory
            let (cds, used) = self.readChatDirs(scan: true)
            let list = entries(from: rows, excluding: self.projectsRoot).filter { used.contains($0.path) }
            let total = list.reduce(0) { $0 + $1.kb }
            var kbs: [String: Int] = [:]
            let known = Dictionary(uniqueKeysWithValues: list.map { ($0.path, $0.kb) })
            for c in Set(cds.map { $0.cwd }) where c != self.projectsRoot { kbs[c] = known[c] ?? duSize(c) }
            DispatchQueue.main.async {
                if !list.isEmpty {
                    self.storage = list; self.totalKB = total; self.scannedAt = Date()
                    self.chatDirs = cds; self.dirKB = kbs
                    let d = UserDefaults.standard
                    d.set(list.prefix(60).map { $0.path }, forKey: "stPaths")
                    d.set(list.prefix(60).map { $0.kb }, forKey: "stKB")
                    d.set(total, forKey: "stTotal"); d.set(Date(), forKey: "stAt"); d.set(kbs, forKey: "stDirKB")
                }
                self.scanning = false
                if self.pendingRescan { self.pendingRescan = false; self.scanStorage() }
            }
        }
    }

    func loadKids(_ path: String, force: Bool = false) {
        if loadingKids.contains(path) || (!force && kids[path] != nil) { return }
        loadingKids.insert(path)
        let active = chats.filter { $0.status != .done }.map { $0.cli }
        kq.async { [weak self] in
            guard let self = self else { return }
            let list = Array(entries(from: runDU(path), excluding: path).prefix(14))
            let live = liveProcessText()
            var f: [String: Finished] = [:]
            for k in list where k.isDir { if let a = assessFinished(k.path, kb: k.kb, live: live, activeCLIs: active) { f[k.path] = a } }
            DispatchQueue.main.async {
                self.kids[path] = list; self.loadingKids.remove(path)
                for k in list { self.fin[k.path] = f[k.path] }
            }
        }
    }

    func say(_ t: String) {
        toast = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in if self?.toast == t { self?.toast = "" } }
    }

    /// Takes the Storage tab straight to the folder one chat works in (the biggest, if it used several).
    func showStorage(_ c: Chat, switchTab: @escaping () -> Void) {
        say("Finding the folder for “\(c.title)”…")
        let known = chatDirs.filter { $0.cli == c.cli }.map { $0.cwd }, sizes = dirKB, root = projectsRoot
        kq.async { [weak self] in
            let own = c.cwdFull.hasPrefix(root + "/") ? String(c.cwdFull.dropFirst(root.count + 1).split(separator: "/").first ?? "") : ""
            var dirs = Set(known)
            dirs.formUnion(touchedTops(c.cli, root: root).filter { $0 != own }.map { root + "/" + $0 })
            if !own.isEmpty { dirs.insert(c.cwdFull) }
            dirs.remove(root)
            let all = dirs.filter { FileManager.default.fileExists(atPath: $0) }.map { (path: $0, kb: sizes[$0] ?? duSize($0)) }.sorted { $0.kb > $1.kb }
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let best = all.first else { self.say("“\(c.title)” has no folder of its own in your projects, so there is nothing to clear for it."); return }
                for d in all {
                    self.dirKB[d.path] = d.kb
                    if !self.chatDirs.contains(where: { $0.cwd == d.path && $0.cli == c.cli }) {
                        self.chatDirs.append(ChatDir(id: c.id + "|" + d.path, title: c.title, cwd: d.path, activity: c.activity, cli: c.cli))
                    }
                }
                self.toast = ""
                if all.count > 1 { self.say("Showing the biggest of \(all.count) folders this chat used. Also: " + all.dropFirst().prefix(3).map { ($0.path as NSString).lastPathComponent + " (" + sizeStr($0.kb) + ")" }.joined(separator: ", ")) }
                self.loadKids(best.path, force: true)
                self.focusDir = best.path
                switchTab()
            }
        }
    }

    /// Build a brief, copy it, and open a new Code session with it already typed in (not sent).
    func smartContext(_ c: Chat) {
        say("Building a brief for “\(c.title)”…")
        kq.async { [weak self] in
            let brief = buildBrief(c)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if brief.isEmpty { self.say("Couldn't read that chat's transcript."); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(brief, forType: .string)
                let dir = NSHomeDirectory() + "/Library/Application Support/CodeBeacon/briefs"
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                let slug = String(c.title.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }).prefix(40)
                try? brief.write(toFile: "\(dir)/\(slug).md", atomically: true, encoding: .utf8)
                var link = "claude://code/new?q=" + pct(brief)
                if !c.cwdFull.isEmpty { link += "&folder=" + pct(c.cwdFull) }
                if let u = URL(string: link) { NSWorkspace.shared.open(u) }
                self.say("✅ Brief ready (~\(brief.count / 4) tokens). Copied, and a new session opened with it typed in. Pick the model, then press Enter.")
            }
        }
    }

    func planClean(_ proj: String) {
        if planning.contains(proj) { return }
        planning.insert(proj)
        kq.async { [weak self] in
            let p = buildPlan(proj)
            DispatchQueue.main.async { self?.plans[proj] = p; self?.planning.remove(proj) }
        }
    }

    func toggle(_ proj: String, _ id: String) {
        guard var p = plans[proj], let i = p.items.firstIndex(where: { $0.id == id }) else { return }
        p.items[i].on.toggle(); plans[proj] = p
    }

    func trashPlan(_ proj: String) {
        guard let p = plans[proj] else { return }
        let sel = p.items.filter { $0.on && $0.path.hasPrefix(projectsRoot + "/") }
        if sel.isEmpty { return }
        let a = NSAlert()
        a.messageText = "Move \(sel.count) item\(sel.count == 1 ? "" : "s") (\(sizeStr(sel.reduce(0) { $0 + $1.kb }))) to the Trash?"
        a.informativeText = "Test renders and rebuildable cache only. \(p.keepCount) final / only-copy files (\(sizeStr(p.keepKB))) stay untouched. Everything goes to the Trash, so you can still put it back."
        a.alertStyle = .warning
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        kq.async { [weak self] in
            for c in sel { try? FileManager.default.trashItem(at: URL(fileURLWithPath: c.path), resultingItemURL: nil) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.plans[proj] = nil; self.kids[proj] = nil
                self.loadKids(proj, force: true); self.scanStorage()
            }
        }
    }

    /// Clears the media of every finished sub-project of `parent` in one go (after a confirmation that names them).
    /// Scripts, code and documents stay, so a project can be picked up again.
    func trashFinished(_ parent: String) {
        let items = (kids[parent] ?? []).filter { fin[$0.path]?.done == true && $0.path.hasPrefix(projectsRoot + "/") }
        if items.isEmpty || finishedBusy[parent] != nil { return }
        finishedBusy[parent] = "Checking project 1 of \(items.count)…"
        kq.async { [weak self] in
            var finals: [String: Finals] = [:], sweeps: [String: MediaSweep] = [:]
            var safe: [SafeFile] = [], newest = Date.distantPast
            for (i, e) in items.enumerated() {
                DispatchQueue.main.async { self?.finishedBusy[parent] = "Checking project \(i + 1) of \(items.count)…" }
                finals[e.path] = findFinals(e.path); sweeps[e.path] = sweepMedia(e.path, includeRaw: true); safe += safeFiles(e.path); newest = max(newest, lastChanged(e.path)) }
            let active = Date().timeIntervalSince(newest) < 3 * 86400
            DispatchQueue.main.async { self?.confirmClearFinished(parent, items, finals, sweeps, safe, active) }
        }
    }

    func confirmClearFinished(_ parent: String, _ items0: [Entry], _ finals: [String: Finals], _ sweeps: [String: MediaSweep], _ safe: [SafeFile], _ active: Bool) {
        let items = items0.filter { (sweeps[$0.path]?.count ?? 0) > 0 }
        toast = ""
        finishedBusy[parent] = nil
        if items.isEmpty { say("Nothing to clear: those projects have no videos, audio or images in them."); return }
        let withF = items.filter { !(finals[$0.path]?.isEmpty ?? true) }
        let without = items.filter { finals[$0.path]?.isEmpty ?? true }
        let a = NSAlert()
        func mediaKB(_ e: Entry, raw: Bool) -> Int { sweeps[e.path].map { s in s.units.filter { raw || !$0.path.lowercased().split(separator: "/").contains { ["download", "downloads", "raw", "source", "sources", "input", "inputs", "footage", "capture", "captures", "dl", "reference", "references", "stems", "voice", "voices", "takes"].contains(String($0)) } }.reduce(0) { $0 + $1.kb } } ?? 0 }
        let freeNoRaw = items.reduce(0) { $0 + mediaKB($1, raw: false) }
        let freeAll = items.reduce(0) { $0 + mediaKB($1, raw: true) }
        a.messageText = "Clear the media from \(items.count) finished project\(items.count == 1 ? "" : "s")?"
        var info = items.prefix(8).map { e -> String in
            let f = finals[e.path] ?? Finals()
            return "• " + e.name + "  clears " + sizeStr(mediaKB(e, raw: false)) + " of " + sizeStr(e.kb) + (f.isEmpty ? "  (no final recognised)" : "  → final saves as “\(finalsName(e.path, f))”")
        }.joined(separator: "\n")
        info += "\n\nWhat goes to the Trash: videos, audio, large images and rebuildable folders (node_modules, caches, Python environments). About \(sizeStr(freeNoRaw))."
        info += "\nWhat stays: scripts, code, prompts, notes, documents, settings and site or app assets, so the project can be picked up again."
        if !without.isEmpty {
            info += "\n\n⚠️ No final video was recognised in \(without.prefix(4).map { $0.name }.joined(separator: ", ")). Clearing media there may trash the only copy of the finished video."
        }
        let safeKB = safe.reduce(0) { $0 + $1.kb }
        if !safe.isEmpty {
            info += "\n\nSafe files only (\(sizeStr(safeKB))): duplicates, earlier audio stages, transcription copies and test renders. Everything a change would need stays. The checkboxes below don't apply to it."
        }
        if !withF.isEmpty { info += "\n\nFinals can be copied to Desktop › Code Beacon Finals first." }
        else { info += "\n\nNothing can be saved first. Everything removed goes to the Trash, so you can put it back." }
        // button order: a project changed in the last few days is offered the safe clear first
        var choices: [String] = withF.isEmpty ? ["all"] : ["save", "all"]
        if !safe.isEmpty { if active { choices.insert("safe", at: 0) } else { choices.append("safe") } }
        for c in choices {
            a.addButton(withTitle: c == "safe" ? "Clear safe files only (\(sizeStr(safeKB)))…"
                                 : c == "save" ? "Save finals first, then clear"
                                 : withF.isEmpty ? "Clear media" : "Clear without saving finals")
        }
        a.informativeText = info
        a.alertStyle = .warning
        a.addButton(withTitle: "Cancel")
        let raw = NSButton(checkboxWithTitle: "Also clear raw footage and audio (+\(sizeStr(max(0, freeAll - freeNoRaw))))", target: nil, action: nil)
        raw.state = .off
        let whole = NSButton(checkboxWithTitle: "Clear the project files too (\(sizeStr(items.reduce(0) { $0 + $1.kb })) in all)", target: nil, action: nil)
        whole.state = .off
        let warn = NSTextField(wrappingLabelWithString: "Warning: this moves the whole project folder to the Trash, including scripts, code, prompts and notes. You won't be able to pick the project up again unless you put it back from the Trash. A second confirmation follows.")
        warn.font = .systemFont(ofSize: 11); warn.textColor = .systemRed
        // a plain view with its own frame: NSAlert ignores the frame of a stack view and pins it to the window's edge
        let width: CGFloat = 390, indent: CGFloat = 20
        warn.preferredMaxLayoutWidth = width - indent
        let warnH = ceil(warn.sizeThatFits(NSSize(width: width - indent, height: 1000)).height)
        let showRaw = freeAll > freeNoRaw
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: warnH + (showRaw ? 58 : 32)))
        warn.frame = NSRect(x: indent, y: 0, width: width - indent, height: warnH)
        whole.frame = NSRect(x: 0, y: warnH + 6, width: width, height: 20)
        raw.frame = NSRect(x: 0, y: warnH + 32, width: width, height: 20)
        for v in showRaw ? [raw, whole, warn] : [whole, warn] { box.addSubview(v) }
        a.accessoryView = box
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        let wholeProject = whole.state == .on
        let includeRaw = (raw.state == .on && freeAll > freeNoRaw) || wholeProject
        let n = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard n >= 0, n < choices.count else { return }
        if choices[n] == "safe" { confirmSafeClear(parent, safe); return }
        let save = choices[n] == "save"
        let targets = save ? withF : items
        if wholeProject {
            let c = NSAlert()
            c.messageText = "Move \(targets.count) whole project folder\(targets.count == 1 ? "" : "s") to the Trash?"
            c.informativeText = targets.prefix(8).map { "• " + $0.name + "  " + sizeStr($0.kb) }.joined(separator: "\n")
                + "\n\nEverything inside goes, scripts, code and notes included. To work on a project again you would have to put it back from the Trash."
            c.alertStyle = .critical
            c.addButton(withTitle: "Move whole project to Trash")
            c.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard c.runModal() == .alertFirstButtonReturn else { return }
        }
        finishedBusy[parent] = wholeProject ? "Moving the projects to the Trash…" : "Clearing media…"
        kq.async { [weak self] in
            var freed = 0, done = 0, failed: [String] = []
            for e in targets {
                if save, let f = finals[e.path], let err = saveFinals(e.path, f) { failed.append("\(e.name): \(err)"); continue }
                if wholeProject {
                    if (try? FileManager.default.trashItem(at: URL(fileURLWithPath: e.path), resultingItemURL: nil)) != nil { freed += e.kb; done += 1 }
                    else { failed.append("\(e.name): couldn't move it to the Trash") }
                    continue
                }
                let (kb, errs) = clearMedia(e.path, includeRaw: includeRaw)
                freed += kb; done += 1; failed += errs
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.finishedBusy[parent] = nil
                self.kids[parent] = nil; self.loadKids(parent, force: true); self.scanStorage()
                var msg = wholeProject ? "✅ Moved \(done) whole project\(done == 1 ? "" : "s") (\(sizeStr(freed))) to the Trash, scripts and code included."
                                       : "✅ Cleared \(sizeStr(freed)) of media from \(done) project\(done == 1 ? "" : "s"). Scripts and code were kept. Everything is in the Trash."
                if save && done > 0 { msg += " Finals saved to Desktop › Code Beacon Finals." }
                if save && !without.isEmpty { msg += " \(without.count) with no recognised final were left alone." }
                if let f = failed.first { msg += " Problem: \(f)" }
                self.say(msg)
                if save && done > 0 { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: NSHomeDirectory() + "/Desktop/Code Beacon Finals")]) }
            }
        }
    }

    /// Lists every safe file with its reason, then trashes just those.
    func confirmSafeClear(_ parent: String, _ safe: [SafeFile]) {
        let a = NSAlert()
        a.messageText = "Move \(safe.count) safe file\(safe.count == 1 ? "" : "s") (\(sizeStr(safe.reduce(0) { $0 + $1.kb }))) to the Trash?"
        a.informativeText = "Check the list. Everything else in the project stays where it is."
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 440, height: 220)
        if let t = scroll.documentView as? NSTextView {
            t.isEditable = false; t.font = .systemFont(ofSize: 11); t.textColor = .labelColor
            let root = parent + "/"
            t.string = safe.map { f in (f.path.hasPrefix(root) ? String(f.path.dropFirst(root.count)) : f.path) + "  (" + sizeStr(f.kb) + ")\n    " + f.why }.joined(separator: "\n\n")
        }
        a.accessoryView = scroll
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let todo = safe.filter { $0.path.hasPrefix(projectsRoot + "/") }
        kq.async { [weak self] in
            var freed = 0, done = 0, failed: [String] = []
            for f in todo {
                do { try FileManager.default.trashItem(at: URL(fileURLWithPath: f.path), resultingItemURL: nil); freed += f.kb; done += 1 }
                catch { failed.append("\((f.path as NSString).lastPathComponent): \(error.localizedDescription)") }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.kids[parent] = nil; self.loadKids(parent, force: true); self.scanStorage()
                self.say("✅ Moved \(done) safe file\(done == 1 ? "" : "s") (\(sizeStr(freed))) to the Trash. Everything a change needs is still there." + (failed.first.map { " Problem: " + $0 } ?? ""))
            }
        }
    }

    /// After a purge: forget cached listings and rescan the sizes.
    func refreshAfterPurge() {
        kids = [:]; fin = [:]; plans = [:]
        scanStorage()
    }

    func reveal(_ e: Entry) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: e.path)]) }

    /// Confirm, then move to the Trash (recoverable). Only ever inside the projects folder.
    /// For a project folder that holds a final render, offer to copy that (and its cover) to the Desktop first.
    func trash(_ e: Entry) {
        guard e.path.hasPrefix(projectsRoot + "/") else { return }
        guard e.isDir else { confirmTrash(e, Finals()); return }
        kq.async { [weak self] in
            var f = findFinals(e.path)
            if f.videos.count > 12 { f = Finals() }        // an umbrella folder of many projects: trash those one at a time
            DispatchQueue.main.async { self?.confirmTrash(e, f) }
        }
    }

    func confirmTrash(_ e: Entry, _ f: Finals) {
        let top = (e.path as NSString).deletingLastPathComponent == projectsRoot
        let a = NSAlert()
        a.messageText = "Move “\(e.name)” to the Trash?"
        var info = "\(sizeStr(e.kb)) · " + (top ? "this is a whole project folder. " : (e.isDir ? "folder. " : "file. "))
        if !f.isEmpty {
            let names = (f.videos + f.covers).prefix(4).map { "• " + ($0 as NSString).lastPathComponent }.joined(separator: "\n")
            info += "\n\nFinal render found (\(f.videos.count) video\(f.videos.count == 1 ? "" : "s"), \(f.covers.count) cover, \(sizeStr(f.kb)), recognised from \(f.basis.isEmpty ? "its name" : f.basis)):\n" + names +
                "\n\nI can copy it to Desktop › Code Beacon Finals › \(finalsName(e.path, f)) first, then move everything else to the Trash."
            a.addButton(withTitle: "Save finals & move to Trash")
            a.addButton(withTitle: "Move to Trash only")
        } else {
            info += (e.isDir ? "No final render was recognised in it. " : "") + "It stays in the Trash until you empty it, so you can still put it back."
            a.addButton(withTitle: "Move to Trash")
        }
        a.informativeText = info
        a.alertStyle = .warning
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        let save = !f.isEmpty && r == .alertFirstButtonReturn
        let go = f.isEmpty ? r == .alertFirstButtonReturn : (r == .alertFirstButtonReturn || r == .alertSecondButtonReturn)
        guard go else { return }
        kq.async { [weak self] in
            guard let self = self else { return }
            if save, let err = saveFinals(e.path, f) {
                DispatchQueue.main.async { self.say("Nothing was deleted: \(err).") }
                return
            }
            do { try FileManager.default.trashItem(at: URL(fileURLWithPath: e.path), resultingItemURL: nil) }
            catch { DispatchQueue.main.async { NSSound.beep() }; return }
            DispatchQueue.main.async {
                let parent = (e.path as NSString).deletingLastPathComponent
                self.storage.removeAll { $0.path == e.path }
                self.kids[e.path] = nil
                if parent != self.projectsRoot { self.kids[parent] = nil; self.loadKids(parent, force: true) }
                self.scanStorage()
                if save {
                    let n = finalsName(e.path, f)
                    self.say("✅ Saved the final render to Desktop › Code Beacon Finals › \(n), and moved the rest to the Trash.")
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: NSHomeDirectory() + "/Desktop/Code Beacon Finals/" + n)])
                }
            }
        }
    }

    func load() {
        if busy { return }
        busy = true
        q.async { [weak self] in
            guard let self = self else { return }
            defer { self.busy = false }
            var rows: [(f: String, d: [String: Any], act: Double)] = []
            let fm = FileManager.default
            let nowMs = Date().timeIntervalSince1970 * 1000
            for a in (try? fm.contentsOfDirectory(atPath: self.root)) ?? [] {
                for b in (try? fm.contentsOfDirectory(atPath: "\(self.root)/\(a)")) ?? [] {
                    let dir = "\(self.root)/\(a)/\(b)"
                    for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("local_") && f.hasSuffix(".json") {
                        let path = "\(dir)/\(f)"
                        let at = try? fm.attributesOfItem(atPath: path)
                        let mt = (at?[.modificationDate] as? Date) ?? .distantPast, sz = (at?[.size] as? UInt64) ?? 0
                        let d: [String: Any]
                        if let c = self.jcache[path], c.0 == mt, c.1 == sz { d = c.2 }
                        else {
                            guard let data = fm.contents(atPath: path),
                                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                            d = j; self.jcache[path] = (mt, sz, j)
                        }
                        if (d["isArchived"] as? Bool) == true { continue }
                        rows.append((f, d, (d["lastActivityAt"] as? Double) ?? 0))
                    }
                }
            }
            rows.sort { $0.act > $1.act }
            var out: [Chat] = []
            for (f, d, act) in rows.prefix(30) {
                let edge = (d["lastTurnEdgeAt"] as? Double) ?? 0
                let focus = (d["lastFocusedAt"] as? Double) ?? 0
                let cli = (d["cliSessionId"] as? String) ?? ""
                var stats: Stats? = nil
                var fileAge = 1e9
                if let path = findTranscript(cli) {
                    let attrs = try? fm.attributesOfItem(atPath: path)
                    let sz = (attrs?[.size] as? UInt64) ?? 0
                    if let m = attrs?[.modificationDate] as? Date { fileAge = Date().timeIntervalSince(m) }
                    if let c = self.cache[cli], c.0 == sz { stats = c.1 }
                    else { stats = analyze(path: path); self.cache[cli] = (sz, stats) }
                }
                let status: Chat.Status
                if let st = stats {
                    if !st.ask.isEmpty && (UserDefaults.standard.dictionary(forKey: "doneAsks")?[cli] as? String) == st.askID { status = .done }   // marked done by you
                    else if !st.ask.isEmpty && (st.open ? fileAge < 86400 : true) { status = .action }
                    else if st.open && fileAge < 1800 { status = .working }
                    else if st.bg > 0 && nowMs - st.bgSinceMs < 3_600_000 { status = .working }
                    else { status = .done }
                } else if act - edge > 4000 && nowMs - act < 600_000 { status = .working }
                else { status = .done }
                let report = ((d["lastTurnReport"] as? String) ?? "").replacingOccurrences(of: "\u{23ce}", with: " ").replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "\n", with: " ")
                let cwd = ((d["cwd"] as? String) ?? "").split(separator: "/").last.map(String.init) ?? ""
                let optional = status == .action && stats?.open == false && stats?.blocked == false
                out.append(Chat(id: (d["sessionId"] as? String) ?? f, cli: cli,
                                title: (d["title"] as? String) ?? "Untitled", cwd: cwd, status: status,
                                activity: act, edge: edge, turns: (d["completedTurns"] as? Int) ?? 0,
                                mode: (d["permissionMode"] as? String) ?? "", effort: (d["effort"] as? String) ?? "",
                                summary: String(report.trimmingCharacters(in: .whitespaces).prefix(170)),
                                group: "", stats: stats, isNew: edge > focus + 1000,
                                cwdFull: (d["cwd"] as? String) ?? "", optional: optional))
            }
            // running + action always; completed: the 10 most recently finished
            let live = out.filter { $0.status != .done }.sorted { $0.activity > $1.activity }
            let completed = Array(out.filter { $0.status == .done }.sorted { $0.edge > $1.edge }.prefix(10))
            out = live + completed
            let hidden = 0
            DispatchQueue.main.async { self.chats = out; self.hiddenReviewed = hidden; self.now = Date() }
        }
    }
}

func ago(_ ms: Double, _ now: Date) -> String {
    let s = max(0, Int(now.timeIntervalSince1970 - ms / 1000))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h"
}

func dur(_ sec: Double) -> String {
    let s = max(0, Int(sec))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s % 3600) / 60)m"
}

func tok(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1e6) }
    if n >= 100_000 { return String(format: "%.0fk", Double(n) / 1e3) }
    if n >= 1000 { return String(format: "%.1fk", Double(n) / 1e3) }
    return "\(n)"
}

func shortModel(_ m: String) -> String {
    let p = m.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
    guard let name = p.first else { return m }
    return name.capitalized + " " + p.dropFirst().joined(separator: ".")
}

// MARK: - Design system
// One quiet neutral surface, system fonts, one colour per meaning, SF Symbols instead of emoji.

/// A colour that switches with the appearance.
func adaptive(light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
}

enum Tone {
    // Text variants are deeper in light mode so small coloured text keeps 4.5:1 on the material.
    static let runText = adaptive(light: NSColor(srgbRed: 0.62, green: 0.30, blue: 0.0, alpha: 1), dark: .systemOrange)
    static let needText = adaptive(light: NSColor(srgbRed: 0.78, green: 0.10, blue: 0.10, alpha: 1), dark: .systemRed)
    static let doneText = adaptive(light: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.15, alpha: 1), dark: .systemGreen)
    static let infoText = adaptive(light: NSColor(srgbRed: 0.0, green: 0.33, blue: 0.85, alpha: 1), dark: .systemBlue)
    static func text(_ s: Chat.Status) -> Color { s == .working ? runText : s == .action ? needText : doneText }
    static let run = Color(nsColor: .systemOrange)     // working
    static let need = Color(nsColor: .systemRed)       // waiting on you
    static let done = Color(nsColor: .systemGreen)     // finished
    static let info = Color(nsColor: .systemBlue)      // neutral / informational
    static func of(_ s: Chat.Status) -> Color { s == .working ? run : s == .action ? need : done }
    static let ask = Color(nsColor: .systemPurple)     // finished, optional question
    static let askText = adaptive(light: NSColor(srgbRed: 0.45, green: 0.18, blue: 0.66, alpha: 1), dark: .systemPurple)
    static func of(_ c: Chat) -> Color { c.optional ? ask : of(c.status) }
}

extension Font {
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func num(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight).monospacedDigit() }
}

var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

extension View {
    /// A grouped surface: neutral fill, hairline edge, continuous corners.
    func surface(hover: Bool = false, tint: Color? = nil, radius: CGFloat = 12) -> some View {
        self
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(tint.map { $0.opacity(hover ? 0.13 : 0.09) } ?? Color.primary.opacity(hover ? 0.095 : 0.065)))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }
}

extension View {
    /// Liquid Glass on macOS 26+, a standard material before that. Functional layer only: the panel, bars and controls.
    @ViewBuilder func glassShape<S: Shape>(_ shape: S, interactive: Bool = false, tint: Color? = nil, fallback: Color = Color.primary.opacity(0.08)) -> some View {
        if #available(macOS 26.0, *) {
            let g: Glass = {
                var g = Glass.regular
                if let t = tint { g = g.tint(t) }
                if interactive { g = g.interactive() }
                return g
            }()
            self.glassEffect(g, in: shape)
        } else {
            self.background(shape.fill(tint ?? fallback))
        }
    }
}

/// Lets nearby glass shapes blend and morph together (macOS 26+); a no-op before that.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(macOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content() } }
        else { content() }
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.09)).frame(height: 0.5) }
}

/// Status indicator. A running chat gets a slow radar ping; reduced motion turns it off.
struct StatusDot: View {
    let color: Color
    var pulse = false
    @State private var ping = false
    var body: some View {
        ZStack {
            if pulse && !reduceMotion {
                Circle().fill(color.opacity(0.5)).frame(width: 14, height: 14)
                    .scaleEffect(ping ? 1 : 0.45).opacity(ping ? 0 : 0.8)
            }
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
        .onAppear {
            if pulse && !reduceMotion { withAnimation(.easeOut(duration: 1.5).repeatForever(autoreverses: false)) { ping = true } }
        }
        .id(pulse)
    }
}

struct Bar: View {
    let color: Color
    let value: Double?   // nil = indeterminate
    var height: CGFloat = 4
    @State private var phase: CGFloat = -0.45
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.16))
                if let v = value {
                    Capsule().fill(color).frame(width: max(height, g.size.width * v))
                        .animation(.easeOut(duration: 0.45), value: v)
                } else {
                    Capsule().fill(LinearGradient(colors: [color.opacity(0), color, color.opacity(0)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: g.size.width * 0.45)
                        .offset(x: g.size.width * phase)
                        .onAppear {
                            if reduceMotion { phase = 0.2 }
                            else { withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { phase = 1.0 } }
                        }
                }
            }.clipShape(Capsule())
        }.frame(height: height)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var dot: Color? = nil                    // a small status dot on the corner
    var on = false                           // a toggle that is switched on
    var onHover: ((Bool) -> Void)? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.ui(12, .medium))
                .foregroundStyle(on ? Tone.infoText : hover ? Color.primary : Color.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if let d = dot { Circle().fill(d).frame(width: 7, height: 7).overlay(Circle().stroke(Color.black.opacity(0.25), lineWidth: 0.5)).offset(x: -1, y: 1) }
                }
        }.buttonStyle(.plain).glassShape(Circle(), interactive: true, fallback: Color.primary.opacity(hover ? 0.12 : 0.06))
        .help(help).onHover { hover = $0; onHover?($0) }
    }
}

struct SmallButton: View {
    let symbol: String
    let help: String
    var tint: Color = .secondary
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.ui(11, .medium)).foregroundStyle(tint).frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(hover ? 0.17 : 0.08)))
        }.buttonStyle(.plain).help(help).onHover { hover = $0 }
    }
}

struct Chip: View {
    let symbol: String
    let title: String
    let help: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.ui(9.5, .semibold))
                if !title.isEmpty { Text(title).font(.ui(10.5, .medium)).lineLimit(1).fixedSize() }
            }
            .foregroundStyle(hover ? Color.primary : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.primary.opacity(hover ? 0.12 : 0.07)))
        }.buttonStyle(.plain).help(help).onHover { hover = $0 }
    }
}

struct Stat: View {
    let symbol: String
    let text: String
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.ui(9, .semibold))
            Text(text).font(.num(10.5))
        }.foregroundStyle(Color.secondary)
    }
}

struct Badge: View {
    let symbol: String
    let text: String
    let color: Color
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: symbol).font(.ui(9.5, .semibold))
            Text(text).font(.ui(10.5, .medium)).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(color)
    }
}

/// A two-or-more option segmented control with a sliding selection.
struct Segmented: View {
    let items: [(symbol: String, title: String)]
    @Binding var sel: Int
    var small = false
    var subs: [AnyView] = []                  // optional second line under each title
    var inline = false                        // put that line beside the title instead, to save height
    @Namespace private var ns
    var body: some View {
        GlassGroup(spacing: 4) { HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                Button { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { sel = i } } label: {
                    segment(i)
                }.buttonStyle(.plain)
            }
        } }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
    }

    /// One segment. The selected one carries the glass itself, so its label always draws on top of it.
    @ViewBuilder func segment(_ i: Int) -> some View {
        let on = sel == i
        let stacking = inline ? AnyLayout(HStackLayout(spacing: 7)) : AnyLayout(VStackLayout(spacing: 2))
        let label = stacking {
            HStack(spacing: 5) {
                Image(systemName: items[i].symbol).font(.ui(small ? 10 : 11, .medium))
                Text(items[i].title).font(.ui(small ? 11 : 12, on ? .semibold : .medium)).lineLimit(1)
            }
            if i < subs.count { subs[i].font(.ui(10, .medium)).lineLimit(1).foregroundStyle(Color.secondary.opacity(on ? 1 : 0.85)) }
        }
        .foregroundStyle(on ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity).padding(.vertical, small ? 4 : (i < subs.count && !inline ? 6 : 5))
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if #available(macOS 26.0, *) {
            if on { label.glassEffect(.regular.interactive(), in: shape).glassEffectID("seg", in: ns).contentShape(Rectangle()) }
            else { label.contentShape(Rectangle()) }
        } else {
            label.background { if on { shape.fill(Color(nsColor: .controlColor)).shadow(color: .black.opacity(0.14), radius: 1.5, y: 0.5).matchedGeometryEffect(id: "seg", in: ns) } }
                .contentShape(Rectangle())
        }
    }
}

// MARK: - Chat card

struct Card: View {
    let chat: Chat
    let now: Date
    @ObservedObject var prefs: Prefs
    @ObservedObject var compactor = Compactor.shared
    @State private var hover = false
    var tone: Color { Tone.of(chat) }
    var toneText: Color { chat.optional ? Tone.askText : Tone.needText }
    var isCollapsed: Bool { chat.status == .done && prefs.collapsedIDs.contains(chat.id) }
    func open() { if let u = URL(string: "claude://claude.ai/epitaxy/\(chat.id)") { NSWorkspace.shared.open(u) } }
    func toggleCollapse() { if isCollapsed { prefs.collapsedIDs.remove(chat.id) } else { prefs.collapsedIDs.insert(chat.id) } }

    var body: some View {
        let nowMs = now.timeIntervalSince1970 * 1000
        let st = chat.stats
        let took = st.map { chat.status == .working ? (nowMs - $0.startMs) / 1000 : ($0.endMs - $0.startMs) / 1000 }
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                StatusDot(color: tone, pulse: chat.status == .working)
                Text(chat.title).font(.ui(13, .semibold)).lineLimit(1)
                Spacer(minLength: 6)
                trailing
            }
            if !isCollapsed { details(st, nowMs, took) }
        }
        .padding(.horizontal, 12).padding(.vertical, isCollapsed ? 9 : 12)
        .surface(hover: hover, tint: chat.status == .action ? tone : nil)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hover = $0; if $0 { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
        .onTapGesture { open() }
    }

    @ViewBuilder var trailing: some View {
        switch chat.status {
        case .working:
            Text((chat.stats?.open ?? true) ? "Running" : "In background").font(.ui(11, .medium)).foregroundStyle(Tone.runText)
        case .action:
            Text(chat.optional ? "Your call" : "Needs you").font(.ui(10.5, .semibold)).foregroundStyle(toneText)
                .padding(.horizontal, 8).padding(.vertical, 2).background(Capsule().fill(tone.opacity(0.14)))
        case .done:
            HStack(spacing: 6) {
                if chat.isNew { Text("New").font(.ui(10.5, .semibold)).foregroundStyle(Tone.infoText) }
                Text("\(ago(chat.edge, now)) ago").font(.num(11)).foregroundStyle(Color.secondary)
                Button { toggleCollapse() } label: {
                    Image(systemName: "chevron.right").font(.ui(10, .semibold)).foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90)).frame(width: 16, height: 16).contentShape(Rectangle())
                }.buttonStyle(.plain).help(isCollapsed ? "Expand" : "Collapse")
            }
        }
    }

    @ViewBuilder func details(_ st: Stats?, _ nowMs: Double, _ took: Double?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if chat.status == .working { progress(st: st, nowMs: nowMs, took: took) }
            if chat.status == .action, let st = st, !st.ask.isEmpty { callout(st) }
            if let text = bodyText(st), !text.isEmpty {
                Text(text).font(.ui(12))
                    .foregroundStyle(chat.status == .done ? Color.primary.opacity(0.9) : Color.secondary)
                    .lineLimit(chat.status == .done ? 3 : chat.status == .action ? 1 : 2).fixedSize(horizontal: false, vertical: true)
            }
            if let st = st { meta(st, took) }
            footer(st)
        }
    }

    func bodyText(_ st: Stats?) -> String? {
        if chat.status == .done && !chat.summary.isEmpty { return chat.summary }
        if let t = st?.prompt, t.hasPrefix("⚙") { return nil }       // a background-task notice is not a request
        if let t = st?.prompt, t.hasPrefix("<scheduled-task name=\""), let name = t.dropFirst(22).split(separator: "\"").first {
            return "Scheduled task: \(name)"
        }
        return st?.prompt
    }

    func caption(_ s: String) -> some View {
        Text(s).font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(1)
    }

    func callout(_ st: Stats) -> some View {
        let done = Chip(symbol: "checkmark", title: "Mark done", help: "Move this chat to Completed. It comes back if Claude asks something new.") { markDoneHandler?(chat) }
        let answers = HStack(spacing: 5) {
            ForEach(st.actions.prefix(3), id: \.self) {
                Text($0).font(.ui(10.5, .semibold)).foregroundStyle(toneText).lineLimit(1).fixedSize()
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(tone.opacity(0.13)))
            }
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(st.ask).font(.ui(12, .medium)).foregroundStyle(Color.primary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            // the suggested answers and Mark done share a row whenever they fit
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { answers; Spacer(minLength: 4); done }
                VStack(alignment: .leading, spacing: 5) { answers; done }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tone.opacity(0.10)))
    }

    func meta(_ st: Stats, _ took: Double?) -> some View {
        var second = ["\(st.tools) \(st.tools == 1 ? "tool" : "tools")"]
        if st.files > 0 { second.append("\(st.files) \(st.files == 1 ? "file" : "files")") }
        if st.ctx > 0 { second.append("context \(tok(st.ctx))") }
        let numbers = HStack(spacing: 10) {
                if let t = took { Stat(symbol: "clock", text: dur(t)) }
                Stat(symbol: "arrow.up", text: tok(st.out))
                Stat(symbol: "arrow.down", text: tok(st.fresh))
                if st.cached > 0 { Stat(symbol: "bolt.fill", text: tok(st.cached)) }
            }.fixedSize()
        let work = Text(second.joined(separator: " · ")).font(.num(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { numbers; Spacer(minLength: 4); work.fixedSize() }
            VStack(alignment: .leading, spacing: 3) { numbers; work }
        }
        .help("Time · output tokens · new input tokens · cached tokens" + (st.topTools.isEmpty ? "" : "\n" + st.topTools.joined(separator: " · ")))
    }

    func footer(_ st: Stats?) -> some View {
        let model = st.map { $0.model.isEmpty ? "" : " · " + shortModel($0.model) } ?? ""
        let ready = compactor.ready.contains(chat.cli)
        let done = compactor.compacted[chat.cli]
        let symbol = done.map { $0.notesFirst ? "checkmark.circle" : "exclamationmark.circle" } ?? (ready ? "checkmark.circle.fill" : "arrow.down.right.and.arrow.up.left")
        let title = done.map { $0.notesFirst ? "Compacted" : "Check notes" } ?? (ready ? "Compact now" : "Compact")
        let help = done.map { $0.notesFirst ? "This chat was already compacted after the handoff was saved. There is no need to run /compact."
                                            : "This chat was compacted before the notes were finished. Press to open them and check." }
            ?? (ready ? "The handoff is complete. Paste /compact into this chat, then press Enter."
                      : "Save a handoff file and paste a prompt into this chat so Claude completes it. Then press this again to compact.")
        return VStack(alignment: .leading, spacing: 7) {
            Text("\(chat.cwd) · \(chat.turns) turns" + model).font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
                .help([chat.effort, chat.mode].filter { !$0.isEmpty }.joined(separator: " · "))
            // labels shorten when the row is narrow, so none ever wraps
            ViewThatFits(in: .horizontal) {
                ForEach([["Clear storage", "Smart context"], ["Clean up", "Smart context"], ["Clean up", "Context"], ["", "Context"]], id: \.self) { names in
                    HStack(spacing: 5) {
                        Chip(symbol: symbol, title: title, help: help) { compactor.press(chat) }
                        Chip(symbol: "internaldrive", title: names[0], help: "Clear storage: go to this chat's folder in the Storage tab and choose what to remove. Nothing is deleted by this button.") {
                            storageHandler?(chat) { prefs.tab = 1 }
                        }
                        Chip(symbol: "sparkles", title: names[1], help: "Smart context: make a short brief of this chat and open a new session with it typed in") { smartContextHandler?(chat) }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    @ViewBuilder func progress(st: Stats?, nowMs: Double, took: Double?) -> some View {
        if let st = st, !st.open, st.bg > 0 {
            Bar(color: tone, value: nil, height: 3)
            caption("\(st.bg) background \(st.bg == 1 ? "task" : "tasks") running · started \(dur((nowMs - st.bgSinceMs) / 1000)) ago")
        } else if let st = st, st.planTotal > 0 {
            let f = Double(st.planDone) / Double(st.planTotal)
            let step = min(st.planDone, st.planTotal - 1)
            Bar(color: tone, value: max(0.04, f), height: 3)
            caption("Step \(min(st.planDone + 1, st.planTotal)) of \(st.planTotal) · \(step < st.planItems.count ? st.planItems[step] : "")")
        } else if let st = st, st.typical > 0, let t = took {
            let f = min(0.95, t / st.typical)
            Bar(color: tone, value: max(0.04, f), height: 3)
            caption(t > st.typical ? "Taking longer than usual · typical \(dur(st.typical))"
                                   : "About \(dur(max(0, st.typical - t))) left · typical \(dur(st.typical))")
        } else {
            Bar(color: tone, value: nil, height: 3)
            caption("Working…")
        }
    }
}

struct Section: View {
    let name: String
    let color: Color
    let items: [Chat]
    let now: Date
    @ObservedObject var prefs: Prefs
    var body: some View {
        if !items.isEmpty {
            let allCollapsed = items.allSatisfy { prefs.collapsedIDs.contains($0.id) }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 6, height: 6)
                    Text(name).font(.ui(12, .semibold)).foregroundStyle(Color.primary)
                    Text("\(items.count)").font(.num(11)).foregroundStyle(Color.secondary)
                    Spacer()
                    if items.first?.status == .done {
                        Button(allCollapsed ? "Expand all" : "Collapse all") {
                            if allCollapsed { for c in items { prefs.collapsedIDs.remove(c.id) } }
                            else { for c in items { prefs.collapsedIDs.insert(c.id) } }
                        }.buttonStyle(.plain).font(.ui(11, .medium)).foregroundStyle(Tone.infoText)
                    }
                }.padding(.horizontal, 2)
                ForEach(items) { Card(chat: $0, now: now, prefs: prefs) }
            }
        }
    }
}

// MARK: - Storage

struct StorageView: View {
    @ObservedObject var store: Store
    var proxy: ScrollViewProxy? = nil
    @State private var open: String? = nil
    @State private var mode = 0

    func tint(_ kb: Int) -> Color { kb > 5_000_000 ? Tone.need : kb > 1_500_000 ? Tone.run : Tone.info }
    func sizeColor(_ kb: Int) -> Color { kb > 5_000_000 ? Tone.needText : kb > 1_500_000 ? Tone.runText : Color.primary }

    var body: some View {
        let maxKB = max(store.storage.first?.kb ?? 1, 1)
        let shown = Array(store.storage.prefix(25))
        let rest = store.storage.dropFirst(25).reduce(0) { $0 + $1.kb }
        VStack(alignment: .leading, spacing: 12) {
            summary
            Segmented(items: [("bubble.left.and.bubble.right", "By chat"), ("folder", "By folder")], sel: $mode, small: true)
            if mode == 0 { chatRows() }
            else { ForEach(shown) { e in row(e, maxKB, key: e.path) } }
            if mode == 1 && rest > 0 {
                Text("+ \(store.storage.count - 25) smaller folders · \(sizeStr(rest))").font(.ui(11)).foregroundStyle(Color.secondary)
            }
        }
        .onAppear { jump(store.focusDir) }
        .onChange(of: store.focusDir) { jump($0) }
    }

    /// Opens a folder's row, scrolls to it and outlines it for a moment.
    func jump(_ dir: String?) {
        guard let dir = dir else { return }
        mode = 0; open = dir
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { withAnimation { proxy?.scrollTo(dir, anchor: .top) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if store.focusDir == dir { store.focusDir = nil } }
    }

    var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.totalKB > 0 ? sizeStr(store.totalKB) : "…")
                        .font(.system(size: 30, weight: .semibold).monospacedDigit())
                    Text("in Claude projects").font(.ui(11)).foregroundStyle(Color.secondary)
                }
                Spacer()
                SmallButton(symbol: "arrow.clockwise", help: "Rescan now") { store.scanStorage() }
                    .opacity(store.scanning ? 0.4 : 1)
            }
            if store.scanning { Bar(color: Tone.info, value: nil, height: 3) }
            HStack(spacing: 5) {
                Text("\(store.storage.count) folders")
                if let t = store.scannedAt { Text("· scanned \(ago(t.timeIntervalSince1970 * 1000, store.now)) ago") }
                if let f = freeDiskGB() {
                    Text("· \(String(format: "%.0f", f)) GB free").foregroundStyle(f < 50 ? Tone.needText : Color.secondary)
                }
            }.font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
            Text("Deleting moves items to the Trash.").font(.ui(10.5)).foregroundStyle(Color.secondary)
            Button { purgeHandler?(store.storage.filter { $0.isDir }.map { $0.path }, "All Claude projects · \(store.storage.filter { $0.isDir }.count) folders") } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").font(.ui(11, .semibold))
                    Text("Purge leftovers…").font(.ui(12, .semibold))
                }
                .foregroundStyle(Tone.infoText).frame(maxWidth: .infinity).padding(.vertical, 8).contentShape(Rectangle())
            }.buttonStyle(.plain).background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Tone.info.opacity(0.14)))
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).surface()
    }

    @ViewBuilder func row(_ e: Entry, _ maxKB: Int, key: String, title: String? = nil, sub: String? = nil, chats: [String] = []) -> some View {
        let isOpen = open == key
        let pct = store.totalKB > 0 ? Double(e.kb) / Double(store.totalKB) * 100 : 0
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.ui(10, .semibold)).foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 12)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title ?? e.name).font(.ui(13, .semibold)).lineLimit(1).truncationMode(.middle)
                        if let sub = sub { Text(sub).font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.middle) }
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(sizeStr(e.kb)).font(.num(13, .semibold)).foregroundStyle(sizeColor(e.kb))
                        Text(String(format: "%.0f%%", pct)).font(.num(10.5)).foregroundStyle(Color.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.18)) { open = isOpen ? nil : key }
                    if !isOpen { store.loadKids(e.path, force: true) }
                }
                Bar(color: tint(e.kb), value: max(0.02, Double(e.kb) / Double(maxKB)), height: 3)
            }
            if isOpen { expanded(e, title: title, chats: chats).padding(.top, 10) }
        }
        .padding(12).surface()
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Tone.info, lineWidth: store.focusDir == key ? 1.5 : 0))
        .id(key)
    }

    @ViewBuilder func expanded(_ e: Entry, title: String?, chats: [String]) -> some View {
        let doneKids = (store.kids[e.path] ?? []).filter { store.fin[$0.path]?.done == true }
        VStack(alignment: .leading, spacing: 10) {
            Hairline()
            HStack(spacing: 6) {
                Text(title != nil ? (chats.isEmpty ? "This chat's folder" : "Shared folder") : (e.isDir ? "Whole project" : "File"))
                    .font(.ui(11, .medium)).foregroundStyle(Color.secondary)
                Spacer()
                SmallButton(symbol: "magnifyingglass", help: "Reveal in Finder") { store.reveal(e) }
                SmallButton(symbol: "trash", help: "Move the whole folder to the Trash", tint: Tone.need) { store.trash(e) }
            }
            if !chats.isEmpty {
                Text("Used by " + chats.prefix(3).joined(separator: ", ") + (chats.count > 3 ? " and \(chats.count - 3) more" : ""))
                    .font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .help(chats.joined(separator: "\n"))
            }
            Button { purgeHandler?([e.path], title ?? e.name) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").font(.ui(11, .semibold))
                    Text("Purge leftovers…").font(.ui(11.5, .semibold))
                }
                .foregroundStyle(Tone.infoText).frame(maxWidth: .infinity).padding(.vertical, 7).contentShape(Rectangle())
            }.buttonStyle(.plain).background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Tone.info.opacity(0.14)))
            if let busy = store.finishedBusy[e.path] {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.ui(11.5, .semibold))
                }
                .foregroundStyle(Tone.doneText).frame(maxWidth: .infinity).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Tone.done.opacity(0.14)))
            } else if !doneKids.isEmpty {
                Button { store.trashFinished(e.path) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").font(.ui(11, .semibold))
                        Text("Clear media from \(doneKids.count) finished project\(doneKids.count == 1 ? "" : "s")").font(.ui(11.5, .semibold))
                    }
                    .foregroundStyle(Tone.doneText).frame(maxWidth: .infinity).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Tone.done.opacity(0.14))).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Nothing is running on these and they are idle. Videos, audio and images go to the Trash; scripts, code and documents stay.")
            }
            if store.loadingKids.contains(e.path) && store.kids[e.path] == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Looking inside…").font(.ui(11)).foregroundStyle(Color.secondary) }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(store.kids[e.path] ?? []) { k in kid(k) }
            }
        }
    }

    @ViewBuilder func kid(_ k: Entry) -> some View {
        let h = hint(k)
        HStack(spacing: 8) {
            Image(systemName: k.isDir ? "folder.fill" : "doc.fill").font(.ui(12)).foregroundStyle(Tone.info.opacity(0.85)).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(k.name).font(.ui(12)).lineLimit(1).truncationMode(.middle)
                if let h = h { Text(h).font(.ui(10.5, .medium)).foregroundStyle(Tone.runText) }
                if let f = store.fin[k.path] {
                    if f.done {
                        Badge(symbol: "checkmark.circle.fill", text: "Finished · \(f.videos) video\(f.videos == 1 ? "" : "s") (\(sizeStr(f.videoKB))), nothing running", color: Tone.doneText)
                    } else {
                        Badge(symbol: "gearshape.fill", text: f.why.prefix(1).uppercased() + f.why.dropFirst(), color: Tone.runText)
                    }
                }
            }
            Spacer(minLength: 4)
            Text(sizeStr(k.kb)).font(.num(11.5)).foregroundStyle(Color.secondary)
            SmallButton(symbol: "magnifyingglass", help: "Reveal in Finder") { store.reveal(k) }
            SmallButton(symbol: "trash", help: "Move to the Trash", tint: Tone.need) { store.trash(k) }
        }
    }

    @ViewBuilder func chatRows() -> some View {
        let groups = Dictionary(grouping: store.chatDirs, by: { $0.cwd })
        let keys = groups.keys.filter { $0 != store.projectsRoot }.sorted { (store.dirKB[$0] ?? 0) > (store.dirKB[$1] ?? 0) }
        let maxKB = max(keys.compactMap { store.dirKB[$0] }.max() ?? 1, 1)
        let rootChats = (groups[store.projectsRoot] ?? []).sorted { $0.activity > $1.activity }
        if keys.isEmpty && rootChats.isEmpty {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Scanning chats…").font(.ui(11)).foregroundStyle(Color.secondary) }
        }
        ForEach(keys, id: \.self) { cwd in
            let chats = (groups[cwd] ?? []).sorted { $0.activity > $1.activity }
            let rel = String(cwd.dropFirst(store.projectsRoot.count + 1))
            let e = Entry(path: cwd, kb: store.dirKB[cwd] ?? 0, isDir: true)
            if chats.count == 1 {
                row(e, maxKB, key: cwd, title: chats[0].title, sub: rel, chats: [])
            } else {
                row(e, maxKB, key: cwd, title: (cwd as NSString).lastPathComponent,
                    sub: "\(chats.count) chats · " + chats.prefix(2).map { $0.title }.joined(separator: ", ") + "…", chats: chats.map { $0.title })
            }
        }
        if !rootChats.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Chats working from the projects root · \(rootChats.count)").font(.ui(12, .semibold))
                Text(rootChats.map { $0.title }.joined(separator: " · ")).font(.ui(11)).foregroundStyle(Color.secondary)
                Text("Their files are spread across many folders. Use By folder to clean those.").font(.ui(11)).foregroundStyle(Color.secondary)
            }.fixedSize(horizontal: false, vertical: true).padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
        }
    }

    @ViewBuilder func smartClean(_ e: Entry) -> some View {
        if store.planning.contains(e.path) {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking for leftovers…").font(.ui(11)).foregroundStyle(Color.secondary) }
        } else if let p = store.plans[e.path] {
            VStack(alignment: .leading, spacing: 9) {
                if p.items.isEmpty {
                    Badge(symbol: "checkmark.circle.fill", text: "Nothing to clean. No test renders, frame dumps or cache found. \(p.keepCount) renders kept.", color: Tone.doneText)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(sizeStr(p.items.reduce(0) { $0 + $1.kb })) can be cleaned").font(.ui(12, .semibold))
                        Text("Keeping \(p.keepCount) final or only-copy renders (\(sizeStr(p.keepKB)))").font(.ui(11)).foregroundStyle(Color.secondary)
                    }
                    ForEach(p.items) { c in
                        HStack(alignment: .top, spacing: 8) {
                            Button { store.toggle(e.path, c.id) } label: {
                                Image(systemName: c.on ? "checkmark.circle.fill" : "circle").font(.ui(14))
                                    .foregroundStyle(c.on ? Color.accentColor : Color.secondary)
                            }.buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(String(c.path.dropFirst(e.path.count + 1))).font(.ui(11.5)).lineLimit(1).truncationMode(.middle)
                                Text(c.reason).font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 2)
                            Text(sizeStr(c.kb)).font(.num(11.5)).foregroundStyle(Color.secondary)
                            SmallButton(symbol: "magnifyingglass", help: "Reveal in Finder") { store.reveal(Entry(path: c.path, kb: c.kb, isDir: c.isDir)) }
                        }
                    }
                    if !p.keeps.isEmpty {
                        Hairline()
                        Text("Keeping").font(.ui(11, .semibold)).foregroundStyle(Color.secondary)
                        ForEach(p.keeps.prefix(6)) { k in
                            HStack(spacing: 6) {
                                Image(systemName: "lock.fill").font(.ui(9)).foregroundStyle(Tone.done).frame(width: 12)
                                Text(String(k.path.dropFirst(e.path.count + 1))).font(.ui(11)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 2)
                                Text(sizeStr(k.kb)).font(.num(11)).foregroundStyle(Color.secondary)
                            }
                        }
                    }
                    Button { store.trashPlan(e.path) } label: {
                        Text("Move \(p.onCount) to Trash · \(sizeStr(p.onKB))").font(.ui(11.5, .semibold)).foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 7).contentShape(Capsule())
                    }.buttonStyle(.plain).glassShape(Capsule(), interactive: true, tint: Tone.need).opacity(p.onCount == 0 ? 0.4 : 1).disabled(p.onCount == 0)
                }
                Button("Close") { store.plans[e.path] = nil }.buttonStyle(.plain).font(.ui(11, .medium)).foregroundStyle(Color.secondary)
            }
            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        } else {
            Button { store.planClean(e.path) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").font(.ui(11, .semibold))
                    Text("Smart clean").font(.ui(11.5, .semibold))
                    Text("remove test renders, keep finals").font(.ui(11)).foregroundStyle(Color.secondary)
                }
                .foregroundStyle(Tone.infoText).frame(maxWidth: .infinity).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor.opacity(0.13)))
            }.buttonStyle(.plain)
        }
    }
}

// MARK: - Performance

struct PerfProc: Identifiable {
    let name: String
    var cpu: Double      // % of one core, like Activity Monitor
    var rssKB: Int
    var count: Int
    var claude: Bool
    var pids: [Int] = []          // only processes you own (others can't be quit from here)
    var id: String { name }
}

/// Names that should never be quit from the widget: quitting them logs you out or freezes the screen.
let protectedProcs: Set<String> = ["WindowServer", "loginwindow", "launchd", "kernel_task", "Finder", "Dock", "SystemUIServer", "CodeBeacon", "CodeBeaconDev", "coreaudiod", "cfprefsd", "UserEventAgent", "distnoted", "hidd", "bluetoothd", "mds", "mds_stores", "fseventsd", "WindowManager", "ControlCenter", "NotificationCenter", "Spotlight"]

func signalProcs(_ pids: [Int], force: Bool) {
    let me = Int(getpid())
    for p in pids where p != me && p > 1 { kill(pid_t(p), force ? SIGKILL : SIGTERM) }
}

/// Asks, in plain words, what quitting this will do, then does it. `done` runs afterwards on the main thread.
func confirmQuit(_ p: PerfProc, done: @escaping () -> Void) {
    let a = NSAlert()
    let n = p.pids.count
    a.messageText = n > 1 ? "Quit \(n) “\(p.name)” processes?" : "Quit “\(p.name)”?"
    var info = "Using \(String(format: "%.0f", p.cpu))% of a core and \(sizeStr(p.rssKB)) of memory right now.\n\n"
    info += "“Quit” asks \(n > 1 ? "each one" : "it") to close normally (like pressing ⌘Q), so it can save its work. "
    info += "“Force quit” ends \(n > 1 ? "them" : "it") immediately, and anything unsaved is lost.\n\n"
    if p.claude { info += "This is part of Claude. Quitting it can stop running Claude chats and background tasks.\n\n" }
    if p.name.lowercased().contains("helper") || p.name.lowercased().contains("renderer") { info += "Helpers belong to an app: the app may show a blank page or relaunch the helper.\n\n" }
    info += "Only your own processes can be quit here. Nothing else on your Mac is touched."
    a.informativeText = info
    a.alertStyle = .warning
    a.addButton(withTitle: "Quit")
    a.addButton(withTitle: "Force quit")
    a.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    let r = a.runModal()
    guard r != .alertThirdButtonReturn else { return }
    signalProcs(p.pids, force: r == .alertSecondButtonReturn)
    if r == .alertFirstButtonReturn {      // a polite quit that is ignored after 4 seconds is left alone and reported by the list
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { done() }
    } else { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { done() } }
}

func sysctlInt(_ name: String) -> Int32? {
    var v: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
}

/// Live machine health: CPU, memory, swap, pressure, thermal, and what Claude is costing.
final class Perf: ObservableObject {
    static let samples = 60
    @Published var cpu = 0.0                 // 0...1 across all cores
    @Published var memUsed = 0.0             // bytes
    @Published var pressure = 1              // 1 normal, 2 warning, 4 critical
    @Published var swapUsed = 0.0
    @Published var load = 0.0
    @Published var thermal = ProcessInfo.ThermalState.nominal
    @Published var cpuHist: [Double] = []
    @Published var memHist: [Double] = []
    @Published var procs: [PerfProc] = []
    @Published var claudeProcs = 0
    @Published var claudeSessions = 0
    @Published var claudeCPU = 0.0
    @Published var claudeRSS = 0
    @Published var show = false
    @Published var pinned = false
    let memTotal = Double(ProcessInfo.processInfo.physicalMemory)
    let cores = ProcessInfo.processInfo.activeProcessorCount
    private var prev: (busy: UInt64, total: UInt64)?
    private var iconIn = false, cardIn = false
    private var hideWork: DispatchWorkItem?
    private let q = DispatchQueue(label: "perf", qos: .utility)

    init() {
        sample()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
    }

    var memFrac: Double { memTotal > 0 ? memUsed / memTotal : 0 }
    /// Green, amber or red: one glance at the icon.
    var health: Color {
        if cpu > 0.92 || pressure >= 4 || thermal == .critical || thermal == .serious { return Tone.need }
        if cpu > 0.7 || pressure >= 2 || memFrac > 0.92 || thermal == .fair || swapUsed > 6e9 { return Tone.run }
        return Tone.done
    }

    func hover(icon: Bool? = nil, card: Bool? = nil) {
        if let i = icon { iconIn = i }
        if let c = card { cardIn = c }
        hideWork?.cancel()
        if iconIn || cardIn || pinned {
            if !show { show = true; sample() }
        } else {
            let w = DispatchWorkItem { [weak self] in self?.show = false }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
        }
    }
    func togglePin() { pinned.toggle(); hover() }

    private func cpuTicks() -> (busy: UInt64, total: UInt64)? {
        var n: natural_t = 0
        var info: processor_info_array_t? = nil
        var cnt: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, &info, &cnt) == KERN_SUCCESS, let info = info else { return nil }
        var busy: UInt64 = 0, total: UInt64 = 0
        for i in 0..<Int(n) {
            let b = Int(CPU_STATE_MAX) * i
            let u = UInt64(info[b + Int(CPU_STATE_USER)]), s = UInt64(info[b + Int(CPU_STATE_SYSTEM)])
            let id = UInt64(info[b + Int(CPU_STATE_IDLE)]), ni = UInt64(info[b + Int(CPU_STATE_NICE)])
            busy += u + s + ni; total += u + s + ni + id
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(cnt) * vm_size_t(MemoryLayout<integer_t>.stride))
        return (busy, total)
    }

    private func memBytes() -> Double {
        var st = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &st) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let page = Double(sysconf(_SC_PAGESIZE))
        // what Activity Monitor calls "Memory Used": app memory + wired + compressed
        return (Double(st.internal_page_count) - Double(st.purgeable_count) + Double(st.wire_count) + Double(st.compressor_page_count)) * page
    }

    func sample() {
        let wantProcs = show
        q.async { [weak self] in
            guard let self = self else { return }
            let t = self.cpuTicks()
            var cpuNow: Double? = nil
            if let t = t, let p = self.prev, t.total > p.total { cpuNow = Double(t.busy - p.busy) / Double(t.total - p.total) }
            if let t = t { self.prev = t }
            let mem = self.memBytes()
            var sw = xsw_usage(); var sz = MemoryLayout<xsw_usage>.size
            let swap = sysctlbyname("vm.swapusage", &sw, &sz, nil, 0) == 0 ? Double(sw.xsu_used) : 0
            var la = [Double](repeating: 0, count: 3); getloadavg(&la, 3)
            let press = Int(sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1)
            let heavy = wantProcs ? self.collectProcs() : nil
            DispatchQueue.main.async {
                if let c = cpuNow { self.cpu = c; self.cpuHist = Array((self.cpuHist + [c]).suffix(Perf.samples)) }
                self.memUsed = mem
                self.memHist = Array((self.memHist + [self.memTotal > 0 ? mem / self.memTotal : 0]).suffix(Perf.samples))
                self.swapUsed = swap; self.load = la[0]; self.pressure = press
                self.thermal = ProcessInfo.processInfo.thermalState
                if let h = heavy {
                    self.procs = h.procs; self.claudeProcs = h.cProcs; self.claudeSessions = h.sessions
                    self.claudeCPU = h.cCPU; self.claudeRSS = h.cRSS
                }
            }
        }
    }

    private func collectProcs() -> (procs: [PerfProc], cProcs: Int, sessions: Int, cCPU: Double, cRSS: Int) {
        var claudePids = Set<Int>(), cliPids = Set<Int>()
        for l in runText("/bin/ps", ["-axo", "pid=,command="]).split(separator: "\n") {
            let t = l.drop(while: { $0 == " " })
            guard let sp = t.firstIndex(of: " "), let pid = Int(t[..<sp]) else { continue }
            let cmd = t[sp...].lowercased()
            if cmd.contains("/claude.app/") || cmd.contains("/claude/versions/") || cmd.contains("claude-code") || cmd.contains("@anthropic-ai") { claudePids.insert(pid) }
            // one `claude` process per Code session (the desktop app launches it with stream-json; wrappers don't count)
            if (cmd.contains("/contents/macos/claude --output-format") || cmd.contains("/claude/versions/")) && !cmd.contains("/helpers/disclaimer") { cliPids.insert(pid) }
        }
        var by: [String: PerfProc] = [:]
        var cCPU = 0.0, cRSS = 0, cCount = 0
        let myUID = Int(getuid())
        for l in runText("/bin/ps", ["-axco", "pid=,uid=,%cpu=,rss=,command="]).split(separator: "\n") {
            let parts = l.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard parts.count == 5, let pid = Int(parts[0]), let uid = Int(parts[1]), let cpu = Double(parts[2]), let rss = Int(parts[3]) else { continue }
            let name = String(parts[4]).trimmingCharacters(in: .whitespaces)
            if name == "ps" || name == "CodeBeacon" || name == "CodeBeaconDev" { continue }
            let isClaude = claudePids.contains(pid) || name.lowercased().hasPrefix("claude")
            var e = by[name] ?? PerfProc(name: name, cpu: 0, rssKB: 0, count: 0, claude: false)
            e.cpu += cpu; e.rssKB += rss; e.count += 1; e.claude = e.claude || isClaude
            if uid == myUID && !protectedProcs.contains(name) { e.pids.append(pid) }
            by[name] = e
            if isClaude { cCPU += cpu; cRSS += rss; cCount += 1 }
        }
        let all = Array(by.values).sorted { $0.cpu + Double($0.rssKB) / 1e6 > $1.cpu + Double($1.rssKB) / 1e6 }
        return (Array(all.prefix(60)), cCount, cliPids.count, cCPU, cRSS)
    }
}

/// A menu row with a slider for how long the pointer must rest on a docked edge before the panel opens (0 = instantly).
final class DelaySliderView: NSView {
    let title = NSTextField(labelWithString: "")
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 5, target: nil, action: nil)
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 230, height: 50))
        title.font = .menuFont(ofSize: 13); title.frame = NSRect(x: 14, y: 28, width: 200, height: 17)
        slider.frame = NSRect(x: 14, y: 6, width: 202, height: 20)
        slider.isContinuous = true; slider.target = self; slider.action = #selector(changed)
        slider.doubleValue = UserDefaults.standard.double(forKey: "openDelay")
        addSubview(title); addSubview(slider); refresh()
    }
    required init?(coder: NSCoder) { fatalError() }
    func refresh() {
        let d = UserDefaults.standard.double(forKey: "openDelay")
        title.stringValue = d <= 0 ? "Open delay (docked): Instant" : String(format: "Open delay (docked): %.1f s", d)
    }
    @objc func changed() {
        let v = (slider.doubleValue * 10).rounded() / 10
        UserDefaults.standard.set(v, forKey: "openDelay")
        refresh()
    }
}

struct Spark: View {
    let values: [Double]      // 0...1
    let color: Color
    var body: some View {
        GeometryReader { g in
            let n = Perf.samples
            let pad = n - values.count
            let pts = values.enumerated().map { i, v in
                CGPoint(x: g.size.width * CGFloat(i + max(pad, 0)) / CGFloat(n - 1), y: g.size.height * (1 - CGFloat(min(max(v, 0), 1))))
            }
            if pts.count > 1 {
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: pts[0].x, y: g.size.height))
                        pts.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: g.size.height))
                        p.closeSubpath()
                    }.fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                    Path { p in p.move(to: pts[0]); pts.dropFirst().forEach { p.addLine(to: $0) } }
                        .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

struct PerfCard: View {
    @ObservedObject var perf: Perf
    @State private var byCPU = true
    @State private var info: String? = nil

    func level(_ f: Double, warn: Double = 0.7, bad: Double = 0.9) -> Color { f > bad ? Tone.need : f > warn ? Tone.run : Tone.info }
    func levelText(_ f: Double, warn: Double = 0.7, bad: Double = 0.9) -> Color { f > bad ? Tone.needText : f > warn ? Tone.runText : Color.primary }
    func gb(_ bytes: Double) -> String { String(format: "%.1f GB", bytes / 1e9) }

    var thermalName: String {
        switch perf.thermal { case .nominal: return "Nominal"; case .fair: return "Fair"; case .serious: return "Serious"; case .critical: return "Critical"; @unknown default: return "Unknown" }
    }
    var thermalColor: Color { perf.thermal == .nominal ? Tone.doneText : perf.thermal == .fair ? Tone.runText : Tone.needText }
    var pressureName: String { perf.pressure >= 4 ? "Critical" : perf.pressure >= 2 ? "Warning" : "Normal" }
    var pressureColor: Color { perf.pressure >= 4 ? Tone.needText : perf.pressure >= 2 ? Tone.runText : Tone.doneText }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(perf.health).frame(width: 8, height: 8)
                Text("This Mac").font(.ui(13, .semibold))
                Text("live").font(.ui(10.5, .medium)).foregroundStyle(Color.secondary)
                Spacer()
                Button { perf.togglePin() } label: {
                    Image(systemName: perf.pinned ? "pin.fill" : "pin").font(.ui(11, .medium))
                        .foregroundStyle(perf.pinned ? Tone.infoText : Color.secondary).frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain).help(perf.pinned ? "Let it close when you move away" : "Keep this open")
            }
            HStack(spacing: 8) {
                tile("CPU", String(format: "%.0f%%", perf.cpu * 100), "\(perf.cores) cores · load \(String(format: "%.1f", perf.load))", perf.cpuHist, perf.cpu, levelText(perf.cpu))
                tile("Memory", String(format: "%.0f%%", perf.memFrac * 100), "\(gb(perf.memUsed)) of \(String(format: "%.0f", perf.memTotal / 1e9)) GB", perf.memHist, perf.memFrac, levelText(perf.memFrac, warn: 0.8, bad: 0.92))
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                fact("Swap used", gb(perf.swapUsed), perf.swapUsed > 6e9 ? Tone.runText : Color.primary, key: "swap")
                fact("Disk free", freeDiskGB().map { String(format: "%.0f GB", $0) } ?? "–", (freeDiskGB() ?? 100) < 50 ? Tone.needText : Color.primary, key: "disk")
                fact("Mem pressure", pressureName, pressureColor, key: "pressure")
                fact("Thermal", thermalName, thermalColor, key: "thermal")
            }
            if let k = info, let t = Self.explain[k] {
                VStack(alignment: .leading, spacing: 3) {
                    Text(t.title).font(.ui(11.5, .semibold))
                    Text(t.body).font(.ui(11)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Tone.info.opacity(0.12)))
                .transition(.opacity)
            }
            Hairline()
            claudeBlock
            processList
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background { popoverBackground }
        .onHover { perf.hover(card: $0) }
    }

    @ViewBuilder var popoverBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        // a text-heavy popover over a glass panel: a thick standard material reads cleaner than glass on glass
        shape.fill(.thickMaterial).overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.5))
    }

    func tile(_ title: String, _ value: String, _ sub: String, _ hist: [Double], _ f: Double, _ textColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.ui(11, .medium)).foregroundStyle(Color.secondary)
            Text(value).font(.system(size: 24, weight: .semibold).monospacedDigit()).foregroundStyle(textColor)
            Spark(values: hist, color: level(f, warn: title == "CPU" ? 0.7 : 0.8, bad: title == "CPU" ? 0.9 : 0.92)).frame(height: 26)
            Text(sub).font(.num(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    static let explain: [String: (title: String, body: String)] = [
        "pressure": ("Memory pressure", "How hard your Mac is working to find free memory, not how full it is. Normal: plenty of room. Warning: it is compressing memory and may start using disk (swap), so things can feel slower. Critical: it is struggling. Close big apps or quit the heaviest processes below."),
        "swap": ("Swap used", "When memory fills up, macOS parks the least-used data on your disk. A few GB is fine. A lot, together with Warning or Critical pressure, means you are short on memory and apps will feel sluggish."),
        "disk": ("Disk free", "Space left on your startup disk. macOS needs room for swap and updates. Under about 20 GB can cause slowdowns; Storage › Purge leftovers can free space."),
        "thermal": ("Thermal state", "How hot the chip is running. Nominal and Fair are normal. Serious or Critical means the Mac is slowing itself down to cool off.")]

    func fact(_ label: String, _ value: String, _ color: Color, key: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(1).fixedSize().layoutPriority(1)
            if let key = key {
                Button { withAnimation(.easeOut(duration: 0.15)) { info = info == key ? nil : key } } label: {
                    Image(systemName: info == key ? "info.circle.fill" : "info.circle").font(.system(size: 10.5))
                        .foregroundStyle(info == key ? Tone.infoText : Color.secondary.opacity(0.7)).frame(width: 14, height: 14).contentShape(Rectangle())
                }.buttonStyle(.plain).help("What does this mean?")
            }
            Spacer(minLength: 2)
            Text(value).font(.num(11, .semibold)).foregroundStyle(color).lineLimit(1)
        }
    }

    var claudeBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").font(.ui(10, .semibold)).foregroundStyle(Color.secondary)
                Text("Claude").font(.ui(12, .semibold))
                Spacer()
                Text("\(perf.claudeSessions) Code session\(perf.claudeSessions == 1 ? "" : "s") · \(perf.claudeProcs) processes")
                    .font(.ui(10.5)).foregroundStyle(Color.secondary)
            }
            HStack(spacing: 14) {
                Stat(symbol: "cpu", text: String(format: "%.0f%% of a core", perf.claudeCPU))
                Stat(symbol: "memorychip", text: sizeStr(perf.claudeRSS))
            }
        }
    }

    var processList: some View {
        let sorted = perf.procs.sorted { byCPU ? $0.cpu > $1.cpu : $0.rssKB > $1.rssKB }.prefix(5)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Top processes").font(.ui(12, .semibold))
                Spacer()
                Segmented(items: [("cpu", "CPU"), ("memorychip", "Memory")], sel: Binding(get: { byCPU ? 0 : 1 }, set: { byCPU = $0 == 0 }), small: true).frame(width: 150)
            }
            if perf.procs.isEmpty {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading processes…").font(.ui(11)).foregroundStyle(Color.secondary) }
            }
            ForEach(Array(sorted)) { p in
                HStack(spacing: 6) {
                    Image(systemName: p.claude ? "sparkles" : "circle.fill").font(.ui(p.claude ? 9.5 : 4)).foregroundStyle(p.claude ? Tone.infoText : Color.secondary.opacity(0.5)).frame(width: 12)
                    Text(p.name + (p.count > 1 ? " ×\(p.count)" : "")).font(.ui(11.5)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(String(format: "%.0f%%", p.cpu)).font(.num(11, byCPU ? .semibold : .regular)).foregroundStyle(byCPU ? Color.primary : Color.secondary).frame(width: 44, alignment: .trailing)
                    Text(sizeStr(p.rssKB)).font(.num(11, byCPU ? .regular : .semibold)).foregroundStyle(byCPU ? Color.secondary : Color.primary).frame(width: 62, alignment: .trailing)
                    if p.pids.isEmpty {
                        Color.clear.frame(width: 16, height: 16)
                    } else {
                        Button { confirmQuit(p) { perf.sample() } } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(Color.secondary.opacity(0.65)).frame(width: 16, height: 16).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Quit \(p.name)…")
                    }
                }
            }
        }
    }
}

// MARK: - Updates

let appVersion = "0.9"

/// Runs a command and returns whether it succeeded plus what it printed.
func runCmd(_ exe: String, _ args: [String]) -> (ok: Bool, out: String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (false, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus == 0, String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Looks at the project's public releases page (no sign-in, nothing about you is sent) and says when a newer version exists.
/// "Update now" downloads that release's zip from the project's GitHub release address, checks it against the SHA-256
/// checksum GitHub publishes, installs it over this copy (keeping the old one as CodeBeacon.prev) and restarts the widget.
/// Turn the automatic check off with:  defaults write CodeBeacon checkForUpdates -bool false
final class Updater: ObservableObject {
    enum Phase { case idle, downloading, installing, restarting, failed }
    @Published var latest: String? = nil
    @Published var pageURL: URL? = nil
    @Published var dismissed = UserDefaults.standard.string(forKey: "dismissedUpdate") ?? ""
    @Published var phase: Phase = .idle
    @Published var progress = 0.0
    @Published var error = ""
    var assetURL: URL?
    var assetName = ""
    var digest = ""
    var assetBytes = 0
    var observation: NSKeyValueObservation?
    var say: ((String) -> Void)?
    var current: String { ProcessInfo.processInfo.environment["CODEBEACON_FAKE_VERSION"] ?? appVersion }
    var visible: Bool { latest != nil && (latest != dismissed || phase != .idle) }
    static let repoPath = "/rajeevkugan/code-beacon/releases/download/"

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.check() }
        Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in self?.check() }
    }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    func check(manual: Bool = false) {
        if !manual, (UserDefaults.standard.object(forKey: "checkForUpdates") as? Bool) == false { return }
        guard phase == .idle || phase == .failed, let url = URL(string: "https://api.github.com/repos/rajeevkugan/code-beacon/releases/latest") else { return }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CodeBeacon", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let d = data, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let tag = j["tag_name"] as? String else {
                    if manual { self.say?("Couldn't check for updates right now. Try again later.") }
                    return
                }
                let v = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                if Updater.newer(v, than: self.current) {
                    self.latest = v
                    self.pageURL = (j["html_url"] as? String).flatMap { URL(string: $0) }
                    if let a = (j["assets"] as? [[String: Any]])?.first(where: { ($0["name"] as? String)?.hasSuffix(".zip") == true }) {
                        self.assetURL = (a["browser_download_url"] as? String).flatMap { URL(string: $0) }
                        self.assetName = (a["name"] as? String) ?? ""
                        self.digest = ((a["digest"] as? String) ?? "").replacingOccurrences(of: "sha256:", with: "").lowercased()
                        self.assetBytes = (a["size"] as? Int) ?? 0
                    }
                    if manual { self.dismissed = ""; self.say?("Version \(v) is available. See the banner at the top.") }
                    else { self.announce(v) }
                } else {
                    self.latest = nil
                    if manual { self.say?("✅ You're up to date (version \(self.current)).") }
                }
            }
        }.resume()
    }

    /// One macOS notification per new version. (The app has no bundle, so it is posted through AppleScript.)
    func announce(_ v: String) {
        let d = UserDefaults.standard
        guard d.string(forKey: "notifiedUpdate") != v, dismissed != v,
              v.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil else { return }   // only a plain version number goes into the script
        d.set(v, forKey: "notifiedUpdate")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"Version \(v) is ready. Open Code Beacon and press Update now.\" with title \"Code Beacon\" subtitle \"Update available\""]
        try? p.run()
    }

    func dismiss() {
        dismissed = latest ?? ""
        UserDefaults.standard.set(dismissed, forKey: "dismissedUpdate")
    }

    func fail(_ msg: String) { error = msg; phase = .failed }

    // MARK: Update now

    func updateNow() {
        guard let url = assetURL, let v = latest else { return }
        guard url.scheme == "https", url.host == "github.com", url.path.hasPrefix(Updater.repoPath), digest.count == 64 else {
            fail("This release can't be verified, so it won't be installed automatically. Use Release notes to download it yourself.")
            return
        }
        let a = NSAlert()
        a.messageText = "Install Code Beacon \(v)?"
        a.informativeText = "This downloads \(assetName) (\(sizeStr(assetBytes / 1024))) from github.com/rajeevkugan/code-beacon, checks it against the checksum GitHub published, installs it over this version and restarts the widget.\n\nYour settings stay. The current version is kept as CodeBeacon.prev in case you want to go back."
        a.addButton(withTitle: "Download & Install")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        phase = .downloading; progress = 0; error = ""
        let task = URLSession.shared.downloadTask(with: URLRequest(url: url)) { [weak self] tmp, resp, err in
            guard let self = self else { return }
            guard let tmp = tmp, err == nil, (resp as? HTTPURLResponse)?.statusCode == 200 else {
                DispatchQueue.main.async { self.fail("The download didn't finish (\(err?.localizedDescription ?? "no data")). Try again.") }
                return
            }
            let zip = NSTemporaryDirectory() + "CodeBeacon-update-\(UUID().uuidString).zip"
            do { try FileManager.default.moveItem(at: tmp, to: URL(fileURLWithPath: zip)) }
            catch { DispatchQueue.main.async { self.fail("Couldn't save the download.") }; return }
            DispatchQueue.main.async { self.phase = .installing; self.progress = 1 }
            DispatchQueue.global(qos: .utility).async {
                let dir = ProcessInfo.processInfo.environment["CODEBEACON_APP_DIR"] ?? (NSHomeDirectory() + "/Library/Application Support/CodeBeacon")
                if let e = Updater.performInstall(zip: zip, digest: self.digest, appDir: dir) { DispatchQueue.main.async { self.fail(e) }; return }
                DispatchQueue.main.async { self.phase = .restarting; self.restart(dir) }
            }
        }
        observation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in DispatchQueue.main.async { self?.progress = p.fractionCompleted } }
        task.resume()
    }

    /// Checks the zip (checksum, contents, architecture, signature) and swaps the new app in. Returns an error, or nil when done.
    /// Nothing is changed unless every check passes, and the old app is kept as CodeBeacon.prev.
    static func performInstall(zip: String, digest: String, appDir: String) -> String? {
        let fm = FileManager.default
        defer { try? fm.removeItem(atPath: zip) }
        guard digest.count == 64, let got = sha256File(zip), got == digest.lowercased() else {
            return "The download doesn't match the checksum GitHub published, so nothing was installed."
        }
        let work = NSTemporaryDirectory() + "CodeBeacon-update-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: work) }
        do { try fm.createDirectory(atPath: work, withIntermediateDirectories: true) } catch { return "Couldn't prepare a temporary folder." }
        guard runCmd("/usr/bin/ditto", ["-x", "-k", zip, work]).ok else { return "Couldn't unzip the download." }
        let bin = work + "/CodeBeacon/CodeBeacon"
        guard fm.fileExists(atPath: bin), let fh = FileHandle(forReadingAtPath: bin), let magic = try? fh.read(upToCount: 4), magic.count == 4 else {
            return "The download doesn't contain the app."
        }
        try? fh.close()
        let m = [UInt8](magic)
        guard m == [0xCA, 0xFE, 0xBA, 0xBE] || m == [0xCF, 0xFA, 0xED, 0xFE] else { return "The downloaded file isn't a Mac app." }
        let arch = runCmd("/usr/bin/uname", ["-m"]).out
        guard runCmd("/usr/bin/lipo", ["-archs", bin]).out.contains(arch) else { return "The download doesn't support this Mac (\(arch))." }
        do { try fm.createDirectory(atPath: appDir, withIntermediateDirectories: true) } catch { return "Couldn't open the install folder." }
        let new = appDir + "/CodeBeacon.new", cur = appDir + "/CodeBeacon", prev = appDir + "/CodeBeacon.prev"
        try? fm.removeItem(atPath: new)
        do { try fm.copyItem(atPath: bin, toPath: new) } catch { return "Couldn't copy the new version." }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: new)
        _ = runCmd("/usr/bin/xattr", ["-cr", new])
        guard runCmd("/usr/bin/codesign", ["-s", "-", "--force", new]).ok, runCmd("/usr/bin/codesign", ["-v", new]).ok else {
            try? fm.removeItem(atPath: new)
            return "Couldn't sign the new version, so nothing was changed."
        }
        try? fm.removeItem(atPath: prev)
        if fm.fileExists(atPath: cur) {
            do { try fm.moveItem(atPath: cur, toPath: prev) } catch { try? fm.removeItem(atPath: new); return "Couldn't set the old version aside, so nothing was changed." }
        }
        do { try fm.moveItem(atPath: new, toPath: cur) }
        catch { try? fm.moveItem(atPath: prev, toPath: cur); return "Couldn't put the new version in place. The old one was restored." }
        return nil
    }

    func restart(_ dir: String) {
        if ProcessInfo.processInfo.environment["CODEBEACON_NO_RESTART"] != nil {
            phase = .idle; latest = nil
            say?("✅ Installed (test mode: not restarted).")
            return
        }
        DispatchQueue.global().async {
            let r = runCmd("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/com.codebeacon.widget"])
            if !r.ok {            // not started by the login item: start the new copy ourselves and quit
                let p = Process(); p.executableURL = URL(fileURLWithPath: dir + "/CodeBeacon"); try? p.run()
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        }
    }
}

// MARK: - Board

extension View {
    /// Draggable (and click-to-expand) only while the window is floating.
    @ViewBuilder func movable(_ on: Bool, onClick: (() -> Void)? = nil) -> some View {
        if on { self.modifier(WindowDrag(onClick: onClick)) } else { self }
    }
}

/// Dragging this area moves the floating window; a plain click (no movement) runs `onClick`.
struct WindowDrag: ViewModifier {
    var onClick: (() -> Void)? = nil
    @State private var start: NSPoint? = nil
    @State private var origin: NSPoint = .zero
    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { _ in
                    guard let w = NSApp.windows.first(where: { $0 is Panel }) else { return }
                    let m = NSEvent.mouseLocation
                    if start == nil { start = m; origin = w.frame.origin }
                    if let s = start { w.setFrameOrigin(NSPoint(x: origin.x + m.x - s.x, y: origin.y + m.y - s.y)) }
                }
                .onEnded { _ in
                    let m = NSEvent.mouseLocation
                    if let s = start, hypot(m.x - s.x, m.y - s.y) < 3 { onClick?() }
                    start = nil
                })
    }
}

struct CreditLink: View {
    @State private var hover = false
    var body: some View {
        Button { if let u = URL(string: "https://www.instagram.com/rajeevkugan/") { NSWorkspace.shared.open(u) } } label: {
            Text("Created by @rajeevkugan").font(.ui(10.5, .medium)).underline(hover)
                .foregroundStyle(hover ? Color.primary : Color.secondary)
        }.buttonStyle(.plain).help("instagram.com/rajeevkugan").onHover { hover = $0 }
    }
}

struct Board: View {
    @ObservedObject var store: Store
    @ObservedObject var prefs: Prefs
    @ObservedObject var perf: Perf
    @ObservedObject var updater: Updater
    @Environment(\.colorScheme) var colorScheme
    var radius: CGFloat { prefs.isIsland ? (prefs.rendSlim ? 12 : 26) : (prefs.rendSlim ? 22 : 18) }

    @ViewBuilder var body: some View {
        if prefs.isIsland { islandBody } else { classic }
    }

    var classic: some View {
        let working = store.chats.filter { $0.status == .working }
        let action = store.chats.filter { $0.status == .action }
        let completed = store.chats.filter { $0.status == .done }
        return Color.clear.overlay(alignment: prefs.isIsland ? .top : prefs.dock == -1 ? .topTrailing : .topLeading) {
            stack(working, action, completed)
            .padding(.horizontal, 14).padding(.top, prefs.isIsland ? 0 : 16).padding(.bottom, 10).frame(width: prefs.isIsland ? Notch.openWidth : 330)
            .opacity(prefs.rendSlim ? 0 : 1).allowsHitTesting(!prefs.rendSlim)
            .animation(prefs.rendSlim ? .easeIn(duration: 0.2) : nil, value: prefs.rendSlim)
            .overlay(alignment: .topLeading) {
                if perf.show && !perf.pinned && !prefs.rendSlim {
                    PerfCard(perf: perf).padding(.horizontal, 14).padding(.top, 62)
                        .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .topTrailing)))
                }
            }
            .animation(.easeOut(duration: 0.16), value: perf.show)
            .animation(.easeOut(duration: 0.2), value: perf.pinned)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if prefs.rendSlim && prefs.isIsland { islandStrip(working.count, action).transition(.opacity) }
        }
        .overlay(alignment: prefs.isHoriz ? .center : .topTrailing) {
            if prefs.rendSlim && !prefs.isPop && !prefs.isIsland {
                Group { if prefs.isHoriz { stripH(working.count, action.count) } else { strip(working.count, action.count) } }
                    .movable(prefs.dock == 0, onClick: { prefs.collapsed = false })
                    .help(prefs.dock == 0 ? "Click to expand · drag to move" : "")
                    .transition(.opacity)
            }
        }
        .animation(.easeIn(duration: 0.2), value: prefs.rendSlim)
        .onHover { if prefs.dock != 0 { prefs.setHover($0) } }
        .background { backdrop }
        .environment(\.colorScheme, prefs.isIsland ? .dark : colorScheme)
    }

    func stack(_ working: [Chat], _ action: [Chat], _ completed: [Chat]) -> some View {
            VStack(alignment: .leading, spacing: prefs.isIsland ? 8 : 12) {
                if prefs.isIsland { islandTop } else { header(working.count, action.count) }
                if prefs.isIsland && Notch.showsStats { islandDash }
                if perf.pinned && perf.show && !prefs.rendSlim {          // pinned: part of the panel, everything else moves down
                    PerfCard(perf: perf).transition(.opacity.combined(with: .move(edge: .top)))
                }
                updateBanner
                toast
                Segmented(items: [("bubble.left.and.bubble.right.fill", "Chats"), ("internaldrive.fill", "Storage")],
                          sel: Binding(get: { prefs.tab }, set: { prefs.tab = $0 }),
                          subs: [AnyView(Text("\(working.count + action.count) active · \(completed.count) done")),
                                 AnyView(HStack(spacing: 3) {
                                    Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
                                    Text(store.totalKB > 0 ? sizeStr(store.totalKB) : "…")
                                    if !(prefs.isIsland && Notch.showsStats) {
                                        Text("·")
                                        Image(systemName: "internaldrive").font(.system(size: 9, weight: .medium))
                                        Text(freeDiskGB().map { String(format: "%.0f GB free", $0) } ?? "—")
                                    }
                                 })], inline: prefs.isIsland)
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) { content(working, action, completed, proxy).padding(.vertical, 6) }.id(prefs.tab).mask(fade)
                }
                HStack(spacing: 6) {
                    CreditLink()
                    Text("· v\(appVersion)").font(.ui(10.5, .medium)).foregroundStyle(Color.secondary)
                }.frame(maxWidth: .infinity)
            }
    }

    /// The panel itself is the floating functional layer, so it is the one big glass surface.
    @ViewBuilder var backdrop: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tb: CGFloat = prefs.dock == 1 ? -(radius + 6) : 0           // docked: only the inner corners show
        let lb: CGFloat = prefs.dock == -1 ? -(radius + 6) : 0
        let bb: CGFloat = prefs.dock == 2 ? -(radius + 6) : 0           // bottom shelf: only the top corners show
        let ub: CGFloat = prefs.dock == -2 ? -(radius + 6) : 0          // top shelf: only the bottom corners show
        if prefs.isIsland {          // solid black, square at the top, so it reads as part of the notch
            UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous).fill(Color.black)
        } else if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape).padding(.trailing, tb).padding(.leading, lb).padding(.bottom, bb).padding(.top, ub)
        } else {
            shape.fill(.regularMaterial)
                .overlay(shape.stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .padding(.trailing, tb).padding(.leading, lb).padding(.bottom, bb).padding(.top, ub)
        }
    }

    var fade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 8)
            Rectangle().fill(Color.black)
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 16)
        }
    }

    func header(_ w: Int, _ a: Int) -> some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 9) {
                if let ic = TileView.icon {
                    Image(nsImage: ic).resizable().interpolation(.high).frame(width: 36, height: 36)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Code Beacon").font(.ui(15, .semibold))
                    HStack(spacing: 4) {
                        if w == 0 && a == 0 { Text("All quiet").foregroundStyle(Color.secondary) }
                        if w > 0 { Text("\(w) running").foregroundStyle(Tone.runText) }
                        if w > 0 && a > 0 { Text("·").foregroundStyle(Color.secondary) }
                        if a > 0 { Text("\(a) need\(a == 1 ? "s" : "") you").foregroundStyle(Tone.needText) }
                    }.font(.ui(11, .medium))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            .movable(prefs.dock == 0)
            .help(prefs.dock == 0 ? "Drag to move the window" : "")
            GlassGroup(spacing: 8) {
                HStack(spacing: 6) {
                    IconButton(symbol: "speedometer", help: "Hover for live CPU, memory and more. Click to keep it open.", dot: perf.health,
                               onHover: { perf.hover(icon: $0) }) { perf.togglePin() }
                    if prefs.dock == 0 {
                        IconButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Shrink to a small pill") { prefs.collapsed = true }
                    } else {
                        // Pin: keep the panel open. Edge docks: stop auto-hiding. Dock icon / menu bar: stay open until unpinned.
                        let pinned = prefs.isPop ? prefs.stay : !prefs.collapsed
                        IconButton(symbol: pinned ? "pin.fill" : "pin", help: pinned ? "Pinned open. Click to let it hide again." : "Pin it open so it stays",
                                   on: pinned) { if prefs.isPop { prefs.stay.toggle() } else { prefs.collapsed.toggle() } }
                    }
                    IconButton(symbol: "gearshape", help: "Options: float, dock to an edge, the Dock icon or the menu bar") { prefs.showDockMenu?() }
                }
            }
        }
    }

    @ViewBuilder var updateBanner: some View {
        if updater.visible, let v = updater.latest {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill").font(.ui(14)).foregroundStyle(Tone.infoText).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version \(v) is available").font(.ui(12, .semibold))
                        Text("You have \(updater.current).").font(.ui(10.5)).foregroundStyle(Color.secondary)
                    }
                    Spacer(minLength: 4)
                    if updater.phase == .idle || updater.phase == .failed {
                        Button { updater.dismiss(); updater.phase = .idle } label: {
                            Image(systemName: "xmark").font(.ui(9, .semibold)).foregroundStyle(Color.secondary).frame(width: 18, height: 18).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Hide until the next version")
                    }
                }
                switch updater.phase {
                case .idle:
                    HStack(spacing: 8) {
                        Button { updater.updateNow() } label: {
                            Text("Update now").font(.ui(11.5, .semibold)).foregroundStyle(Color.white).padding(.horizontal, 14).padding(.vertical, 5).contentShape(Capsule())
                        }.buttonStyle(.plain).glassShape(Capsule(), interactive: true, tint: Tone.info)
                        Button { if let u = updater.pageURL { NSWorkspace.shared.open(u) } } label: {
                            Text("Release notes").font(.ui(11, .medium)).foregroundStyle(Tone.infoText)
                        }.buttonStyle(.plain)
                    }
                case .downloading:
                    VStack(alignment: .leading, spacing: 5) {
                        Bar(color: Tone.info, value: max(0.03, updater.progress), height: 4)
                        Text("Downloading… \(Int(updater.progress * 100))%").font(.num(10.5)).foregroundStyle(Color.secondary)
                    }
                case .installing:
                    VStack(alignment: .leading, spacing: 5) {
                        Bar(color: Tone.info, value: nil, height: 4)
                        Text("Checking and installing…").font(.ui(10.5)).foregroundStyle(Color.secondary)
                    }
                case .restarting:
                    VStack(alignment: .leading, spacing: 5) {
                        Bar(color: Tone.done, value: nil, height: 4)
                        Text("Installed. Restarting…").font(.ui(10.5)).foregroundStyle(Color.secondary)
                    }
                case .failed:
                    VStack(alignment: .leading, spacing: 7) {
                        Text(updater.error).font(.ui(10.5)).foregroundStyle(Tone.needText).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button("Try again") { updater.phase = .idle; updater.updateNow() }.buttonStyle(.plain).font(.ui(11, .semibold)).foregroundStyle(Tone.infoText)
                            Button("Release notes") { if let u = updater.pageURL { NSWorkspace.shared.open(u) } }.buttonStyle(.plain).font(.ui(11, .medium)).foregroundStyle(Tone.infoText)
                        }
                    }
                }
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).surface(tint: Tone.info, radius: 10)
            .transition(.opacity)
        }
    }

    @ViewBuilder var toast: some View {
        if !store.toast.isEmpty {
            let ok = store.toast.hasPrefix("✅")
            let msg = store.toast.replacingOccurrences(of: "✅ ", with: "")
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: ok ? "checkmark.circle.fill" : "info.circle.fill").font(.ui(12, .semibold))
                    .foregroundStyle(ok ? Tone.done : Tone.info)
                Text(msg).font(.ui(11.5, .medium)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).surface(tint: ok ? Tone.done : Tone.info, radius: 10)
            .transition(.opacity)
        }
    }

    @ViewBuilder func content(_ working: [Chat], _ action: [Chat], _ completed: [Chat], _ proxy: ScrollViewProxy) -> some View {
        if prefs.tab == 1 {
            StorageView(store: store, proxy: proxy)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                if working.isEmpty && action.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").font(.ui(13)).foregroundStyle(Tone.done)
                        Text("Nothing is running or waiting on you.").font(.ui(12)).foregroundStyle(Color.secondary)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
                }
                Section(name: "Running", color: Tone.run, items: working, now: store.now, prefs: prefs)
                Section(name: "Needs you", color: Tone.need, items: action, now: store.now, prefs: prefs)
                Section(name: "Completed", color: Tone.done, items: completed, now: store.now, prefs: prefs)
            }
        }
    }

    /// The slim strip: counts, then one dot per chat.
    func strip(_ w: Int, _ a: Int) -> some View {
        VStack(spacing: 0) {
            stripCount(w, "bolt.fill", Tone.runText)
            stripCount(a, "bell.fill", Tone.needText).padding(.top, 12)
            Capsule().fill(Color.primary.opacity(0.14)).frame(width: 14, height: 1).padding(.vertical, 14)
            VStack(spacing: 8) {
                ForEach(Array(store.chats.prefix(24))) { c in
                    Circle().fill(c.status == .done ? Tone.done.opacity(c.isNew ? 1 : 0.4) : Tone.of(c)).frame(width: 8, height: 8)
                }
            }
            Spacer()
        }.padding(.top, 18).frame(width: 44).frame(maxHeight: .infinity)
    }

    /// The slim strip for a bottom or top shelf: counts side by side, then one dot per chat.
    func stripH(_ w: Int, _ a: Int) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 3) {
                Image(systemName: "bolt.fill").font(.ui(9, .semibold))
                Text("\(w)").font(.num(13, .semibold))
            }.foregroundStyle(w == 0 ? Color.secondary : Tone.runText)
            HStack(spacing: 3) {
                Image(systemName: "bell.fill").font(.ui(9, .semibold))
                Text("\(a)").font(.num(13, .semibold))
            }.foregroundStyle(a == 0 ? Color.secondary : Tone.needText)
            Capsule().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 14)
            HStack(spacing: 5) {
                ForEach(Array(store.chats.prefix(12))) { c in
                    Circle().fill(c.status == .done ? Tone.done.opacity(c.isNew ? 1 : 0.4) : Tone.of(c)).frame(width: 8, height: 8)
                }
            }
        }.padding(.horizontal, 14).frame(height: 34)
    }

    func stripCount(_ n: Int, _ symbol: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(n)").font(.num(15, .semibold)).foregroundStyle(n == 0 ? Color.secondary : color)
            Image(systemName: symbol).font(.ui(9, .semibold)).foregroundStyle(n == 0 ? Color.secondary.opacity(0.6) : color)
        }
    }
}

// MARK: - Notch island

/// Where the notch is. A screen without one gets a small pill of the same height in the same spot.
enum Notch {
    static var screen: NSScreen { NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens[0] }
    static var width: CGFloat {
        let s = screen
        if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea { return s.frame.width - l.width - r.width }
        return 150
    }
    static var height: CGFloat {
        let s = screen
        return s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : max(24, s.frame.maxY - s.visibleFrame.maxY)
    }
    /// CPU, memory and free disk as a small dashboard in the open island (on unless turned off in the menu).
    static var showsStats: Bool { UserDefaults.standard.object(forKey: "notchStats") as? Bool ?? true }
    static let wing: CGFloat = 46          // how far the resting island reaches either side of the notch
    static let openWidth: CGFloat = 460
    static let restShoulder: CGFloat = 7, openShoulder: CGFloat = 18
    static let margin: CGFloat = 34          // room around the open island for its shadow and the spring's overshoot
    static var openHeight: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: "fullHeight"))
        return min(max(saved > 0 ? saved : 620, 460), screen.visibleFrame.height - 24)
    }
    /// The black shape's size in each state, shoulders included.
    static func size(open: Bool, alert: Bool) -> CGSize {
        if open { return CGSize(width: openWidth + 2 * openShoulder, height: openHeight) }
        if alert { return CGSize(width: max(360, width + 2 * wing) + 2 * restShoulder, height: height + 28) }
        return CGSize(width: width + 2 * wing + 2 * restShoulder, height: height)
    }
    /// Where that shape sits on the screen.
    static func rect(open: Bool, alert: Bool) -> NSRect {
        let f = screen.frame, z = size(open: open, alert: alert)
        return NSRect(x: f.midX - z.width / 2, y: f.maxY - z.height, width: z.width, height: z.height)
    }
}

/// The island's outline: shoulders that flare into the top of the screen, rounded at the bottom. Both radii animate.
struct NotchShape: Shape {
    var shoulder: CGFloat
    var corner: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(shoulder, corner) }
        set { shoulder = newValue.first; corner = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        let s = min(shoulder, r.width / 4), c = max(0, min(corner, r.height - s, r.width / 2 - s))
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + s, y: r.minY + s), control: CGPoint(x: r.minX + s, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + s, y: r.maxY - c))
        p.addQuadCurve(to: CGPoint(x: r.minX + s + c, y: r.maxY), control: CGPoint(x: r.minX + s, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - s - c, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - s, y: r.maxY - c), control: CGPoint(x: r.maxX - s, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - s, y: r.minY + s))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - s, y: r.minY))
        p.closeSubpath()
        return p
    }
}

extension Board {
    var islandBody: some View {
        let working = store.chats.filter { $0.status == .working }
        let action = store.chats.filter { $0.status == .action }
        let completed = store.chats.filter { $0.status == .done }
        let open = prefs.shown
        let size = Notch.size(open: open, alert: prefs.shownAlert != nil)
        let shape = NotchShape(shoulder: open ? Notch.openShoulder : Notch.restShoulder, corner: open ? 30 : 12)
        // the colour that says, at a glance, what is going on
        let glow: Color? = action.contains { !$0.optional } ? Tone.need : !action.isEmpty ? Tone.ask : !working.isEmpty ? Tone.run : nil
        let motion: Animation = open ? .spring(response: 0.44, dampingFraction: 0.76) : .spring(response: 0.24, dampingFraction: 0.94)

        return ZStack(alignment: .top) {
            stack(working, action, completed)
                .padding(.horizontal, 14).padding(.bottom, 10)
                .frame(width: Notch.openWidth, height: Notch.openHeight, alignment: .top)
                .overlay(alignment: .top) {
                    if perf.show && !perf.pinned && open {
                        PerfCard(perf: perf).padding(.horizontal, 14).padding(.top, Notch.height + 8)
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                    }
                }
                .opacity(open ? 1 : 0)
                .blur(radius: open ? 0 : 10)
                .scaleEffect(open ? 1 : 0.92, anchor: .top)
                .offset(y: open ? 0 : -10)
                .allowsHitTesting(open)
                .animation(open ? .easeOut(duration: 0.28).delay(0.07) : .easeIn(duration: 0.07), value: open)
            islandStrip(working.count, action)
                .opacity(open ? 0 : 1).allowsHitTesting(!open)
                .animation(open ? .easeOut(duration: 0.08) : .easeIn(duration: 0.14).delay(0.08), value: open)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipShape(shape)
        .background(
            shape.fill(Color.black)
                .shadow(color: (glow ?? .black).opacity(open ? 0.28 : glow == nil ? 0 : 0.85), radius: open ? 22 : 6, y: open ? 8 : 1)
                .shadow(color: .black.opacity(open ? 0.45 : 0), radius: 16, y: 10)
        )
        .contentShape(shape)
        .onHover { prefs.setHover($0) }
        .animation(motion, value: size)
        .animation(.easeInOut(duration: 0.3), value: glow)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.easeOut(duration: 0.16), value: perf.show)
        .animation(.easeOut(duration: 0.2), value: perf.pinned)
        .environment(\.colorScheme, .dark)
    }
}

/// A chat that just finished or started waiting on you: the island opens a little to say so.
struct IslandAlert: Equatable {
    let title: String
    let text: String
    let color: Color
}

extension Board {
    /// The resting island: running on the left of the notch, waiting on you on the right.
    func islandStrip(_ w: Int, _ action: [Chat]) -> some View {
        let tint: Color = action.contains { !$0.optional } ? Tone.need : Tone.ask
        let running = HStack(spacing: 3) {
            Image(systemName: "bolt.fill").font(.ui(10, .semibold))
            Text("\(w)").font(.num(12, .semibold)).contentTransition(.numericText()).animation(.spring(response: 0.3, dampingFraction: 0.7), value: w)
        }.foregroundStyle(w == 0 ? Color.white.opacity(0.35) : Tone.run)
        let waiting = HStack(spacing: 3) {
            Image(systemName: "bell.fill").font(.ui(10, .semibold))
            Text("\(action.count)").font(.num(12, .semibold)).contentTransition(.numericText()).animation(.spring(response: 0.3, dampingFraction: 0.7), value: action.count)
        }.foregroundStyle(action.isEmpty ? Color.white.opacity(0.35) : tint)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                running.frame(width: Notch.wing)
                Spacer(minLength: Notch.width)
                waiting.frame(width: Notch.wing)
            }
            .frame(width: Notch.width + 2 * Notch.wing, height: Notch.height)
            if let a = prefs.shownAlert {
                HStack(spacing: 6) {
                    Circle().fill(a.color).frame(width: 7, height: 7)
                    Text(a.title).font(.ui(11.5, .semibold)).foregroundStyle(Color.white).lineLimit(1)
                    Text(a.text).font(.ui(11.5, .medium)).foregroundStyle(a.color).lineLimit(1).fixedSize()
                }
                .padding(.horizontal, 14).frame(height: 28)
            }
        }
    }

    /// The mini dashboard above the chats: three tiles, each a number and a thin meter.
    var islandDash: some View {
        let free = freeDiskGB()
        let size = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity
        let share = free.flatMap { f in size.map { min(1, f / (Double($0) / 1e9)) } } ?? 0
        return HStack(spacing: 8) {
            dashTile("cpu", "CPU", "\(Int((perf.cpu * 100).rounded()))%", perf.cpu,
                     perf.cpu > 0.92 ? Tone.need : perf.cpu > 0.7 ? Tone.run : Tone.done)
            dashTile("memorychip", "RAM", "\(Int((perf.memFrac * 100).rounded()))%", perf.memFrac,
                     perf.pressure >= 4 ? Tone.need : perf.pressure >= 2 || perf.memFrac > 0.92 ? Tone.run : Tone.done)
            dashTile("internaldrive", "Free", free.map { $0 >= 1000 ? String(format: "%.1f TB", $0 / 1000) : String(format: "%.0f GB", $0) } ?? "—", share,
                     (free ?? 100) < 20 ? Tone.need : (free ?? 100) < 50 ? Tone.run : Tone.done)
        }
    }

    func dashTile(_ symbol: String, _ label: String, _ value: String, _ level: Double, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.ui(9.5, .semibold)).foregroundStyle(Color.secondary)
            Text(label).font(.ui(10.5, .medium)).foregroundStyle(Color.secondary)
            Capsule().fill(Color.white.opacity(0.10)).frame(height: 3)
                .overlay(alignment: .leading) {
                    GeometryReader { g in
                        Capsule().fill(color).frame(width: max(3, g.size.width * CGFloat(min(max(level, 0), 1))))
                    }
                }
                .animation(.easeOut(duration: 0.4), value: level)
            Text(value).font(.num(11.5, .semibold)).fixedSize().contentTransition(.numericText()).animation(.easeOut(duration: 0.25), value: value)
        }
        .lineLimit(1)
        .padding(.horizontal, 9).frame(height: 24).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.07)))
    }

    /// The top row of the open island: it flanks the notch.
    var islandTop: some View {
        HStack(spacing: 0) {
            HStack(spacing: 7) {
                if let ic = TileView.icon { Image(nsImage: ic).resizable().interpolation(.high).frame(width: 20, height: 20) }
                Text("Code Beacon").font(.ui(12.5, .semibold)).lineLimit(1)
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity)
            Spacer().frame(width: Notch.width + 8)
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                IconButton(symbol: "speedometer", help: "Hover for live CPU, memory and more. Click to keep it open.", dot: perf.health,
                           onHover: { perf.hover(icon: $0) }) { perf.togglePin() }
                IconButton(symbol: prefs.stay ? "pin.fill" : "pin", help: prefs.stay ? "Pinned open. Click to let it close again." : "Keep the island open",
                           on: prefs.stay) { prefs.stay.toggle() }
                IconButton(symbol: "gearshape", help: "Options: float, dock to an edge, the Dock icon or the menu bar") { prefs.showDockMenu?() }
            }.frame(maxWidth: .infinity)
        }
        .frame(height: Notch.height)
    }
}

// MARK: - Purge window

var purgeHandler: (([String], String) -> Void)?
var activeCLIsNow: () -> [String] = { [] }          // chats that are running or waiting: their projects are never "finished"

struct PurgeView: View {
    @ObservedObject var m: PurgeModel
    var close: () -> Void
    @State private var showKeeps = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            switch m.phase {
            case .setup: setup
            case .scanning: centered { VStack(spacing: 12) { ProgressView().controlSize(.large); Text(m.status).font(.ui(12)).foregroundStyle(Color.secondary) } }
            case .review: review
            case .purging: purging
            case .done: done
            }
        }
        .frame(width: 560, height: 720)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    func centered<C: View>(@ViewBuilder _ c: () -> C) -> some View { c().frame(maxWidth: .infinity, maxHeight: .infinity) }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles").font(.ui(17, .semibold)).foregroundStyle(Color.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LinearGradient(colors: [Tone.info, Color(nsColor: .systemIndigo)], startPoint: .topLeading, endPoint: .bottomTrailing)))
            VStack(alignment: .leading, spacing: 2) {
                Text("Purge").font(.ui(20, .semibold))
                Text(m.title).font(.ui(12)).foregroundStyle(Color.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 16)
    }

    // MARK: choose the types, before anything is searched
    var setup: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("What should Purge look for?").font(.ui(15, .semibold))
                        Text("Only the types you tick are searched. Scripts, code and documents are never listed.")
                            .font(.ui(11)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.horizontal, 4)
                    ForEach(purgeGroups, id: \.title) { g in
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 6) {
                                Text(g.title).font(.ui(12, .semibold))
                                if !g.note.isEmpty { Text(g.note).font(.ui(11)).foregroundStyle(Color.secondary) }
                            }
                            ForEach(g.kinds) { typeRow($0) }
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
                    }
                }.padding(.horizontal, 22).padding(.vertical, 16)
            }
            Hairline()
            HStack(spacing: 10) {
                Button("Cancel") { close() }.buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(Color.secondary).padding(.horizontal, 8)
                Spacer()
                Button { m.saveTypes(); m.scan() } label: {
                    Text(m.want.isEmpty ? "Tick at least one type" : "Search \(m.want.count) type\(m.want.count == 1 ? "" : "s")")
                        .font(.ui(12.5, .semibold)).foregroundStyle(Color.white).lineLimit(1).fixedSize()
                        .padding(.horizontal, 18).padding(.vertical, 9).contentShape(Capsule())
                }
                .buttonStyle(.plain).glassShape(Capsule(), interactive: true, tint: m.want.isEmpty ? Color.gray : Tone.info)
                .disabled(m.want.isEmpty)
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
        }
    }

    func typeRow(_ k: PurgeKind) -> some View {
        let on = m.want.contains(k)
        return Button { if on { m.want.remove(k) } else { m.want.insert(k) } } label: {
            HStack(spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.ui(18)).foregroundStyle(on ? Color.accentColor : Color.secondary).frame(width: 24)
                Image(systemName: k.symbol).font(.ui(12, .medium)).foregroundStyle(k.careful ? Tone.runText : Tone.infoText).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(k.title).font(.ui(12.5, .medium))
                        if let w = k.warning { warningTag(w) }
                    }
                    Text(k.blurb).font(.ui(10.5)).foregroundStyle(Color.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    func warningTag(_ t: String) -> some View {
        Text(t).font(.ui(9.5, .semibold)).foregroundStyle(Tone.runText).padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Tone.run.opacity(0.15)))
    }

    // MARK: review
    var review: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    summary
                    if !m.busy.isEmpty { busyNote }
                    Button { m.phase = .setup } label: {
                        Label("Change file types", systemImage: "line.3.horizontal.decrease.circle").font(.ui(12, .medium)).foregroundStyle(Tone.infoText).contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.horizontal, 4)
                    ForEach(PurgeKind.allCases.filter { !m.items($0).isEmpty }) { kindCard($0) }
                    let none = PurgeKind.allCases.filter { m.want.contains($0) && m.items($0).isEmpty }
                    if !none.isEmpty {
                        Text("Nothing found for: " + none.map { $0.title }.joined(separator: ", ")).font(.ui(11)).foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    }
                    keepsCard
                }.padding(.horizontal, 22).padding(.vertical, 16)
            }
            Hairline()
            footer
        }
    }

    var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Frees up to").font(.ui(11, .medium)).foregroundStyle(Color.secondary)
                    Text(sizeStr(m.selectedKB)).font(.system(size: 34, weight: .semibold).monospacedDigit())
                    Text("of \(sizeStr(m.totalKB)) found · \(m.selected.count) of \(m.items.count) selected")
                        .font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(1)
                }
                Spacer()
                Segmented(items: [("bolt.fill", "Quick"), ("flame.fill", "Deep"), ("slider.horizontal.3", "Custom")], sel: Binding(get: { m.preset }, set: { m.applyPreset($0) }), small: true)
                    .frame(width: 230)
            }
            Bar(color: Tone.info, value: m.totalKB > 0 ? max(0.02, Double(m.selectedKB) / Double(m.totalKB)) : 0.02, height: 4)
            Text(m.preset == 0 ? "Quick ticks leftovers that rebuild or are superseded. Raw files and finished projects stay."
                 : m.preset == 1 ? "Deep ticks everything listed, including raw files. Finished projects are only ticked by hand."
                 : "Pick exactly what you want below.")
                .font(.ui(11)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).surface()
    }

    var busyNote: some View {
        Badge(symbol: "gearshape.fill", text: "\(m.busy.count) folder\(m.busy.count == 1 ? " is" : "s are") busy right now (a render or process is running) and \(m.busy.count == 1 ? "was" : "were") skipped.", color: Tone.runText)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading).surface(tint: Tone.run, radius: 10)
    }

    func checkbox(_ s: Double, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: s == 1 ? "checkmark.circle.fill" : s == 0.5 ? "minus.circle.fill" : "circle").font(.ui(18))
                .foregroundStyle(s > 0 ? Color.accentColor : Color.secondary).frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    func kindCard(_ k: PurgeKind) -> some View {
        let open = m.expanded.contains(k)
        let list = m.items(k)
        let multi = m.projects.count > 1
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                checkbox(m.state(k)) { m.toggleKind(k) }
                Image(systemName: k.symbol).font(.ui(13, .medium)).foregroundStyle(k.careful ? Tone.runText : Tone.infoText)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill((k.careful ? Tone.run : Tone.info).opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(k.title).font(.ui(13, .semibold))
                        if let w = k.warning { warningTag(w) }
                    }
                    Text(k.blurb).font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(sizeStr(m.kb(k))).font(.num(13, .semibold))
                    Text("\(list.count) item\(list.count == 1 ? "" : "s")").font(.ui(10.5)).foregroundStyle(Color.secondary)
                }
                Image(systemName: "chevron.right").font(.ui(10, .semibold)).foregroundStyle(Color.secondary).rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.18)) { if open { m.expanded.remove(k) } else { m.expanded.insert(k) } } }
            if open {
                VStack(alignment: .leading, spacing: 7) {
                    Hairline().padding(.top, 10)
                    ForEach(list.prefix(40)) { it in
                        HStack(spacing: 8) {
                            Button { m.toggle(it.id) } label: {
                                Image(systemName: it.on ? "checkmark.square.fill" : "square").font(.ui(13)).foregroundStyle(it.on ? Color.accentColor : Color.secondary)
                            }.buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((multi ? (it.project as NSString).lastPathComponent + " › " : "") + it.rel).font(.ui(11.5)).lineLimit(1).truncationMode(.middle)
                                Text(it.why).font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(sizeStr(it.kb)).font(.num(11.5)).foregroundStyle(Color.secondary)
                            SmallButton(symbol: "magnifyingglass", help: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: it.path)]) }
                        }
                    }
                    if list.count > 40 { Text("and \(list.count - 40) more, all covered by the checkbox above").font(.ui(11)).foregroundStyle(Color.secondary) }
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
    }

    var keepsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill").font(.ui(15)).foregroundStyle(Tone.doneText)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Always kept").font(.ui(13, .semibold))
                    Text("\(m.keeps.filter { !$0.isCover }.count) final render\(m.keeps.filter { !$0.isCover }.count == 1 ? "" : "s"), \(m.keeps.filter { $0.isCover }.count) cover\(m.keeps.filter { $0.isCover }.count == 1 ? "" : "s"), plus app and site assets, code, scripts and documents. Only files Claude created or worked on (read from \(m.chatsRead) chats) are ever listed, so your own footage is never offered. Anything changed in the last 2 hours is skipped.")
                        .font(.ui(11)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !m.keeps.isEmpty { Image(systemName: "chevron.right").font(.ui(10, .semibold)).foregroundStyle(Color.secondary).rotationEffect(.degrees(showKeeps ? 90 : 0)) }
            }
            .contentShape(Rectangle()).onTapGesture { if !m.keeps.isEmpty { withAnimation(.easeInOut(duration: 0.18)) { showKeeps.toggle() } } }
            if showKeeps {
                Hairline()
                ForEach(m.keeps.prefix(30)) { k in
                    HStack(spacing: 8) {
                        Image(systemName: k.isCover ? "photo" : "film").font(.ui(10)).foregroundStyle(Tone.doneText).frame(width: 14)
                        Text(k.name).font(.ui(11.5)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(sizeStr(k.kb)).font(.num(11.5)).foregroundStyle(Color.secondary)
                    }
                }
                if m.keeps.count > 30 { Text("and \(m.keeps.count - 30) more").font(.ui(11)).foregroundStyle(Color.secondary) }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).surface(tint: Tone.done, radius: 12)
    }

    var footer: some View {
        VStack(spacing: 10) {
            if !m.units.isEmpty {
                Toggle(isOn: $m.backup) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Back up final renders to the Desktop first").font(.ui(12, .medium))
                        Text("Copies each final video and cover to Desktop › Code Beacon Finals, then checks the copy.").font(.ui(10.5)).foregroundStyle(Color.secondary)
                    }
                }.toggleStyle(.switch).controlSize(.small)
            }
            Text("Everything goes to the Trash, so you can put it back.").font(.ui(11)).foregroundStyle(Color.secondary).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                Button("Cancel") { close() }.buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(Color.secondary).padding(.horizontal, 8)
                Spacer()
                Button { m.purge() } label: {
                    Text(m.selected.isEmpty ? "Nothing selected" : "Move \(m.selected.count) item\(m.selected.count == 1 ? "" : "s") · \(sizeStr(m.selectedKB)) to Trash")
                        .font(.ui(12.5, .semibold)).foregroundStyle(Color.white).lineLimit(1).fixedSize()
                        .padding(.horizontal, 18).padding(.vertical, 9).contentShape(Capsule())
                }
                .buttonStyle(.plain).glassShape(Capsule(), interactive: true, tint: m.selected.isEmpty ? Color.gray : Tone.need)
                .disabled(m.selected.isEmpty)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 14)
    }

    // MARK: purging / done
    var purging: some View {
        centered {
            VStack(spacing: 14) {
                Text("Moving to the Trash…").font(.ui(16, .semibold))
                Bar(color: Tone.info, value: max(0.02, m.progress), height: 6).frame(width: 300)
                Text("\(m.trashed) items · \(sizeStr(m.freedKB)) so far").font(.num(12)).foregroundStyle(Color.secondary)
            }
        }
    }

    var done: some View {
        centered {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(Tone.done)
                Text("Freed \(sizeStr(m.freedKB))").font(.system(size: 28, weight: .semibold).monospacedDigit())
                Text("\(m.trashed) item\(m.trashed == 1 ? "" : "s") moved to the Trash. Your finals were not touched.").font(.ui(12)).foregroundStyle(Color.secondary)
                if !m.failures.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(m.failures.count) problem\(m.failures.count == 1 ? "" : "s"):").font(.ui(11, .semibold)).foregroundStyle(Tone.needText)
                        ForEach(Array(m.failures.prefix(4)), id: \.self) { Text($0).font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(2) }
                    }.padding(10).frame(maxWidth: 440, alignment: .leading).surface(tint: Tone.need, radius: 10)
                }
                HStack(spacing: 10) {
                    Button("Scan again") { m.scan() }.buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(Tone.infoText)
                    Button { close() } label: {
                        Text("Done").font(.ui(12.5, .semibold)).foregroundStyle(Color.white).padding(.horizontal, 22).padding(.vertical, 8).contentShape(Capsule())
                    }.buttonStyle(.plain).glassShape(Capsule(), interactive: true, tint: Tone.info)
                }.padding(.top, 6)
            }
        }
    }
}

/// The text beside the menu bar icon: running and needs-you counts, plus an orange dot while an update is waiting.
func statusTitle(_ running: Int, _ need: Int, update: Bool) -> NSAttributedString {
    let counts = [running > 0 ? "\(running)" : nil, need > 0 ? "\(need)!" : nil].compactMap { $0 }.joined(separator: " · ")
    let font = NSFont.menuBarFont(ofSize: 0)
    let out = NSMutableAttributedString(string: counts.isEmpty ? "" : " " + counts, attributes: [.font: font])
    if update { out.append(NSAttributedString(string: " ●", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.systemOrange, .baselineOffset: 2])) }
    return out
}

// MARK: - What's new (shown once after an update)

/// Newest first. Add an entry here with every release; keep it the same as the README's "What's new".
let releaseNotes: [(version: String, items: [(symbol: String, title: String, text: String)])] = [
    ("0.9", [
        ("rectangle.topthird.inset.filled", "Notch island", "Code Beacon can live in the notch. Hover to open it, move away and it closes. Pick it under Position."),
        ("gauge.with.dots.needle.50percent", "Your Mac at a glance", "The open island shows CPU, memory and free disk space along the top."),
        ("checkmark.circle", "Your call", "Optional questions turn purple, with a Mark done button."),
        ("internaldrive", "Clear storage from a chat", "Jumps to that chat's folder in Storage. Nothing is deleted by the button."),
        ("rectangle.compress.vertical", "Tidier cards", "Less empty space, so more of your chats fit."),
        ("wrench.and.screwdriver", "Fixed", "Compact no longer compacts before the handoff is written, and stopped tasks no longer show as running."),
    ]),
    ("0.8", [
        ("cylinder.split.1x2", "Supabase Connections", "One named connection per project, all signed in at once. Find it in the gear menu."),
        ("bubble.left.and.text.bubble.right", "Pick a chat for each connection", "The chat opens with a line telling it which connection to use. You press Enter."),
        ("lock", "Read-only by default", "New connections only read until you allow writing."),
    ]),
    ("0.7.1", [
        ("bell.badge", "You'll know when there's an update", "One macOS notification for each new version. It shows up as Script Editor."),
        ("circle.fill", "A dot in the menu bar", "An orange dot stays beside the icon until you update, with Update at the top of the menu."),
    ]),
    ("0.7", [
        ("arrow.down.right.and.arrow.up.left", "Compact without losing the thread", "A button on each chat saves a handoff file, has Claude complete it, then compacts. You press Enter."),
        ("gauge.with.dots.needle.67percent", "Auto-compact at 600k or 1M", "Choose it from the gear menu."),
        ("film.stack", "Clear media, keep the project", "Finished projects lose their videos, audio and images. Scripts, code and documents stay."),
        ("checkmark.shield", "Clear safe files only", "Just the files it can justify, each with its reason."),
        ("internaldrive", "Storage finds more of your work", "Folders a chat wrote into now show up, wherever the chat was started."),
        ("wrench.and.screwdriver", "Fixed", "Chats no longer look like they're running after a compact."),
    ]),
    ("0.6.2", [
        ("checklist", "Purge asks first", "Pick the file types to look for. Raw files, caches and finished projects are off unless you turn them on."),
        ("waveform", "Test & old audio", "A new type for test takes and earlier versions."),
    ]),
]

struct WhatsNewView: View {
    var close: () -> Void
    var body: some View {
        let note = releaseNotes.first { $0.version == appVersion } ?? releaseNotes[0]
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                if let data = Data(base64Encoded: beaconIconPNG), let icon = NSImage(data: data) {
                    Image(nsImage: icon).resizable().interpolation(.high).frame(width: 56, height: 56)
                }
                Text("What's new in Code Beacon \(note.version)").font(.ui(18, .semibold))
            }.padding(.top, 34).padding(.bottom, 18)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(note.items, id: \.title) { it in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: it.symbol).font(.ui(15, .medium)).foregroundStyle(Tone.infoText).frame(width: 26, height: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(it.title).font(.ui(13, .semibold))
                                Text(it.text).font(.ui(12)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }.padding(.horizontal, 28).padding(.bottom, 16)
            }
            Hairline()
            HStack {
                Button("All release notes") { if let u = URL(string: "https://github.com/rajeevkugan/code-beacon/releases") { NSWorkspace.shared.open(u) } }
                    .buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(Tone.infoText)
                Spacer()
                Button { close() } label: {
                    Text("Got it").font(.ui(12.5, .semibold)).foregroundStyle(Color.white).padding(.horizontal, 24).padding(.vertical, 8).contentShape(Capsule())
                }.buttonStyle(.plain).background(Capsule().fill(Color.accentColor))
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 420, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

final class WhatsNewController {
    static let shared = WhatsNewController()
    var window: NSWindow?
    /// Once per version, and only if there are notes for it.
    func showIfUpdated() {
        let d = UserDefaults.standard
        if d.string(forKey: "seenVersion") == appVersion { return }
        d.set(appVersion, forKey: "seenVersion")
        if releaseNotes.contains(where: { $0.version == appVersion }) { show() }
    }
    func show() {
        window?.close()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: WhatsNewView(close: { [weak self] in self?.window?.close() }))
        w.center()
        w.level = .floating
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Supabase connections (one named connection per project, all signed in at once)

struct DBConnection: Identifiable, Equatable {
    let name: String
    var ref: String            // "" = every project of the organization chosen at sign-in
    var readOnly: Bool
    var id: String { name }
    var url: String { supabaseURL(ref: ref, readOnly: readOnly) }
}

func supabaseURL(ref: String, readOnly: Bool) -> String {
    var q: [String] = []
    if !ref.isEmpty { q.append("project_ref=\(ref)") }
    if readOnly { q.append("read_only=true") }
    return "https://mcp.supabase.com/mcp" + (q.isEmpty ? "" : "?" + q.joined(separator: "&"))
}

/// The Supabase connections in Claude Code's user settings (~/.claude.json). Only names and addresses are read.
func readConnections(_ file: String = NSHomeDirectory() + "/.claude.json") -> [DBConnection] {
    guard let d = FileManager.default.contents(atPath: file), let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let servers = j["mcpServers"] as? [String: Any] else { return [] }
    return servers.compactMap { name, v -> DBConnection? in
        guard let u = (v as? [String: Any])?["url"] as? String, let c = URLComponents(string: u), c.host == "mcp.supabase.com" else { return nil }
        let items = c.queryItems ?? []
        return DBConnection(name: name, ref: items.first { $0.name == "project_ref" }?.value ?? "", readOnly: items.first { $0.name == "read_only" }?.value == "true")
    }.sorted { $0.name < $1.name }
}

func claudeCLI() -> String? {
    [NSHomeDirectory() + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// Runs Claude Code's own command (never a shell), from the home folder.
func runClaude(_ args: [String]) -> (ok: Bool, out: String) {
    guard let exe = claudeCLI() else { return (false, "The claude command wasn't found.") }
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
    p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return (false, error.localizedDescription) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if p.isRunning { p.terminate() } }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus == 0, String(decoding: d, as: UTF8.self))
}

func validConnectionName(_ s: String) -> Bool { s.range(of: "^[a-z0-9][a-z0-9-]{1,40}$", options: .regularExpression) != nil }
func validProjectRef(_ s: String) -> Bool { s.isEmpty || s.range(of: "^[a-z0-9]{20}$", options: .regularExpression) != nil }

/// The recent chats, for picking one inside the Connections window.
var chatsNow: () -> [Chat] = { [] }

func connectionLine(_ name: String) -> String { "Use the \(name) connection for Supabase in this chat, and no other Supabase connection." }

final class ConnectionsModel: ObservableObject {
    /// connection name -> ids of the chats it was sent to, newest first
    @Published var sentTo: [String: [String]] = (UserDefaults.standard.dictionary(forKey: "connectionChats") as? [String: [String]]) ?? [:] {
        didSet { UserDefaults.standard.set(sentTo, forKey: "connectionChats") }
    }

    /// Titles are remembered too, so the selection still reads properly once a chat leaves the recent list.
    @Published var titles: [String: String] = (UserDefaults.standard.dictionary(forKey: "connectionChatTitles") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(titles, forKey: "connectionChatTitles") }
    }

    /// The chat selected for a connection: its id and the best title we have.
    func selected(_ name: String) -> (id: String, title: String, chat: Chat?)? {
        guard let id = sentTo[name]?.first else { return nil }
        let chat = chatsNow().first { $0.id == id }
        return (id, chat?.title ?? titles[id] ?? "Chat", chat)
    }

    /// One chat per connection and one connection per chat.
    func use(_ c: DBConnection, in chat: Chat) {
        for k in Array(sentTo.keys) where sentTo[k]?.first == chat.id { sentTo[k] = nil }
        sentTo[c.name] = [chat.id]
        titles[chat.id] = chat.title
        send(c, to: chat)
    }

    func send(_ c: DBConnection, to chat: Chat) {
        message = "Opening “\(chat.title)”. Check the line is there, then press Enter. A chat opened before this connection was added needs the Claude app restarted."
        Compactor.shared.deliver(connectionLine(c.name), to: chat, what: "The connection line") {}
    }

    func pickChat(_ c: DBConnection) {
        let menu = NSMenu()
        let chats = chatsNow()
        if chats.isEmpty { menu.addItem(blockItem("No recent chats", enabled: false) {}) }
        for (title, status) in [("Needs you", Chat.Status.action), ("Running", .working), ("Recent", .done)] {
            let group = chats.filter { $0.status == status }.prefix(status == .done ? 15 : 10)
            if group.isEmpty { continue }
            let head = NSMenuItem(title: title, action: nil, keyEquivalent: ""); head.isEnabled = false
            menu.addItem(head)
            for chat in group {
                menu.addItem(blockItem("   " + clip(chat.title, 48) + "  ·  " + chat.cwd, on: sentTo[c.name]?.first == chat.id) { [weak self] in self?.use(c, in: chat) })
            }
        }
        menu.addItem(.separator())
        if let sel = selected(c.name) {
            if let chat = sel.chat { menu.addItem(blockItem("Send the line to “\(clip(sel.title, 30))” again") { [weak self] in self?.send(c, to: chat) }) }
            menu.addItem(blockItem("Clear selection") { [weak self] in self?.sentTo[c.name] = nil })
        }
        menu.addItem(blockItem("Just copy the line") { [weak self] in self?.copyPrompt(c) })
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @Published var list: [DBConnection] = []
    @Published var status: [String: String] = [:]      // name -> "Connected", "Needs sign-in", "Unreachable"
    @Published var busy = false
    @Published var message = ""
    @Published var newName = ""
    @Published var newRef = ""
    @Published var newReadOnly = true
    private let q = DispatchQueue(label: "connections", qos: .userInitiated)

    func reload() {
        list = readConnections()
        for c in list {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let r = runClaude(["mcp", "get", c.name]).out
                let s = r.contains("Needs authentication") ? "Needs sign-in" : r.contains("✔ Connected") ? "Connected" : "Unreachable"
                DispatchQueue.main.async { self?.status[c.name] = s }
            }
        }
    }

    /// Signing in happens in Terminal: Claude Code opens the browser, and the user approves there.
    func signIn(_ name: String) {
        guard validConnectionName(name), let exe = claudeCLI() else { message = "Couldn't start the sign-in."; return }
        let dir = NSHomeDirectory() + "/Library/Application Support/CodeBeacon"
        let file = dir + "/sign-in.command"
        let script = "#!/bin/sh\ncd \"$HOME\"\n\"\(exe)\" mcp login \(name)\necho\necho 'You can close this window.'\n"
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try script.write(toFile: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file)
            NSWorkspace.shared.open(URL(fileURLWithPath: file))
            message = "A Terminal window opened. Approve in your browser (pick the right organization), then press Refresh."
        } catch { message = "Couldn't start the sign-in (\(error.localizedDescription))." }
    }

    private func change(_ say: String, _ work: @escaping () -> (Bool, String)) {
        busy = true; message = ""
        q.async { [weak self] in
            let (ok, out) = work()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busy = false
                self.message = ok ? say : "That didn't work: " + String(out.suffix(200))
                self.status = [:]
                self.reload()
            }
        }
    }

    func add() {
        var name = newName.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-")
        if !name.hasPrefix("supabase-") { name = "supabase-" + name }
        let ref = newRef.lowercased().trimmingCharacters(in: .whitespaces)
        if newName.trimmingCharacters(in: .whitespaces).isEmpty || !validConnectionName(name) { message = "Give it a short name: letters, numbers and dashes."; return }
        if !validProjectRef(ref) { message = "A project ref is 20 letters and numbers (Supabase › Project Settings › General). Leave it empty for the whole organization."; return }
        if list.contains(where: { $0.name == name }) { message = "There is already a connection called \(name)."; return }
        let url = supabaseURL(ref: ref, readOnly: newReadOnly)
        newName = ""; newRef = ""; newReadOnly = true
        change("Added \(name). Press Sign in.") { let r = runClaude(["mcp", "add", "--scope", "user", "--transport", "http", name, url]); return (r.ok, r.out) }
    }

    func confirm(_ title: String, _ text: String, _ button: String) -> Bool {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text; a.alertStyle = .warning
        a.addButton(withTitle: button); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }

    func setReadOnly(_ c: DBConnection, _ on: Bool) {
        guard validConnectionName(c.name), on != c.readOnly else { return }
        let text = on ? "Chats will only be able to read this database."
                      : "Chats will be able to change this database, its storage and functions."
        if !confirm(on ? "Make \(c.name) read-only?" : "Let chats write through \(c.name)?", text + "\n\nYou'll need to sign in to it again.", on ? "Make read-only" : "Allow writing") { return }
        let url = supabaseURL(ref: c.ref, readOnly: on)
        change("Changed \(c.name). Press Sign in, then start a new chat.") {
            let gone = runClaude(["mcp", "remove", c.name, "-s", "user"])
            if !gone.ok { return (false, gone.out) }
            let r = runClaude(["mcp", "add", "--scope", "user", "--transport", "http", c.name, url])
            if !r.ok { _ = runClaude(["mcp", "add", "--scope", "user", "--transport", "http", c.name, c.url]) }   // put the old one back
            return (r.ok, r.out)
        }
    }

    func remove(_ c: DBConnection) {
        guard validConnectionName(c.name), confirm("Remove \(c.name)?", "Chats will no longer have this connection. Your Supabase project is not touched.", "Remove") else { return }
        change("Removed \(c.name).") {
            _ = runClaude(["mcp", "logout", c.name])
            let r = runClaude(["mcp", "remove", c.name, "-s", "user"]); return (r.ok, r.out)
        }
    }

    func copyPrompt(_ c: DBConnection) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(connectionLine(c.name), forType: .string)
        message = "Copied. Paste it into the chat that should use \(c.name)."
    }
}

struct ConnectionsView: View {
    @ObservedObject var m: ConnectionsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Supabase connections").font(.ui(18, .semibold))
                    Text("All stay signed in together. New chats can use any of them.").font(.ui(11.5)).foregroundStyle(Color.secondary)
                }
                Spacer()
                Button("Refresh") { m.status = [:]; m.reload() }.buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(Tone.infoText)
            }.padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 14)
            Hairline()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    if m.list.isEmpty { Text("No Supabase connections yet. Add one below.").font(.ui(12)).foregroundStyle(Color.secondary) }
                    ForEach(m.list) { row($0) }
                    addCard
                }.padding(.horizontal, 22).padding(.vertical, 14)
            }
            if !m.message.isEmpty {
                Hairline()
                Text(m.message).font(.ui(11.5)).foregroundStyle(Color.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 22).padding(.vertical, 10)
            }
        }
        .frame(width: 520, height: 640, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .disabled(m.busy)
    }

    func row(_ c: DBConnection) -> some View {
        let s = m.status[c.name] ?? "Checking…"
        let color = s == "Connected" ? Tone.done : s == "Checking…" ? Color.gray : Tone.need
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusDot(color: color, pulse: false)
                Text(c.name).font(.ui(13, .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(s).font(.ui(11, .medium)).foregroundStyle(Color.secondary)
            }
            Text((c.ref.isEmpty ? "Every project in the organization you signed in to" : "Project \(c.ref)") + " · " + (c.readOnly ? "read-only" : "can make changes"))
                .font(.ui(11)).foregroundStyle(c.readOnly ? Color.secondary : Tone.runText).lineLimit(1)
            let sel = m.selected(c.name)
            HStack(spacing: 6) {
                Text("Chat").font(.ui(11)).foregroundStyle(Color.secondary)
                Button { m.pickChat(c) } label: {
                    HStack(spacing: 6) {
                        if let chat = sel?.chat { StatusDot(color: Tone.of(chat.status), pulse: false) }
                        Text(sel?.title ?? "Choose chat…").font(.ui(11.5, sel == nil ? .regular : .semibold)).lineLimit(1)
                            .foregroundStyle(sel == nil ? Color.secondary : Color.primary)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down").font(.ui(9, .semibold)).foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help("Pick a chat: it opens with a line telling it to use this connection. You press Enter.")
                if let sel = sel {
                    SmallButton(symbol: "arrow.up.right", help: "Open this chat") { if let u = URL(string: "claude://claude.ai/epitaxy/\(sel.id)") { NSWorkspace.shared.open(u) } }
                }
            }
            HStack(spacing: 6) {
                Chip(symbol: "person.badge.key", title: s == "Connected" ? "Sign in again" : "Sign in", help: "Opens Terminal and your browser to approve") { m.signIn(c.name) }
                Chip(symbol: c.readOnly ? "lock.open" : "lock", title: c.readOnly ? "Allow writing" : "Read-only", help: "Change what chats may do through this connection") { m.setReadOnly(c, !c.readOnly) }
                Spacer(minLength: 0)
                Chip(symbol: "trash", title: "Remove", help: "Remove this connection from Claude") { m.remove(c) }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
    }

    var addCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add a connection").font(.ui(12.5, .semibold))
            TextField("Name, for example clientx", text: $m.newName).textFieldStyle(.roundedBorder).font(.ui(12))
            TextField("Project ref (leave empty for the whole organization)", text: $m.newRef).textFieldStyle(.roundedBorder).font(.ui(12))
            HStack {
                Toggle("Read-only", isOn: $m.newReadOnly).toggleStyle(.checkbox).font(.ui(12))
                Spacer()
                Chip(symbol: "plus", title: "Add", help: "Add it to Claude Code") { m.add() }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).surface()
    }
}

final class ConnectionsController {
    static let shared = ConnectionsController()
    var window: NSWindow?
    func show() {
        window?.close()
        let m = ConnectionsModel()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: ConnectionsView(m: m))
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        m.reload()
    }
}

final class PurgeWindowController {
    var window: NSWindow?
    func show(projects: [String], title: String, allowedRoot: String, onFinished: @escaping () -> Void) {
        window?.close()
        let m = PurgeModel(projects: projects, title: title, allowedRoot: allowedRoot)
        m.onFinished = onFinished
        let host = NSHostingView(rootView: PurgeView(m: m, close: { [weak self] in self?.window?.close() }))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 720), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.center()
        w.level = .floating
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}

/// A menu item that runs a closure.
final class BlockItem: NSMenuItem {
    var block: (() -> Void)?
    @objc func fire() { block?() }
}
func blockItem(_ title: String, on: Bool = false, enabled: Bool = true, _ b: @escaping () -> Void) -> NSMenuItem {
    let i = BlockItem(title: title, action: enabled ? #selector(BlockItem.fire) : nil, keyEquivalent: "")
    i.target = i; i.block = b; i.state = on ? .on : .off
    return i
}

/// Where our icon sits in the Dock. Asks the Dock itself through the Accessibility API, so it needs that permission.
enum DockIcon {
    static var cached: NSRect?
    static var at = Date.distantPast
    static var busy = false
    /// Where the icon was last seen (from the Dock itself, or from where you clicked it). Kept across launches.
    static var saved: NSRect? = {
        guard let s = UserDefaults.standard.string(forKey: "dockIconRect") else { return nil }
        let r = NSRectFromString(s)
        return r.isEmpty ? nil : r
    }()
    static func remember(_ r: NSRect) { saved = r; UserDefaults.standard.set(NSStringFromRect(r), forKey: "dockIconRect") }
    /// Never blocks the pointer. With Accessibility the Dock is asked on a background thread; without it, the spot you last
    /// clicked the icon (the icon doesn't move unless you rearrange the Dock) is used.
    static func frame() -> NSRect? {
        guard AXIsProcessTrusted() else { return saved }
        if !busy && Date().timeIntervalSince(at) > 0.5 {
            busy = true; at = Date()
            DispatchQueue.global(qos: .userInteractive).async {
                let r = lookup()
                DispatchQueue.main.async { cached = r; busy = false; if let r = r, r != saved { remember(r) } }
            }
        }
        return cached ?? saved
    }
    static func attr(_ e: AXUIElement, _ a: CFString) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a, &v) == .success ? v : nil
    }
    static func lookup() -> NSRect? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        let name = ProcessInfo.processInfo.processName
        for list in (attr(root, kAXChildrenAttribute as CFString) as? [AXUIElement]) ?? [] {
            for it in (attr(list, kAXChildrenAttribute as CFString) as? [AXUIElement]) ?? [] {
                guard (attr(it, kAXTitleAttribute as CFString) as? String) == name else { continue }
                var p = CGPoint.zero, sz = CGSize.zero
                guard let pv = attr(it, kAXPositionAttribute as CFString), let sv = attr(it, kAXSizeAttribute as CFString),
                      AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { continue }
                let top = NSScreen.screens.first?.frame.height ?? 0     // Accessibility counts from the top-left of the main screen
                return NSRect(x: p.x, y: top - p.y - sz.height, width: sz.width, height: sz.height)
            }
        }
        return nil
    }
}

/// The Dock icon: a dark glass tile with the beacon, the running count at the bottom left and the "needs you" count at the bottom right.
let beaconIconPNG = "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"

final class TileView: NSView {
    var running = 0, need = 0
    static let icon: NSImage? = Data(base64Encoded: beaconIconPNG).flatMap { NSImage(data: $0) }
    /// Small count pills in the icon's empty top corners: running (green) left, needs you (orange) right.
    func drawCounts() {
        let h = bounds.height * 0.17
        func pill(_ n: Int, _ c: NSColor, left: Bool) {
            guard n > 0 else { return }
            let t = "\(n)" as NSString
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: h * 0.68, weight: .bold), .foregroundColor: NSColor.black]
            let w = max(h, t.size(withAttributes: a).width + h * 0.6)
            let x = left ? bounds.width * 0.17 : bounds.width * 0.83 - w
            let r = NSRect(x: x, y: bounds.height * 0.70, width: w, height: h)
            c.setFill(); NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
            let sz = t.size(withAttributes: a)
            t.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2), withAttributes: a)
        }
        pill(running, NSColor(red: 0.30, green: 0.90, blue: 0.58, alpha: 1), left: true)
        pill(need, NSColor(red: 1.0, green: 0.62, blue: 0.20, alpha: 1), left: false)
    }
    override func draw(_ dirty: NSRect) {
        if let img = TileView.icon { img.draw(in: bounds); drawCounts(); return }
        let b = bounds.insetBy(dx: bounds.width * 0.05, dy: bounds.width * 0.05)
        let path = NSBezierPath(roundedRect: b, xRadius: b.width * 0.225, yRadius: b.width * 0.225)
        NSGradient(colors: [NSColor(red: 0.20, green: 0.23, blue: 0.31, alpha: 1), NSColor(red: 0.05, green: 0.06, blue: 0.10, alpha: 1)])?.draw(in: path, angle: -90)
        NSColor(white: 1, alpha: 0.16).setStroke(); path.lineWidth = 1.2; path.stroke()
        let cfg = NSImage.SymbolConfiguration(pointSize: b.width * 0.40, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(red: 0.30, green: 0.86, blue: 0.56, alpha: 1)]))
        if let img = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let sz = img.size
            img.draw(in: NSRect(x: b.midX - sz.width / 2, y: b.midY - sz.height / 2 + b.height * 0.07, width: sz.width, height: sz.height))
        }
        let font = NSFont.systemFont(ofSize: b.width * 0.19, weight: .bold)
        func text(_ t: String, _ c: NSColor, left: Bool) {
            let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: c]
            let w = (t as NSString).size(withAttributes: a).width
            (t as NSString).draw(at: NSPoint(x: left ? b.minX + b.width * 0.12 : b.maxX - b.width * 0.12 - w, y: b.minY + b.height * 0.07), withAttributes: a)
        }
        if running > 0 { text("\(running)", NSColor(red: 0.30, green: 0.86, blue: 0.56, alpha: 1), left: true) }
        if need > 0 { text("\(need)", NSColor(red: 1.0, green: 0.62, blue: 0.20, alpha: 1), left: false) }
    }
    func snapshot() -> NSImage {
        let img = NSImage(size: bounds.size)
        img.lockFocus(); draw(bounds); img.unlockFocus()
        return img
    }
}

final class Panel: NSPanel {
    override var canBecomeKey: Bool { false }
    // the notch island sits over the menu bar; every other position stays clear of it
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { level == .statusBar ? r : super.constrainFrameRect(r, to: screen) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: Panel!
    var item: NSStatusItem!
    let store = Store()
    let prefs = Prefs()
    let perf = Perf()
    let updater = Updater()
    var anchor: NSPoint?                 // the window's top-right corner: it stays put when the size changes
    var fullHeight: CGFloat = 620
    var animUntil = Date.distantPast
    var lastDock = 0
    var lastStatus: [String: Chat.Status] = [:]
    var islandWasOpen = false
    var shrinkWork: DispatchWorkItem?
    var leaveTimer: Timer?                       // runs only while the island is open
    var pointerWasInside = false

    func watchForLeaving(_ open: Bool) {
        if !open { leaveTimer?.invalidate(); leaveTimer = nil; pointerWasInside = false; return }
        if leaveTimer != nil { return }
        leaveTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self = self, self.prefs.isIsland, self.prefs.hovering else { return }
            if self.pointerOnPanelOrTrigger() { self.pointerWasInside = true; return }
            // opened from a menu with the pointer elsewhere, pinned, or mid-drag: leave it open
            guard self.pointerWasInside, !self.prefs.stay, NSEvent.pressedMouseButtons == 0 else { return }
            self.prefs.hoverWork?.cancel(); self.prefs.hovering = false
        }
    }
    var shrinkTarget = NSRect.zero
    var popShown = false, hidingPop = false, overTrigger = false
    var lastTile = (-1, -1)
    var axAsked = false
    var monitors: [Any] = []
    let tile = TileView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
    let purgeWindow = PurgeWindowController()
    let ud = UserDefaults.standard

    var visible: NSRect { (panel?.screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame }

    /// The size the window should have right now.
    func wantedSize() -> NSSize {
        let vf = visible
        if prefs.slim {
            let dots = min(store.chats.count, 24)
            return NSSize(width: 44, height: min(CGFloat(127 + 16 * max(dots, 3)), vf.height - 24))
        }
        return NSSize(width: 330, height: min(max(fullHeight, 460), vf.height - 24))
    }

    func applyLimits(_ s: NSSize) {
        panel.minSize = NSSize(width: s.width, height: prefs.slim ? s.height : 460)
        panel.maxSize = NSSize(width: s.width, height: prefs.slim ? s.height : 4000)
    }

    func layout() {
        let nw = store.chats.filter { $0.status == .working }.count, na = store.chats.filter { $0.status == .action }.count
        item?.button?.attributedTitle = statusTitle(nw, na, update: updater.latest != nil)
        item?.button?.toolTip = "\(nw) running · \(na) need you" + (updater.latest.map { " · version \($0) is available" } ?? "")
        refreshTile(nw, na)
        guard Date() >= animUntil else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.layout() }; return }
        if lastDock != prefs.dock {
            applyDockPolicy()
            if prefs.dock != 3 { DockIcon.cached = nil }
        }
        let modeChanged = lastDock != prefs.dock
        lastDock = prefs.dock
        panel.level = prefs.isIsland ? .statusBar : .floating
        if !prefs.isIsland { watchForLeaving(false); shrinkWork?.cancel(); shrinkTarget = .zero; if prefs.shown { prefs.shown = false }; islandWasOpen = false }
        panel.appearance = prefs.isIsland ? NSAppearance(named: .darkAqua) : nil
        panel.hasShadow = !prefs.isIsland          // the island draws its own
        watchForNews()
        if prefs.dock != 0 { layoutDocked(); return }
        panel.styleMask.insert(.resizable)
        panel.isMovableByWindowBackground = true
        popShown = false
        if !panel.isVisible || panel.alphaValue < 1 { panel.alphaValue = 1; panel.orderFrontRegardless() }
        let size = wantedSize()
        if !modeChanged && abs(panel.frame.width - size.width) < 0.5 && abs(panel.frame.height - size.height) < 0.5 { applyLimits(size); return }
        let vf = visible
        let tr = anchor ?? NSPoint(x: vf.maxX - 16, y: vf.maxY - 16)
        let ax = min(max(tr.x, vf.minX + size.width), vf.maxX), ay = min(max(tr.y, vf.minY + size.height), vf.maxY)
        anchor = NSPoint(x: ax, y: ay)
        let target = NSRect(x: ax - size.width, y: ay - size.height, width: size.width, height: size.height)
        panel.minSize = NSSize(width: 1, height: 1); panel.maxSize = NSSize(width: 10000, height: 10000)
        if panel.isVisible && (modeChanged || abs(panel.frame.width - size.width) > 1) {
            animUntil = Date().addingTimeInterval(0.34)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                panel.animator().setFrame(target, display: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.layout() }
        } else {
            panel.setFrame(target, display: true, animate: false)
            applyLimits(size)
        }
    }

    func screenFor(_ r: NSRect?) -> NSScreen {
        if let r = r, let sc = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: r.midX, y: r.midY)) }) { return sc }
        return panel?.screen ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// The thing the pop-up hangs from: the menu bar icon, or our icon in the Dock.
    func triggerRect() -> NSRect? {
        prefs.dock == 4 ? item.button?.window?.frame : DockIcon.frame()
    }

    /// Where the panel opens in the two pop-up modes.
    func popFrame() -> NSRect {
        let r = triggerRect()
        let sc = screenFor(r), vf = sc.visibleFrame, sf = sc.frame
        let w: CGFloat = 330, h = min(max(fullHeight, 460), vf.height - 24)
        func cx(_ v: CGFloat) -> CGFloat { min(max(v, vf.minX + 6), vf.maxX - w - 6) }
        func cy(_ v: CGFloat) -> CGFloat { min(max(v, vf.minY + 6), vf.maxY - h - 6) }
        if prefs.dock == 4 { return NSRect(x: cx((r?.midX ?? vf.maxX - 120) - w / 2), y: vf.maxY - h - 4, width: w, height: h) }
        if vf.minX - sf.minX > 20 { return NSRect(x: vf.minX + 4, y: cy((r?.midY ?? vf.midY) - h / 2), width: w, height: h) }      // Dock on the left
        if sf.maxX - vf.maxX > 20 { return NSRect(x: vf.maxX - w - 4, y: cy((r?.midY ?? vf.midY) - h / 2), width: w, height: h) } // Dock on the right
        return NSRect(x: cx((r?.midX ?? vf.midX) - w / 2), y: vf.minY + 2, width: w, height: h)                                    // Dock at the bottom
    }

    /// Dock icon / menu bar mode: the panel only exists while the pointer is on the trigger (or the panel); it fades in and out.
    func layoutPop() {
        if prefs.slim {
            guard panel.isVisible, !hidingPop else { return }
            hidingPop = true
            NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.18; panel.animator().alphaValue = 0 }) { [weak self] in
                guard let self = self else { return }
                self.hidingPop = false
                if self.prefs.slim { self.panel.orderOut(nil); self.popShown = false } else { self.panel.alphaValue = 1 }
            }
            return
        }
        if hidingPop { return }
        if panel.isVisible && popShown { return }
        panel.styleMask.remove(.resizable)
        panel.isMovableByWindowBackground = false
        panel.minSize = NSSize(width: 1, height: 1); panel.maxSize = NSSize(width: 10000, height: 10000)
        let target = popFrame()
        var start = target
        if let r = triggerRect() {                  // grow out of the icon, like a Dock stack
            let sc = screenFor(r), vf = sc.visibleFrame, sf = sc.frame
            if prefs.dock == 4 { start = NSRect(x: r.midX - 20, y: target.maxY - 30, width: 40, height: 30) }
            else if vf.minX - sf.minX > 20 { start = NSRect(x: target.minX, y: r.midY - 15, width: 40, height: 30) }
            else if sf.maxX - vf.maxX > 20 { start = NSRect(x: target.maxX - 40, y: r.midY - 15, width: 40, height: 30) }
            else { start = NSRect(x: r.midX - 20, y: target.minY, width: 40, height: 30) }
        }
        panel.setFrame(start, display: true, animate: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        popShown = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }
    }

    /// In island mode, a chat that finishes or starts waiting on you is announced for a few seconds.
    func watchForNews() {
        var now: [String: Chat.Status] = [:]
        for c in store.chats { now[c.id] = c.status }
        defer { if !now.isEmpty { lastStatus = now } }
        guard prefs.isIsland, !lastStatus.isEmpty,
              let c = store.chats.first(where: { lastStatus[$0.id] == .working && $0.status != .working }) else { return }
        let news = IslandAlert(title: String(c.title.prefix(28)),
                               text: c.status == .done ? "Done" : c.optional ? "Your call" : "Needs you",
                               color: c.status == .done ? Tone.done : Tone.of(c))
        DispatchQueue.main.async { [weak self] in
            self?.prefs.alert = news
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if self?.prefs.alert == news { self?.prefs.alert = nil } }
        }
    }

    /// The island's window never animates (SwiftUI draws the motion): it only has to be big enough.
    func layoutIsland() {
        let open = !prefs.slim
        var target = Notch.rect(open: open, alert: prefs.alert != nil)
        let pad = open ? Notch.margin : 10
        target = NSRect(x: target.minX - pad, y: target.minY - pad, width: target.width + 2 * pad, height: target.height + pad)
        panel.styleMask.remove(.resizable)
        panel.isMovableByWindowBackground = false
        panel.minSize = NSSize(width: 1, height: 1); panel.maxSize = NSSize(width: 10000, height: 10000)
        if open && !islandWasOpen { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        islandWasOpen = open
        watchForLeaving(open)
        let f = panel.frame
        let news = prefs.alert
        let draw = { [weak self] in
            guard let p = self?.prefs else { return }
            if p.shown != open { p.shown = open }
            if p.shownAlert != news { p.shownAlert = news }
        }
        if target.width >= f.width - 0.5 && target.height >= f.height - 0.5 {
            shrinkWork?.cancel(); shrinkWork = nil; shrinkTarget = .zero
            if f != target { panel.setFrame(target, display: true, animate: false) }
            DispatchQueue.main.async(execute: draw)          // one turn later, with the window already in place
        } else {
            draw()                                           // closing: the shape moves first, the window follows
            if shrinkTarget == target { return }
            shrinkWork?.cancel(); shrinkTarget = target
            let w = DispatchWorkItem { [weak self] in
                guard let self = self, self.prefs.isIsland else { return }
                self.panel.setFrame(target, display: true, animate: false); self.shrinkTarget = .zero
            }
            shrinkWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: w)
        }
    }

    /// Docked to a screen edge. Left/right: full height with a small inset. Bottom/top: a shelf, a small pill that rises into the full panel.
    func layoutDocked() {
        if prefs.isPop { layoutPop(); return }
        popShown = false
        if !panel.isVisible || panel.alphaValue < 1 { panel.alphaValue = 1; panel.orderFrontRegardless() }
        let vf = visible
        let full = !prefs.slim
        let target: NSRect
        if prefs.isIsland { layoutIsland(); return }
        if prefs.isHoriz {
            let w: CGFloat = full ? 330 : CGFloat(96 + 13 * min(max(store.chats.count, 3), 12))
            let h: CGFloat = full ? min(max(fullHeight, 460), vf.height - 24) : 34
            let c = (ud.object(forKey: "edgeX") as? Double).map { CGFloat($0) } ?? vf.midX
            let x = min(max(c - w / 2, vf.minX + 8), vf.maxX - w - 8)
            target = NSRect(x: x, y: prefs.dock == 2 ? vf.minY : vf.maxY - h, width: w, height: h)
        } else {
            let w: CGFloat = full ? 330 : 44, inset: CGFloat = 8
            target = NSRect(x: prefs.dock == 1 ? vf.maxX - w : vf.minX, y: vf.minY + inset, width: w, height: vf.height - 2 * inset)
        }
        panel.styleMask.remove(.resizable)
        panel.isMovableByWindowBackground = false
        let f = panel.frame
        if abs(f.minX - target.minX) < 0.5 && abs(f.minY - target.minY) < 0.5 && abs(f.width - target.width) < 0.5 && abs(f.height - target.height) < 0.5 { return }
        panel.minSize = NSSize(width: 1, height: 1); panel.maxSize = NSSize(width: 10000, height: 10000)
        if panel.isVisible {
            animUntil = Date().addingTimeInterval(0.34)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                panel.animator().setFrame(target, display: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.layout() }
        } else {
            panel.setFrame(target, display: true, animate: false)
        }
    }

    /// Put the window at its saved (or default top-right) spot at the right size, without animation.
    func place() {
        let vf = visible, s = wantedSize()
        let tr = anchor ?? NSPoint(x: vf.maxX - 16, y: vf.maxY - 16)
        let ax = min(max(tr.x, vf.minX + s.width), vf.maxX), ay = min(max(tr.y, vf.minY + s.height), vf.maxY)
        anchor = NSPoint(x: ax, y: ay)
        panel.minSize = NSSize(width: 1, height: 1); panel.maxSize = NSSize(width: 10000, height: 10000)
        panel.setFrame(NSRect(x: ax - s.width, y: ay - s.height, width: s.width, height: s.height), display: true, animate: false)
        applyLimits(s)
    }

    func remember() {
        guard Date() >= animUntil, prefs.dock == 0 else { return }
        let f = panel.frame
        anchor = NSPoint(x: f.maxX, y: f.maxY)
        ud.set(f.maxX, forKey: "anchorX"); ud.set(f.maxY, forKey: "anchorY")
        if !prefs.slim { fullHeight = f.height; ud.set(Double(f.height), forKey: "fullHeight") }
    }

    @objc func toggleCollapse() { prefs.collapsed.toggle() }
    @objc func floatFree() { prefs.collapsed = false; prefs.dock = 0 }
    @objc func dockLeft() { prefs.dock = -1 }
    @objc func dockRight() { prefs.dock = 1 }
    @objc func resetPosition() {
        prefs.dock = 0
        let vf = visible
        anchor = NSPoint(x: vf.maxX - 16, y: vf.maxY - 16)
        place()
        remember()
    }
    func setDock(_ n: Int) {
        if n == 0 { prefs.collapsed = false }
        else if (n == 2 || n == -2) && prefs.dock != n { prefs.collapsed = true }     // shelves start tucked away
        prefs.dock = n
    }

    /// Every place the panel can live.
    func positionMenu() -> NSMenu {
        let m = NSMenu()
        let d = prefs.dock
        m.addItem(blockItem("Float freely", on: d == 0) { [weak self] in self?.setDock(0) })
        m.addItem(blockItem("Left edge", on: d == -1) { [weak self] in self?.setDock(-1) })
        m.addItem(blockItem("Right edge", on: d == 1) { [weak self] in self?.setDock(1) })
        m.addItem(blockItem("Bottom edge, just above the Dock", on: d == 2) { [weak self] in self?.setDock(2) })
        m.addItem(blockItem("Top edge", on: d == -2) { [weak self] in self?.setDock(-2) })
        m.addItem(.separator())
        m.addItem(blockItem("Pops up from the Dock icon", on: d == 3) { [weak self] in self?.setDock(3) })
        m.addItem(blockItem("Drops down from the menu bar", on: d == 4) { [weak self] in self?.setDock(4) })
        m.addItem(blockItem("Notch island", on: d == 5) { [weak self] in self?.setDock(5) })
        return m
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu()
        if let v = updater.latest {
            menu.addItem(blockItem("● Update to \(v)…") { [weak self] in self?.updater.updateNow() })
            menu.addItem(.separator())
        }
        if !prefs.isPop && !prefs.isIsland { menu.addItem(withTitle: "Shrink / Expand", action: #selector(toggleCollapse), keyEquivalent: "").target = self }
        let pos = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
        pos.submenu = positionMenu()
        menu.addItem(pos)
        menu.addItem(compactWindowMenu())
        if prefs.isIsland {
            menu.addItem(blockItem("CPU, memory and disk dashboard", on: Notch.showsStats) { [weak self] in
                UserDefaults.standard.set(!Notch.showsStats, forKey: "notchStats")
                self?.prefs.objectWillChange.send(); self?.layout()
            })
        }
        menu.addItem(blockItem("Supabase Connections…") { ConnectionsController.shared.show() })
        menu.addItem(blockItem("Show in the Dock", on: ud.bool(forKey: "showDockIcon") || prefs.dock == 3, enabled: prefs.dock != 3) { [weak self] in
            guard let self = self else { return }
            self.ud.set(!self.ud.bool(forKey: "showDockIcon"), forKey: "showDockIcon")
            self.applyDockPolicy()
        })
        if prefs.dock == 3 && !AXIsProcessTrusted() {
            menu.addItem(blockItem("Track the Dock icon exactly (asks for Accessibility)…") { [weak self] in self?.askAccessibility() })
        }
        menu.addItem(withTitle: "Reset Position", action: #selector(resetPosition), keyEquivalent: "").target = self
        let delayItem = NSMenuItem()
        delayItem.view = DelaySliderView()
        menu.addItem(delayItem)
        menu.addItem(.separator())
        let about = menu.addItem(withTitle: "Code Beacon \(appVersion)", action: nil, keyEquivalent: ""); about.isEnabled = false
        menu.addItem(blockItem("What's New…") { WhatsNewController.shared.show() })
        menu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdates), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Code Beacon", action: #selector(quit), keyEquivalent: "q").target = self
        return menu
    }

    func showPositionMenu() { positionMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }

    @objc func statusClicked(_ sender: Any?) {
        let e = NSApp.currentEvent
        let right = e?.type == .rightMouseUp || (e?.modifierFlags.contains(.control) ?? false)
        if prefs.dock == 4 && !right {                      // menu bar mode: a click opens the panel; right-click gives the menu
            prefs.hoverWork?.cancel()
            prefs.hovering = true
            return
        }
        item.menu = buildMenu()
        item.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in self?.item.menu = nil }
    }

    // MARK: Dock icon

    func applyDockPolicy() {
        let want = ud.bool(forKey: "showDockIcon") || prefs.dock == 3
        let regular = NSApp.activationPolicy() == .regular
        if want != regular {
            NSApp.setActivationPolicy(want ? .regular : .accessory)
            if !prefs.isPop { panel.alphaValue = 1; panel.orderFrontRegardless() }
        }
        if want {
            if NSApp.dockTile.contentView == nil { NSApp.dockTile.contentView = tile; NSApp.applicationIconImage = tile.snapshot() }
            lastTile = (-1, -1)
            let nw = store.chats.filter { $0.status == .working }.count, na = store.chats.filter { $0.status == .action }.count
            refreshTile(nw, na)
        } else {
            NSApp.dockTile.badgeLabel = nil
        }
    }

    func refreshTile(_ w: Int, _ a: Int) {
        guard NSApp.activationPolicy() == .regular, lastTile != (w, a) else { return }
        lastTile = (w, a)
        tile.running = w; tile.need = a; tile.needsDisplay = true
        NSApp.dockTile.badgeLabel = a > 0 ? "\(a)" : nil
        NSApp.dockTile.display()
    }

    func askAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) }
    }

    /// Right-click on the Dock icon: every chat with its state; pick one to open it in Claude.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        let nw = store.chats.filter { $0.status == .working }.count, na = store.chats.filter { $0.status == .action }.count
        let head = m.addItem(withTitle: nw + na == 0 ? "All quiet" : "\(nw) running · \(na) need you", action: nil, keyEquivalent: "")
        head.isEnabled = false
        let live = store.chats.filter { $0.status != .done } + store.chats.filter { $0.status == .done }.prefix(5)
        if !live.isEmpty { m.addItem(.separator()) }
        for c in live.prefix(14) {
            let mark = c.status == .working ? "●  " : c.status == .action ? "▲  " : "✓  "
            let t = c.title.count > 44 ? String(c.title.prefix(43)) + "…" : c.title
            m.addItem(blockItem(mark + t) { if let u = URL(string: "claude://claude.ai/epitaxy/\(c.id)") { NSWorkspace.shared.open(u) } })
        }
        m.addItem(.separator())
        if prefs.isPop { m.addItem(blockItem("Show Panel") { [weak self] in self?.prefs.hoverWork?.cancel(); self?.prefs.hovering = true }) }
        let pos = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
        pos.submenu = positionMenu()
        m.addItem(pos)
        return m
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if prefs.dock == 3 {             // a click on our Dock icon: the pointer is on the icon, so that is where it lives
            let m = NSEvent.mouseLocation
            if let sc = NSScreen.screens.first(where: { $0.frame.contains(m) }) {
                let f = sc.frame
                if m.y - f.minY < 140 || m.x - f.minX < 140 || f.maxX - m.x < 140 {
                    let t = CGFloat(UserDefaults(suiteName: "com.apple.dock")?.double(forKey: "tilesize") ?? 0)
                    let sz = t > 8 ? t : 56
                    DockIcon.remember(NSRect(x: m.x - sz / 2, y: m.y - sz / 2, width: sz, height: sz))
                }
            }
        }
        if prefs.isPop { prefs.hoverWork?.cancel(); prefs.hovering = true }
        else if !panel.isVisible { panel.orderFrontRegardless() }
        return false
    }

    // MARK: Pointer watching for the pop-up modes

    func pointerOnPanelOrTrigger() -> Bool {
        let m = NSEvent.mouseLocation
        if prefs.isIsland { return Notch.rect(open: !prefs.slim, alert: prefs.alert != nil).insetBy(dx: -6, dy: -6).contains(m) }
        if panel.isVisible && panel.frame.insetBy(dx: -6, dy: -6).contains(m) { return true }
        if prefs.isPop, let r = triggerRect() { return r.insetBy(dx: -3, dy: -3).contains(m) }
        return false
    }

    func mouseMoved() {
        guard prefs.isPop else { overTrigger = false; return }
        let m = NSEvent.mouseLocation
        var over = false
        if prefs.dock == 4 {
            if let r = item.button?.window?.frame { over = r.insetBy(dx: -2, dy: -2).contains(m) }
        } else if let sc = NSScreen.screens.first(where: { $0.frame.contains(m) }) {
            let f = sc.frame
            if m.y - f.minY < 150 || m.x - f.minX < 150 || f.maxX - m.x < 150 {     // only ask the Dock when the pointer is near an edge
                if let r = DockIcon.frame() { over = r.contains(m) }
            }
        }
        if over != overTrigger { overTrigger = over; prefs.setHover(over) }
    }

    func startPointerWatch() {
        prefs.keepOpen = { [weak self] in (self?.prefs.stay ?? false) || (self?.pointerOnPanelOrTrigger() ?? false) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { [weak self] _ in self?.mouseMoved() }) { monitors.append(g) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self = self, self.prefs.isPop, self.prefs.hovering, !self.prefs.stay, !self.pointerOnPanelOrTrigger() else { return }
            self.prefs.hoverWork?.cancel(); self.prefs.hovering = false
        }) { monitors.append(g) }
    }

    @objc func checkUpdates() { updater.check(manual: true) }
    @objc func quit() { NSApp.terminate(nil) }

    func applicationDidFinishLaunching(_ n: Notification) {
        if ProcessInfo.processInfo.environment["CODEBEACON_APPEARANCE"] == "light" { NSApp.appearance = NSAppearance(named: .aqua) }
        let host = NSHostingView(rootView: Board(store: store, prefs: prefs, perf: perf, updater: updater))
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 620),
                      styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        host.sizingOptions = []          // content must never dictate the window size
        panel.contentView = host
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        if ud.object(forKey: "anchorX") != nil { anchor = NSPoint(x: ud.double(forKey: "anchorX"), y: ud.double(forKey: "anchorY")) }
        if ud.double(forKey: "fullHeight") > 0 { fullHeight = CGFloat(ud.double(forKey: "fullHeight")) }
        for name in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in self?.remember() }
        }
        prefs.onChange = { [weak self] in DispatchQueue.main.async { self?.layout() } }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Code Beacon")
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        prefs.showDockMenu = { [weak self] in self?.showPositionMenu() }
        let mainMenu = NSMenu(), appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Code Beacon", action: #selector(quit), keyEquivalent: "q").target = self
        appItem.submenu = appMenu
        // without an Edit menu, ⌘V and ⌘C do nothing in text fields
        let editItem = NSMenuItem(), editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu; mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
        startPointerWatch()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.layout() }

        chatsNow = { [weak self] in self?.store.chats ?? [] }
        activeCLIsNow = { [weak self] in self?.store.chats.filter { $0.status != .done }.map { $0.cli } ?? [] }
        purgeHandler = { [weak self] projects, title in
            guard let self = self else { return }
            self.purgeWindow.show(projects: projects, title: title, allowedRoot: self.store.projectsRoot) { [weak self] in self?.store.refreshAfterPurge() }
        }
        updater.say = { [weak self] in self?.store.say($0) }
        updater.start()
        lastDock = prefs.dock
        applyDockPolicy()
        if prefs.dock == 0 { place() }
        layout()
        if !prefs.isPop { panel.orderFrontRegardless() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { WhatsNewController.shared.showIfUpdated() }
        #if TESTMODES
        let seq = [2, -2, 4, 3, 1, -1, 0]
        for (i, m) in seq.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i) * 4) { [weak self] in
                guard let self = self else { return }
                let idx = [0: 0, -1: 1, 1: 2, 2: 3, -2: 4, 3: 6, 4: 7][m] ?? 0
                self.positionMenu().performActionForItem(at: idx)
                if m == 3 || m == 4 { DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.prefs.hovering = true } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    let line = "mode=\(m) dock=\(self.prefs.dock) slim=\(self.prefs.slim) visible=\(self.panel.isVisible) alpha=\(self.panel.alphaValue) frame=\(self.panel.frame) policy=\(NSApp.activationPolicy().rawValue)\n"
                    if let h = FileHandle(forWritingAtPath: "/private/tmp/claude-501/modes.log") { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
                }
            }
        }
        #endif
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
