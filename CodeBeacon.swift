import SwiftUI
import AppKit
import CryptoKit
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
           let ix = try? NSRegularExpression(pattern: "<task-id>([A-Za-z0-9_-]+)</task-id>") {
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
                        for id in ids(rx, textOf(b["content"])) { pendingBg[id] = ts }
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
                    st.ask = ask
                    st.actions = ((u.input["actions"] as? [[String: Any]]) ?? []).compactMap { ($0["label"] as? String) ?? ($0["action"] as? String) }
                }
                break
            }
        }
        if st.ask.isEmpty && st.open {
            for u in uses.reversed() where !resolved.contains(u.id) {
                if u.name == "AskUserQuestion" {
                    let q = ((u.input["questions"] as? [[String: Any]])?.first?["question"] as? String) ?? "Claude is asking you a question"
                    st.ask = q; break
                }
                if u.name == "ExitPlanMode" { st.ask = "Plan ready — waiting for your approval"; st.actions = ["Approve", "Revise"]; break }
                if u.name.hasSuffix("start_session") { st.ask = "Waiting for you to start a new session"; break }
            }
        }
        if planInTurn && !items.isEmpty { st.planItems = items; st.planTotal = items.count; st.planDone = min(done, items.count) }
        return st
    }
    return nil
}

// MARK: - Smart context

var smartContextHandler: ((Chat) -> Void)?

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
    /// 3 = pops up over the Dock icon, 4 = drops down from the menu bar icon
    @Published var dock: Int { didSet { UserDefaults.standard.set(dock, forKey: "dockSide"); stay = false; hovering = false; syncRender(); onChange?() } }
    /// Floating: shrunk to a pill. Docked: auto-hides to a slim strip that flies out on hover.
    @Published var collapsed: Bool { didSet { UserDefaults.standard.set(collapsed, forKey: "collapsed"); syncRender(); onChange?() } }
    @Published var hovering = false { didSet { syncRender(); onChange?() } }
    var hoverWork: DispatchWorkItem?
    @Published var stay = false                  // pop-up modes: pinned open
    var keepOpen: (() -> Bool)?                  // true while the pointer is still on the panel or its trigger
    var showDockMenu: (() -> Void)?              // the "more places to dock" menu
    var isPop: Bool { dock == 3 || dock == 4 }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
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
    }
    var slim: Bool { isPop ? !hovering : collapsed && (dock == 0 || !hovering) }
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
    case testVideos, olderVideos, intermediates, testImages, frames, duplicates, cache, rawVideo, rawAudio
    var id: String { rawValue }
    var title: String {
        switch self {
        case .testVideos: return "Test videos"
        case .olderVideos: return "Older versions"
        case .intermediates: return "Intermediate renders"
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
        case .testVideos: return "Drafts, previews and samples rendered along the way."
        case .olderVideos: return "Earlier cuts (v1, voice-only…) once a newer or final render exists."
        case .intermediates: return "Renders left by build tools that the final was made from."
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
        case .testVideos: return "film"
        case .olderVideos: return "clock.arrow.circlepath"
        case .intermediates: return "gearshape.2"
        case .testImages: return "photo"
        case .frames: return "rectangle.stack"
        case .duplicates: return "doc.on.doc"
        case .cache: return "shippingbox"
        case .rawVideo: return "video"
        case .rawAudio: return "waveform"
        }
    }
    /// Part of the Quick clean preset: leftovers that can be rebuilt or are superseded.
    var quick: Bool { switch self { case .rawVideo, .rawAudio: return false; default: return true } }
    /// Can't be re-created once gone.
    var careful: Bool { !quick }
}

struct PurgeItem: Identifiable {
    let path: String
    let kb: Int
    let isDir: Bool
    let kind: PurgeKind
    let project: String      // the folder that was scanned
    let why: String
    var on: Bool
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
func scanPurge(_ proj: String, live: String, index: ClaudeIndex? = nil, root: String = "") -> PurgeScan {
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
    var items: [PurgeItem] = []
    func add(_ path: String, _ kb: Int, _ isDir: Bool, _ kind: PurgeKind, _ why: String) {
        items.append(PurgeItem(path: path, kb: kb, isDir: isDir, kind: kind, project: proj, why: why, on: kind.quick))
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
                if Double(numbered) >= Double(names.count) * 0.9 {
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
    for (_, g) in bySize where g.count > 1 {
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
            if unitHasFinal(f.path) || testy { add(f.path, f.kb, false, .rawAudio, testy ? "test / draft audio" : "used in the mix; the final is kept"); continue }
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
    // skip units where a render or process is running right now
    var busy: [String] = []
    for u in units where u != proj && (live.contains(u + "/") || live.contains(u + " ") || live.contains(u + "\n")) { busy.append(u) }
    if units == [proj] && (live.contains(proj + "/") || live.contains(proj + " ")) { busy.append(proj) }
    if !busy.isEmpty { items.removeAll { it in busy.contains { it.path.hasPrefix($0 + "/") || it.path == $0 } } }
    items.sort { $0.kb > $1.kb }
    return PurgeScan(items: items, keeps: keeps.sorted { $0.kb > $1.kb }, units: finalUnits, busy: busy)
}

/// Everything the Purge window needs: what was found, what is selected, and doing the work.
final class PurgeModel: ObservableObject {
    enum Phase { case scanning, review, purging, done }
    @Published var phase: Phase = .scanning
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

    func scan() {
        phase = .scanning
        q.async { [weak self] in
            guard let self = self else { return }
            let live = liveProcessText()
            DispatchQueue.main.async { self.status = "Reading what Claude worked on…" }
            let idx = buildClaudeIndex(root: self.allowedRoot)
            DispatchQueue.main.async { self.chatsRead = idx.chats }
            var all = PurgeScan()
            for (i, p) in self.projects.enumerated() {
                DispatchQueue.main.async { self.status = "Looking through \((p as NSString).lastPathComponent) (\(i + 1) of \(self.projects.count))…" }
                let r = scanPurge(p, live: live, index: idx, root: self.allowedRoot)
                all.items += r.items; all.keeps += r.keeps; all.units += r.units; all.busy += r.busy
            }
            if self.title.hasPrefix("All Claude") {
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
    func selectedKB(_ k: PurgeKind) -> Int { items(k).filter { $0.on }.reduce(0) { $0 + $1.kb } }
    var selected: [PurgeItem] { items.filter { $0.on } }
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
        for i in items.indices { items[i].on = p == 1 ? true : items[i].kind.quick }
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
            var done = 0, freed = 0, n = 0
            for it in todo {
                n += 1
                if blocked.contains(where: { it.path.hasPrefix($0 + "/") }) { continue }
                if FileManager.default.fileExists(atPath: it.path) {
                    do { try FileManager.default.trashItem(at: URL(fileURLWithPath: it.path), resultingItemURL: nil); done += 1; freed += it.kb }
                    catch { DispatchQueue.main.async { self.failures.append("\(it.name): \(error.localizedDescription)") } }
                }
                if n % 3 == 0 || n == todo.count { DispatchQueue.main.async { self.progress = Double(n) / total; self.freedKB = freed; self.trashed = done } }
            }
            DispatchQueue.main.async {
                self.freedKB = freed; self.trashed = done; self.progress = 1; self.phase = .done
                self.onFinished?()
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
                    if cwd == projectsRoot && !cli.isEmpty {
                        if scan { touch[cli] = touchedTops(cli, root: projectsRoot) }
                        let tops = touch[cli] ?? []
                        if !tops.isEmpty {
                            for t in tops {
                                used.insert(projectsRoot + "/" + t)
                                cds.append(ChatDir(id: id + "|" + t, title: title, cwd: projectsRoot + "/" + t, activity: act, cli: cli))
                            }
                            continue
                        }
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

    /// Trash every finished sub-project of `parent` in one go (after a confirmation that names them).
    func trashFinished(_ parent: String) {
        let items = (kids[parent] ?? []).filter { fin[$0.path]?.done == true && $0.path.hasPrefix(projectsRoot + "/") }
        if items.isEmpty { return }
        kq.async { [weak self] in
            var finals: [String: Finals] = [:]
            for e in items { finals[e.path] = findFinals(e.path) }
            DispatchQueue.main.async { self?.confirmClearFinished(parent, items, finals) }
        }
    }

    func confirmClearFinished(_ parent: String, _ items: [Entry], _ finals: [String: Finals]) {
        let withF = items.filter { !(finals[$0.path]?.isEmpty ?? true) }
        let without = items.filter { finals[$0.path]?.isEmpty ?? true }
        let a = NSAlert()
        a.messageText = "Move \(items.count) finished project\(items.count == 1 ? "" : "s") (\(sizeStr(items.reduce(0) { $0 + $1.kb }))) to the Trash?"
        var info = items.prefix(8).map { e -> String in
            let f = finals[e.path] ?? Finals()
            return "• " + e.name + "  " + sizeStr(e.kb) + (f.isEmpty ? "  (no final recognised)" : "  → saves as “\(finalsName(e.path, f))”")
        }.joined(separator: "\n")
        info += "\n\nNothing is running on these, no active chat is using them, and nothing has changed in them for 15+ minutes."
        if !withF.isEmpty {
            info += "\n\nI can copy each project's final render and cover to Desktop › Code Beacon Finals first, then move the rest to the Trash."
            if !without.isEmpty { info += " The \(without.count) with no recognised final stay untouched." }
            a.addButton(withTitle: "Save finals & move to Trash")
            a.addButton(withTitle: "Move all to Trash only")
        } else {
            info += "\n\nNo final renders were recognised, so nothing can be saved first. Everything goes to the Trash, so you can still put it back."
            a.addButton(withTitle: "Move to Trash")
        }
        a.informativeText = info
        a.alertStyle = .warning
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        let save = !withF.isEmpty && r == .alertFirstButtonReturn
        let go = withF.isEmpty ? r == .alertFirstButtonReturn : (r == .alertFirstButtonReturn || r == .alertSecondButtonReturn)
        guard go else { return }
        let targets = save ? withF : items
        kq.async { [weak self] in
            var done = 0, failed: [String] = []
            for e in targets {
                if save, let f = finals[e.path], let err = saveFinals(e.path, f) { failed.append("\(e.name): \(err)"); continue }
                if (try? FileManager.default.trashItem(at: URL(fileURLWithPath: e.path), resultingItemURL: nil)) != nil { done += 1 }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.kids[parent] = nil; self.loadKids(parent, force: true); self.scanStorage()
                var msg = "✅ Moved \(done) finished project\(done == 1 ? "" : "s") to the Trash"
                if save && done > 0 { msg += " and saved their finals to Desktop › Code Beacon Finals" }
                msg += "."
                if save && !without.isEmpty { msg += " \(without.count) with no recognised final were left alone." }
                if let f = failed.first { msg = "Saved and moved \(done). Kept the rest: \(f)" }
                self.say(msg)
                if save && done > 0 { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: NSHomeDirectory() + "/Desktop/Code Beacon Finals")]) }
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
                    if !st.ask.isEmpty && (st.open ? fileAge < 86400 : true) { status = .action }
                    else if st.open && fileAge < 1800 { status = .working }
                    else if st.bg > 0 && nowMs - st.bgSinceMs < 3_600_000 { status = .working }
                    else { status = .done }
                } else if act - edge > 4000 && nowMs - act < 600_000 { status = .working }
                else { status = .done }
                let report = ((d["lastTurnReport"] as? String) ?? "").replacingOccurrences(of: "\u{23ce}", with: " ").replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "\n", with: " ")
                let cwd = ((d["cwd"] as? String) ?? "").split(separator: "/").last.map(String.init) ?? ""
                out.append(Chat(id: (d["sessionId"] as? String) ?? f, cli: cli,
                                title: (d["title"] as? String) ?? "Untitled", cwd: cwd, status: status,
                                activity: act, edge: edge, turns: (d["completedTurns"] as? Int) ?? 0,
                                mode: (d["permissionMode"] as? String) ?? "", effort: (d["effort"] as? String) ?? "",
                                summary: String(report.trimmingCharacters(in: .whitespaces).prefix(170)),
                                group: "", stats: stats, isNew: edge > focus + 1000,
                                cwdFull: (d["cwd"] as? String) ?? ""))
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
                Text(title).font(.ui(10.5, .medium))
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
        let label = VStack(spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: items[i].symbol).font(.ui(small ? 10 : 11, .medium))
                Text(items[i].title).font(.ui(small ? 11 : 12, on ? .semibold : .medium)).lineLimit(1)
            }
            if i < subs.count { subs[i].font(.ui(10, .medium)).lineLimit(1).foregroundStyle(Color.secondary.opacity(on ? 1 : 0.85)) }
        }
        .foregroundStyle(on ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity).padding(.vertical, small ? 4 : (i < subs.count ? 6 : 5))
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
    @State private var hover = false
    var tone: Color { Tone.of(chat.status) }
    var isCollapsed: Bool { chat.status == .done && prefs.collapsedIDs.contains(chat.id) }
    func open() { if let u = URL(string: "claude://claude.ai/epitaxy/\(chat.id)") { NSWorkspace.shared.open(u) } }
    func toggleCollapse() { if isCollapsed { prefs.collapsedIDs.remove(chat.id) } else { prefs.collapsedIDs.insert(chat.id) } }

    var body: some View {
        let nowMs = now.timeIntervalSince1970 * 1000
        let st = chat.stats
        let took = st.map { chat.status == .working ? (nowMs - $0.startMs) / 1000 : ($0.endMs - $0.startMs) / 1000 }
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                StatusDot(color: tone, pulse: chat.status == .working)
                Text(chat.title).font(.ui(13, .semibold)).lineLimit(1)
                Spacer(minLength: 6)
                trailing
            }
            if !isCollapsed { details(st, nowMs, took) }
        }
        .padding(.horizontal, 12).padding(.vertical, isCollapsed ? 9 : 12)
        .surface(hover: hover, tint: chat.status == .action ? Tone.need : nil)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hover = $0; if $0 { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
        .onTapGesture { open() }
    }

    @ViewBuilder var trailing: some View {
        switch chat.status {
        case .working:
            Text((chat.stats?.open ?? true) ? "Running" : "In background").font(.ui(11, .medium)).foregroundStyle(Tone.runText)
        case .action:
            Text("Needs you").font(.ui(10.5, .semibold)).foregroundStyle(Tone.needText)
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
        VStack(alignment: .leading, spacing: 8) {
            if chat.status == .working { progress(st: st, nowMs: nowMs, took: took) }
            if chat.status == .action, let st = st, !st.ask.isEmpty { callout(st) }
            if let text = bodyText(st), !text.isEmpty {
                Text(text).font(.ui(12))
                    .foregroundStyle(chat.status == .done ? Color.primary.opacity(0.9) : Color.secondary)
                    .lineLimit(chat.status == .done ? 3 : 2).fixedSize(horizontal: false, vertical: true)
            }
            if let st = st { meta(st, took) }
            footer(st)
        }.padding(.leading, 22)
    }

    func bodyText(_ st: Stats?) -> String? {
        if chat.status == .done && !chat.summary.isEmpty { return chat.summary }
        if let t = st?.prompt, t.hasPrefix("⚙") { return nil }       // a background-task notice is not a request
        return st?.prompt
    }

    func caption(_ s: String) -> some View {
        Text(s).font(.ui(11)).foregroundStyle(Color.secondary).lineLimit(1)
    }

    func callout(_ st: Stats) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "bell.badge.fill").font(.ui(11, .semibold)).foregroundStyle(Tone.need).padding(.top, 1)
            VStack(alignment: .leading, spacing: 7) {
                Text(st.ask).font(.ui(12, .medium)).foregroundStyle(Color.primary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                if !st.actions.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(st.actions.prefix(3), id: \.self) {
                            Text($0).font(.ui(10.5, .semibold)).foregroundStyle(Tone.needText)
                                .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Tone.need.opacity(0.13)))
                        }
                    }
                }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Tone.need.opacity(0.10)))
    }

    func meta(_ st: Stats, _ took: Double?) -> some View {
        var second = ["\(st.tools) \(st.tools == 1 ? "tool" : "tools")"]
        if st.files > 0 { second.append("\(st.files) \(st.files == 1 ? "file" : "files")") }
        if st.ctx > 0 { second.append("context \(tok(st.ctx))") }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                if let t = took { Stat(symbol: "clock", text: dur(t)) }
                Stat(symbol: "arrow.up", text: tok(st.out))
                Stat(symbol: "arrow.down", text: tok(st.fresh))
                if st.cached > 0 { Stat(symbol: "bolt.fill", text: tok(st.cached)) }
            }
            Text(second.joined(separator: " · ")).font(.num(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
        }
        .help("Time · output tokens · new input tokens · cached tokens" + (st.topTools.isEmpty ? "" : "\n" + st.topTools.joined(separator: " · ")))
    }

    func footer(_ st: Stats?) -> some View {
        let model = st.map { $0.model.isEmpty ? "" : " · " + shortModel($0.model) } ?? ""
        return HStack(spacing: 8) {
            Text("\(chat.cwd) · \(chat.turns) turns" + model).font(.ui(10.5)).foregroundStyle(Color.secondary).lineLimit(1)
                .help([chat.effort, chat.mode].filter { !$0.isEmpty }.joined(separator: " · "))
            Spacer(minLength: 4)
            Chip(symbol: "sparkles", title: "Smart context", help: "Make a short brief of this chat and open a new session with it typed in") { smartContextHandler?(chat) }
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
            if !doneKids.isEmpty {
                Button { store.trashFinished(e.path) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").font(.ui(11, .semibold))
                        Text("Clear \(doneKids.count) finished project\(doneKids.count == 1 ? "" : "s") · \(sizeStr(doneKids.reduce(0) { $0 + $1.kb }))").font(.ui(11.5, .semibold))
                    }
                    .foregroundStyle(Tone.doneText).frame(maxWidth: .infinity).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Tone.done.opacity(0.14)))
                }.buttonStyle(.plain).help("Nothing is running on these and they are idle: move them all to the Trash")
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

let appVersion = "0.6"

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
                } else {
                    self.latest = nil
                    if manual { self.say?("✅ You're up to date (version \(self.current)).") }
                }
            }
        }.resume()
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
    var radius: CGFloat { prefs.rendSlim ? 22 : 18 }

    var body: some View {
        let working = store.chats.filter { $0.status == .working }
        let action = store.chats.filter { $0.status == .action }
        let completed = store.chats.filter { $0.status == .done }
        Color.clear.overlay(alignment: prefs.dock == -1 ? .topTrailing : .topLeading) {
            VStack(alignment: .leading, spacing: 12) {
                header(working.count, action.count)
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
                                    Text("·")
                                    Image(systemName: "internaldrive").font(.system(size: 9, weight: .medium))
                                    Text(freeDiskGB().map { String(format: "%.0f GB free", $0) } ?? "—")
                                 })])
                ScrollView(showsIndicators: false) { content(working, action, completed).padding(.vertical, 6) }.id(prefs.tab).mask(fade)
                HStack(spacing: 6) {
                    CreditLink()
                    Text("· v\(appVersion)").font(.ui(10.5, .medium)).foregroundStyle(Color.secondary)
                }.frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 10).frame(width: 330)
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
        .overlay(alignment: prefs.isHoriz ? .center : .topTrailing) {
            if prefs.rendSlim && !prefs.isPop {
                Group { if prefs.isHoriz { stripH(working.count, action.count) } else { strip(working.count, action.count) } }
                    .movable(prefs.dock == 0, onClick: { prefs.collapsed = false })
                    .help(prefs.dock == 0 ? "Click to expand · drag to move" : "")
                    .transition(.opacity)
            }
        }
        .animation(.easeIn(duration: 0.2), value: prefs.rendSlim)
        .onHover { if prefs.dock != 0 { prefs.setHover($0) } }
        .background { backdrop }
    }

    /// The panel itself is the floating functional layer, so it is the one big glass surface.
    @ViewBuilder var backdrop: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tb: CGFloat = prefs.dock == 1 ? -(radius + 6) : 0           // docked: only the inner corners show
        let lb: CGFloat = prefs.dock == -1 ? -(radius + 6) : 0
        let bb: CGFloat = prefs.dock == 2 ? -(radius + 6) : 0           // bottom shelf: only the top corners show
        let ub: CGFloat = prefs.dock == -2 ? -(radius + 6) : 0          // top shelf: only the bottom corners show
        if #available(macOS 26.0, *) {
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
            VStack(alignment: .leading, spacing: 2) {
                Text("Code Beacon").font(.ui(15, .semibold))
                HStack(spacing: 4) {
                    if w == 0 && a == 0 { Text("All quiet").foregroundStyle(Color.secondary) }
                    if w > 0 { Text("\(w) running").foregroundStyle(Tone.runText) }
                    if w > 0 && a > 0 { Text("·").foregroundStyle(Color.secondary) }
                    if a > 0 { Text("\(a) need\(a == 1 ? "s" : "") you").foregroundStyle(Tone.needText) }
                }.font(.ui(11, .medium))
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

    @ViewBuilder func content(_ working: [Chat], _ action: [Chat], _ completed: [Chat]) -> some View {
        if prefs.tab == 1 {
            StorageView(store: store)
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
                    Circle().fill(c.status == .done ? Tone.done.opacity(c.isNew ? 1 : 0.4) : Tone.of(c.status)).frame(width: 8, height: 8)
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
                    Circle().fill(c.status == .done ? Tone.done.opacity(c.isNew ? 1 : 0.4) : Tone.of(c.status)).frame(width: 8, height: 8)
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

// MARK: - Purge window

var purgeHandler: (([String], String) -> Void)?

struct PurgeView: View {
    @ObservedObject var m: PurgeModel
    var close: () -> Void
    @State private var showKeeps = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            switch m.phase {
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

    // MARK: review
    var review: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    summary
                    if !m.busy.isEmpty { busyNote }
                    ForEach(PurgeKind.allCases.filter { !m.items($0).isEmpty }) { kindCard($0) }
                    let none = PurgeKind.allCases.filter { m.items($0).isEmpty }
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
            Text(m.preset == 0 ? "Quick removes leftovers that rebuild or are superseded. Raw footage and audio stay."
                 : m.preset == 1 ? "Deep also removes raw video and raw audio. Those can't be re-created."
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
                        if k.careful { Text("can't be re-created").font(.ui(9.5, .semibold)).foregroundStyle(Tone.runText).padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Tone.run.opacity(0.15))) }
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
                    Text("\(m.keeps.filter { !$0.isCover }.count) final render\(m.keeps.filter { !$0.isCover }.count == 1 ? "" : "s"), \(m.keeps.filter { $0.isCover }.count) cover\(m.keeps.filter { $0.isCover }.count == 1 ? "" : "s"), plus all your code, documents and app or site assets. Only files Claude created or worked on (read from \(m.chatsRead) chats) are ever listed, so your own footage is never offered. Anything changed in the last 2 hours is skipped.")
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
        m.scan()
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
    /// Never blocks the pointer: the Dock is asked on a background thread and the last answer is returned.
    static func frame() -> NSRect? {
        guard AXIsProcessTrusted() else { return nil }
        if !busy && Date().timeIntervalSince(at) > 0.5 {
            busy = true; at = Date()
            DispatchQueue.global(qos: .userInteractive).async {
                let r = lookup()
                DispatchQueue.main.async { cached = r; busy = false }
            }
        }
        return cached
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
final class TileView: NSView {
    var running = 0, need = 0
    override func draw(_ dirty: NSRect) {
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
        item?.button?.title = nw + na == 0 ? "" : " " + [nw > 0 ? "\(nw)" : nil, na > 0 ? "\(na)!" : nil].compactMap { $0 }.joined(separator: " · ")
        item?.button?.toolTip = "\(nw) running · \(na) need you"
        refreshTile(nw, na)
        guard Date() >= animUntil else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in self?.layout() }; return }
        if lastDock != prefs.dock {
            applyDockPolicy()
            if prefs.dock == 3 && !AXIsProcessTrusted() && !axAsked { axAsked = true; askAccessibility() }
            if prefs.dock != 3 { DockIcon.cached = nil }
        }
        let modeChanged = lastDock != prefs.dock
        lastDock = prefs.dock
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
        return NSRect(x: cx((r?.midX ?? vf.midX) - w / 2), y: vf.minY + 4, width: w, height: h)                                    // Dock at the bottom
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
        panel.setFrame(popFrame(), display: true, animate: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        popShown = true
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.16; panel.animator().alphaValue = 1 }
    }

    /// Docked to a screen edge. Left/right: full height with a small inset. Bottom/top: a shelf, a small pill that rises into the full panel.
    func layoutDocked() {
        if prefs.isPop { layoutPop(); return }
        popShown = false
        if !panel.isVisible || panel.alphaValue < 1 { panel.alphaValue = 1; panel.orderFrontRegardless() }
        let vf = visible
        let full = !prefs.slim
        let target: NSRect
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
        return m
    }

    func buildMenu() -> NSMenu {
        let menu = NSMenu()
        if !prefs.isPop { menu.addItem(withTitle: "Shrink / Expand", action: #selector(toggleCollapse), keyEquivalent: "").target = self }
        let pos = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
        pos.submenu = positionMenu()
        menu.addItem(pos)
        menu.addItem(blockItem("Show in the Dock", on: ud.bool(forKey: "showDockIcon") || prefs.dock == 3, enabled: prefs.dock != 3) { [weak self] in
            guard let self = self else { return }
            self.ud.set(!self.ud.bool(forKey: "showDockIcon"), forKey: "showDockIcon")
            self.applyDockPolicy()
        })
        if prefs.dock == 3 && !AXIsProcessTrusted() {
            menu.addItem(blockItem("Allow Accessibility so hovering the Dock icon works…") { [weak self] in self?.askAccessibility() })
        }
        menu.addItem(withTitle: "Reset Position", action: #selector(resetPosition), keyEquivalent: "").target = self
        let delayItem = NSMenuItem()
        delayItem.view = DelaySliderView()
        menu.addItem(delayItem)
        menu.addItem(.separator())
        let about = menu.addItem(withTitle: "Code Beacon \(appVersion)", action: nil, keyEquivalent: ""); about.isEnabled = false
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
        if prefs.isPop { prefs.hoverWork?.cancel(); prefs.hovering = true }
        else if !panel.isVisible { panel.orderFrontRegardless() }
        return false
    }

    // MARK: Pointer watching for the pop-up modes

    func pointerOnPanelOrTrigger() -> Bool {
        let m = NSEvent.mouseLocation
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
        } else if AXIsProcessTrusted(), let sc = NSScreen.screens.first(where: { $0.frame.contains(m) }) {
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
        NSApp.mainMenu = mainMenu
        startPointerWatch()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.layout() }

        purgeHandler = { [weak self] projects, title in
            guard let self = self else { return }
            self.purgeWindow.show(projects: projects, title: title, allowedRoot: self.store.projectsRoot) { [weak self] in self?.store.refreshAfterPurge() }
        }
        updater.say = { [weak self] in self?.store.say($0) }
        updater.start()
        lastDock = prefs.dock
        applyDockPolicy()
        if prefs.dock == 3 && !AXIsProcessTrusted() { axAsked = true; askAccessibility() }
        if prefs.dock == 0 { place() }
        layout()
        if !prefs.isPop { panel.orderFrontRegardless() }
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
