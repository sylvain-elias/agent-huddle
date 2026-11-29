// Agent Huddle: a small floating panel with one bot per Claude Code session on this Mac.
// hook.js (registered in ~/.claude/settings.json by install.sh) POSTs every hook event to the local server
// below. PermissionRequest events are held open until you click Allow / Deny / In VS Code.
// Jump and close requests are dropped as files into ~/.agent-huddle/commands/, which the Agent Huddle
// VS Code helper picks up (it owns the tabs). Build with ../build.sh.
import Cocoa
import Network
import SwiftUI
import UniformTypeIdentifiers

// AGENT_HUDDLE_HOME: another state folder (the test harness runs its own copy there, apart from real sessions).
// AGENT_HUDDLE_TEST=1: turns on the /test/* endpoints and mutes sounds. Both unset = normal widget.
let env = ProcessInfo.processInfo.environment
let stateDir = env["AGENT_HUDDLE_HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-huddle")
let testMode = env["AGENT_HUDDLE_TEST"] == "1"
let commandsDir = stateDir.appendingPathComponent("commands")  // jump/close requests for the VS Code helper
let serverFile = stateDir.appendingPathComponent("server.json")

let lime = Color(red: 0xd7 / 255, green: 1, blue: 0x3f / 255)
func rgb(_ hex: Int) -> Color {
    Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
}
let palette: [Color] = [rgb(0x4a86f7), rgb(0xff7aa8), rgb(0xffa64d), rgb(0x9b7bff), rgb(0x3fd6a6), rgb(0xffd23f)]

// MARK: - Model

enum Mood { case idle, working, needsYou, done }

struct Ask: Identifiable {
    let id: String
    let text: String                // one-line title: what it wants to do
    var code: [CodeLine] = []       // the whole command, or the diff of an edit
    var questions: [Question] = []  // AskUserQuestion: answered right here instead of Allow/Deny
    var input: [String: Any] = [:]  // original tool input, echoed back with the answers
    var key = ""                    // toolKey(name, input): matches the tool's result when it's answered in VS Code
    var suggestions: [[String: Any]] = []  // Claude Code's "Yes, and don't ask again" options (permission_suggestions)
}

/// Button text for one "don't ask again" suggestion, e.g. "Always · Bash(npm test:*)".
func suggestionLabel(_ s: [String: Any], cwd: String = "") -> String {
    func short(_ p: String) -> String {
        var p = rel(p, cwd)
        while p.hasPrefix("//") { p.removeFirst() }
        return p
    }
    var text: String
    switch s["type"] as? String ?? "" {
    case "addRules", "replaceRules":
        let rules = (s["rules"] as? [[String: Any]] ?? []).map { r -> String in
            let tool = r["toolName"] as? String ?? "tool"
            if let c = r["ruleContent"] as? String, !c.isEmpty { return "\(tool)(\(short(c)))" }
            return tool
        }
        text = "Always · " + (rules.isEmpty ? "allow" : rules.joined(separator: ", "))
    case "addDirectories":
        text = "Always · allow folder " + (s["directories"] as? [String] ?? []).map(short).joined(separator: ", ")
    case "setMode":
        let mode = s["mode"] as? String ?? ""
        text = "Yes + " + (mode == "acceptEdits" ? "auto-accept edits" : mode == "auto" ? "auto mode" : "\(mode) mode")
    default:
        text = "Always allow"
    }
    if s["destination"] as? String == "session" { text += " (this session)" }
    return clip(text, 70)
}

/// Same tool + same input → same key (how a held question is matched to its tool result).
func toolKey(_ name: String, _ input: Any?) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: input ?? [String: Any](), options: [.sortedKeys])) ?? Data()
    return name + "|" + (String(data: data, encoding: .utf8) ?? "")
}

struct Question: Identifiable {
    let id: Int
    let text: String
    let header: String
    let options: [(label: String, desc: String)]
    let multi: Bool
}

func questionsIn(_ input: [String: Any]) -> [Question] {
    let qs = input["questions"] as? [[String: Any]] ?? []
    return qs.enumerated().compactMap { i, q in
        guard let text = q["question"] as? String else { return nil }
        let opts = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> (label: String, desc: String)? in
            guard let l = o["label"] as? String else { return nil }
            return (l, o["description"] as? String ?? "")
        }
        return Question(id: i, text: text, header: q["header"] as? String ?? "", options: opts, multi: q["multiSelect"] as? Bool == true)
    }
}

struct Agent: Identifiable {
    let id: String  // Claude session_id
    var name = "Claude"
    var named = false
    var seen = false  // got a prompt / tool / question / transcript content; VS Code's idle background sessions never do
    var titleRank = 0  // name source: 0 prompt, 1 VS Code's auto title, 2 a tab rename, 3 slash command (Review · X …)
    var mood: Mood = .idle
    var detail = "starting up"
    var color: Color
    var seed = Double.random(in: 0...10)
    var claudePid = 0
    var claudePpid = 0
    var panel = false  // VS Code chat panel session (no terminal to type "go" into)
    var desktop = false  // Claude desktop app session (jump = bring the app forward; × just clears the row)
    var appId = ""  // the app the session runs in (Terminal, iTerm, VS Code…), from the hook's environment
    var localId: String?  // desktop app sessions: the app's own id (local_…), so a click opens that exact chat
    var hidden = false  // desktop app session that isn't listed: a "btw" side chat, archived, or in the sidebar's Done group
    var listedByApp = false  // an open Code-tab session in the desktop app: stays listed while idle, even with no process
    var lookedUpAt: Date?  // last time we searched the desktop app's session files for this one
    var account: String?  // "<account uuid>/<org uuid>" of the Claude account it runs on
    var configDir: String?  // Claude Code config folder (~/.claude, ~/.claude-gmail…), from the transcript path
    var desktopHome: String?  // desktop app data folder ("…/Application Support/Claude-Gmail"): which app copy runs it
    var summary: String?  // the desktop app's one-line status after the last turn
    var summaryFor: String?  // the turn that summary is about (a dismissed "Needs you" is remembered by it)
    var subagents: [Subagent] = []  // running (or just finished) subagents, from <transcript>/subagents/
    var needsAction: String?  // …and what it's waiting for from you, if anything
    var lastActivity: Date?
    /// Runs outside VS Code and the desktop app (Terminal, iTerm…): ↗ brings that app forward, × clears the row.
    var otherApp: Bool { !desktop && !panel && !appId.isEmpty && appId != "com.microsoft.VSCode" }
    /// Name for the "hand it back" button: "In VS Code", "In Claude app", "In Terminal"…
    var appName: String {
        if desktop { return "Claude app" }
        guard otherApp, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appId) else { return "VS Code" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
    var helpers = 0
    var asks: [Ask] = []
    var endedAt: Date?
    var lastSeen = Date()
    var transcript: String?
    var cwd = ""
    var step: Step?  // from the "▰▰▱ 3/6 · Label" progress lines skills post
    var actions: [Action] = []  // live tool calls read from the transcript, oldest first
}

/// A subagent a session started (Agent tool, background agents…): <session transcript dir>/subagents/agent-<id>.*
struct Subagent: Identifiable, Equatable {
    let id: String
    let type: String         // "general-purpose", "Explore"…
    let description: String  // the short task name it was given
    var running: Bool
    var activity: String     // its latest tool call ("Bash · git diff…"), or "thinking…"
}

struct Step: Equatable {
    let n: Int
    let total: Int
    let label: String
    var fraction: Double { total > 0 ? min(1, Double(n) / Double(total)) : 0 }
}

enum ActState { case running, done, failed }

struct CodeLine: Hashable {
    enum Kind { case plain, add, del, cmd, dim }
    let text: String
    let kind: Kind
}

struct Action: Identifiable {
    let id: String
    let tool: String
    let title: String  // file name, command description, pattern…
    let path: String   // right-hand label in the code pane
    let lead: [CodeLine]  // from the call itself (diff, command)
    var result = ""
    var state = ActState.running
}

/// Where we are in each transcript file (not published, so polling doesn't redraw).
struct Tail {
    var offset: UInt64 = 0
    var rest = Data()
    var started = false
    var skipFirst = false
}

final class Store: ObservableObject {
    @Published var agents: [Agent] = []
    @Published var collapsed = UserDefaults.standard.bool(forKey: "collapsed") {
        didSet { UserDefaults.standard.set(collapsed, forKey: "collapsed") }
    }
    @Published var muted = UserDefaults.standard.bool(forKey: "muted") {
        didSet { UserDefaults.standard.set(muted, forKey: "muted") }
    }
    var held: [String: NWConnection] = [:]  // ask id -> the hook request waiting for your click
    var onRequest: (() -> Void)?  // a session asks you something: the app opens the window
    @Published var openId: String?  // agent shown in the big live view
    @Published var pickedAction: String?  // action picked in that view (nil = follow the latest)
    var tails: [String: Tail] = [:]
    var useKeys: [String: String] = [:]  // transcript tool_use id -> toolKey, to spot results of held questions
    private var nextColor = 0

    /// The list: idle and working sessions (closed ones and the desktop app's Done / archived / side chats are left
    /// out), on the account picked, minus the ones you hid (unless "show hidden" is on). A session with a card
    /// waiting for your answer comes first; the rest follow the order you dragged them into, new ones at the end.
    var shown: [Agent] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { x, _ in x })
        return listable.filter { inFilter($0) && (showHidden || !userHidden.contains(key($0))) }.enumerated().sorted { x, y in
            let (px, py) = (x.element.asks.isEmpty ? 1 : 0, y.element.asks.isEmpty ? 1 : 0)
            if px != py { return px < py }
            let (rx, ry) = (rank[key(x.element)] ?? Int.max, rank[key(y.element)] ?? Int.max)
            return rx != ry ? rx < ry : x.offset < y.offset
        }.map(\.element)
    }
    var listable: [Agent] { agents.filter { $0.seen && !$0.hidden && $0.mood != .done } }
    var needsYouCount: Int { agents.filter { $0.mood == .needsYou && $0.seen && canSee($0) }.count }
    /// Sessions you hid that would otherwise be listed (for the "N hidden" line).
    var hiddenCount: Int { listable.filter { inFilter($0) && userHidden.contains(key($0)) }.count }

    // Your arrangement, kept across restarts (not in the stress test, whose widget shares these settings).
    /// A session's lasting id: the desktop app's own id when it has one (its CLI session id can change).
    func key(_ a: Agent) -> String { a.localId ?? a.id }
    @Published var order: [String] = testMode ? [] : UserDefaults.standard.stringArray(forKey: "order") ?? [] {
        didSet { if !testMode { UserDefaults.standard.set(order, forKey: "order") } }
    }
    @Published var userHidden: Set<String> = testMode ? [] : Set(UserDefaults.standard.stringArray(forKey: "hiddenSessions") ?? []) {
        didSet {
            if !testMode { UserDefaults.standard.set(Array(userHidden), forKey: "hiddenSessions") }
            releaseUnseenAsks()
        }
    }
    @Published var showHidden = false
    /// "Needs you" lines you dismissed, by the turn they're about: a later turn's question shows again.
    @Published var dismissedTurns: Set<String> = testMode ? [] : Set(UserDefaults.standard.stringArray(forKey: "dismissedTurns") ?? []) {
        didSet { if !testMode { UserDefaults.standard.set(Array(dismissedTurns.suffix(500)), forKey: "dismissedTurns") } }
    }
    var dragging: String?  // key of the row being dragged
    var subCache: [String: (mtime: Date, text: String)] = [:]  // subagent transcript → its latest activity

    /// Not hidden by the app, by you or by the account filter: gets cards, sounds and popups.
    func canSee(_ a: Agent) -> Bool { !a.hidden && inFilter(a) && !userHidden.contains(key(a)) }

    /// The question from the app's last-turn summary, unless you dismissed it.
    func needsLine(_ a: Agent) -> String? {
        guard let n = a.needsAction else { return nil }
        if let t = a.summaryFor, dismissedTurns.contains(t) { return nil }
        return n
    }

    /// Drag and drop: put `dragged` where `target` is, in the order you see, and remember it.
    func move(_ dragged: String, to target: String) {
        guard dragged != target else { return }
        var keys = shown.map(key)
        guard let from = keys.firstIndex(of: dragged), let to = keys.firstIndex(of: target) else { return }
        keys.remove(at: from)
        keys.insert(dragged, at: to)
        order = keys + order.filter { !keys.contains($0) }
    }
    func moveToEdge(_ a: Agent, top: Bool) {
        var keys = shown.map(key).filter { $0 != key(a) }
        if top { keys.insert(key(a), at: 0) } else { keys.append(key(a)) }
        order = keys + order.filter { !keys.contains($0) }
    }
    func setHidden(_ a: Agent, _ hide: Bool) {
        if hide { userHidden.insert(key(a)) } else { userHidden.remove(key(a)) }
    }

    /// "Needs you" that won't go away: hand any open question back to Claude's own prompt, settle a bot stuck
    /// waiting (a prompt answered somewhere the hooks don't see), and hide the summary's question for this turn.
    func dismissNeeds(_ a: Agent) {
        for ask in a.asks { answer(ask.id, nil) }
        if let i = agents.firstIndex(where: { $0.id == a.id }), agents[i].mood == .needsYou {
            agents[i].mood = .idle
            agents[i].detail = "idle"
        }
        if let t = a.summaryFor { dismissedTurns.insert(t) }
    }
    let desktopIndex = DesktopSessions()
    var doneLocals: Set<String> = []  // desktop sessions in the sidebar's Done group (own or through a parent)
    var desktopByCli: [String: DesktopSession] = [:]
    private var syncing = false

    // Accounts: every Claude Code config folder and desktop app copy on this Mac, by "<account>/<org>".
    @Published var accountLabels: [String: String] = [:]  // account key → "Sparklink", "name@gmail.com"…
    var configAccounts: [String: String] = [:]  // config folder → account key
    /// nil = all accounts
    /// (the stress test's widget shares these settings, so it starts on all accounts and never saves a pick)
    @Published var accountFilter: String? = testMode ? nil : UserDefaults.standard.string(forKey: "accountFilter") {
        didSet {
            if !testMode { UserDefaults.standard.set(accountFilter, forKey: "accountFilter") }
            releaseUnseenAsks()
        }
    }

    /// A held question whose session you can no longer see (filed under Done, archived, other account picked)
    /// would wait up to ~10 minutes with no card: hand it back to Claude's own prompt right away.
    func releaseUnseenAsks() {
        for a in agents where !a.asks.isEmpty && !canSee(a) {
            for ask in a.asks { answer(ask.id, nil) }
        }
    }
    func accountOf(_ a: Agent) -> String? { a.account ?? a.configDir.flatMap { configAccounts[$0] } }
    /// A session whose account isn't known (yet) is never filtered out: better shown than a question nobody sees.
    func inFilter(_ a: Agent) -> Bool { accountFilter == nil || accountOf(a).map { $0 == accountFilter } ?? true }
    /// Accounts in the menu: the ones with a session listed, plus the one picked.
    var accountChoices: [(key: String, label: String)] {
        var keys = Set(listable.compactMap(accountOf))
        if let f = accountFilter { keys.insert(f) }
        return keys.map { ($0, accountLabels[$0] ?? "Account " + $0.prefix(8)) }.sorted { $0.label < $1.label }
    }
    func label(_ key: String?) -> String? { key.map { accountLabels[$0] ?? "Account " + $0.prefix(8) } }

    private func index(_ sid: String) -> Int {
        if let i = agents.firstIndex(where: { $0.id == sid }) { return i }
        agents.append(Agent(id: sid, color: palette[nextColor % palette.count]))
        nextColor += 1
        return agents.count - 1
    }

    /// Returns an ask id when the connection must stay open for a decision.
    func handle(_ e: [String: Any], conn: NWConnection) -> String? {
        guard let sid = e["session_id"] as? String else { return nil }
        let event = e["hook_event_name"] as? String ?? ""
        let i = index(sid)
        var a = agents[i]
        let before = a.mood
        var holdId: String?
        a.lastSeen = Date()
        a.endedAt = nil
        if let p = e["claude_pid"] as? Int, p > 0 { a.claudePid = p }
        if let p = e["claude_ppid"] as? Int, p > 0 { a.claudePpid = p }
        if let p = e["panel"] as? Bool { a.panel = p }
        if let p = e["desktop"] as? Bool { a.desktop = p }
        if let p = e["app_id"] as? String, !p.isEmpty { a.appId = p }
        if let p = e["desktop_home"] as? String, !p.isEmpty { a.desktopHome = p }
        if let p = e["transcript_path"] as? String, !p.isEmpty {
            a.transcript = p
            // <config folder>/projects/<project>/<session>.jsonl → which account it runs on
            if a.configDir == nil, let r = p.range(of: "/projects/", options: .backwards) { a.configDir = String(p[..<r.lowerBound]) }
        }
        if let p = e["cwd"] as? String, !p.isEmpty, a.cwd.isEmpty { a.cwd = p }
        // Desktop app session: find its own id and whether it's a side chat (its file can appear a moment late).
        if a.desktop, a.localId == nil {
            if let s = desktopByCli[sid] {
                a.localId = s.localId
                a.account = s.account
                if s.sideChat { a.hidden = true }
            } else if Date().timeIntervalSince(a.lookedUpAt ?? .distantPast) > 10 {  // brand new: not indexed yet
                a.lookedUpAt = Date()
                if let info = desktopSession(sid, home: a.desktopHome) {
                    a.localId = info.localId
                    a.account = info.account
                    if info.sideChat { a.hidden = true }
                }
            }
        }
        if let l = a.localId, doneLocals.contains(l) { a.hidden = true }

        switch event {
        case "SessionStart":
            a.mood = .idle
            a.detail = "ready"
        case "UserPromptSubmit":
            a.seen = true
            settle(&a, a.asks.map(\.id))
            if !a.named, let p = e["prompt"] as? String {
                a.named = true
                if let n = skillName(p) { a.name = n; a.titleRank = 3 } else if a.titleRank == 0 { a.name = nameFor(p) }
            }
            if let s = a.step, s.n >= s.total { a.step = nil }  // finished job's bar → cleared by the new request
            a.mood = .working
            a.detail = "thinking…"
        case "PreToolUse":
            a.seen = true
            if a.asks.isEmpty { a.mood = .working }
            a.detail = describe(e)
        case "PostToolUse", "PostToolUseFailure":
            // the tool ran, so its question was answered in VS Code
            let key = toolKey(e["tool_name"] as? String ?? "", e["tool_input"])
            settle(&a, a.asks.filter { $0.key == key }.map(\.id))
            if a.asks.isEmpty && a.mood != .working { a.mood = .working }
        case "SubagentStart":
            a.helpers += 1
        case "SubagentStop":
            a.helpers = max(0, a.helpers - 1)
        case "PermissionRequest":
            // hidden sessions (side chats, Done, another account than the one picked): no card; the question goes
            // straight back to Claude's own prompt
            if !canSee(a) { break }
            a.seen = true
            let id = UUID().uuidString
            held[id] = conn
            let input = e["tool_input"] as? [String: Any] ?? [:]
            let qs = e["tool_name"] as? String == "AskUserQuestion" ? questionsIn(input) : []
            let sugg = (e["permission_suggestions"] as? [[String: Any]] ?? []).filter { s in
                // only "allow"-side updates can be sent back from a hook
                s["type"] as? String != "addRules" || (s["behavior"] as? String ?? "allow") == "allow"
            }
            a.asks.append(Ask(id: id, text: askText(e), code: askCode(e), questions: qs, input: input,
                              key: toolKey(e["tool_name"] as? String ?? "", input), suggestions: sugg))
            a.mood = .needsYou
            a.detail = qs.isEmpty ? "wants permission" : "has a question for you"
            holdId = id
        case "Notification":
            let type = e["notification_type"] as? String ?? ""
            if type == "permission_prompt" && a.asks.isEmpty {
                a.mood = .needsYou
                a.detail = "needs permission · answer in \(a.appName)"
            } else if type == "elicitation_dialog" || type == "agent_needs_input" {
                a.mood = .needsYou
                a.detail = "has a question for you in \(a.appName)"
            }
        case "Stop":
            a.helpers = 0
            settle(&a, a.asks.map(\.id))
            if a.asks.isEmpty {
                a.mood = .idle
                a.detail = "done · waiting for you"
            }
        case "SessionEnd":
            settle(&a, a.asks.map(\.id))
            if a.listedByApp {  // the desktop app stops an idle session's process; it's still open in the sidebar
                a.mood = .idle
                a.detail = "idle"
                a.helpers = 0
            } else {
                a.mood = .done
                a.detail = "session closed"
                a.endedAt = Date()
            }
        default:
            break
        }
        agents[i] = a
        // sound and popup only for sessions you can see (not hidden, and on the account picked in the header)
        if a.mood != before && a.mood == .needsYou && canSee(a) && !muted && !testMode {
            NSSound(named: "Glass")?.play()
        }
        // every new permission card or question, and any session that starts waiting for you
        if a.seen && canSee(a) && (holdId != nil || (a.mood != before && a.mood == .needsYou)) {
            DispatchQueue.main.async { [weak self] in self?.onRequest?() }
        }
        return holdId
    }

    /// decision: "allow" / "deny", or nil to hand the question back to VS Code.
    /// always: one of the ask's suggestions, sent back as updatedPermissions ("Yes, and don't ask again").
    func answer(_ askId: String, _ decision: String?, always: [String: Any]? = nil) {
        if let c = held.removeValue(forKey: askId) {
            var body: [String: Any] = [:]
            if let d = decision { body["decision"] = d }
            if decision == "allow", let s = always { body["updatedPermissions"] = [s] }
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            Server.reply(c, String(data: data, encoding: .utf8) ?? "{}")
        }
        clearAsk(askId, detail: decision == "allow" ? (always != nil ? "always allowed · back to work" : "allowed · back to work")
                              : decision == "deny" ? "denied" : "asking in %APP%")
    }

    /// AskUserQuestion answered in the widget: allow it with the answers filled in (question text → label(s)).
    func answer(_ askId: String, answers: [String: String]) {
        guard let i = agents.firstIndex(where: { $0.asks.contains { $0.id == askId } }),
              let ask = agents[i].asks.first(where: { $0.id == askId }) else { return }
        if let c = held.removeValue(forKey: askId) {
            var input = ask.input
            input["answers"] = answers
            let body: [String: Any] = ["decision": "allow", "updatedInput": input]
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            Server.reply(c, String(data: data, encoding: .utf8) ?? "{}")
        }
        clearAsk(askId, detail: "answered · back to work")
    }

    /// Questions answered in VS Code (their tool ran / was refused, or the turn moved on): let the waiting
    /// hooks go with no decision and take the cards off. Works on the agent copy being edited.
    func settle(_ a: inout Agent, _ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids { if let c = held.removeValue(forKey: id) { Server.reply(c, "{}") } }
        a.asks.removeAll { ids.contains($0.id) }
        if a.asks.isEmpty && a.mood == .needsYou {
            a.mood = .working
            a.detail = "answered in \(a.appName)"
        }
    }

    /// The hook went away without our answer (answered in VS Code, or it timed out).
    func dropAsk(_ askId: String) {
        guard held.removeValue(forKey: askId) != nil else { return }
        clearAsk(askId, detail: "answered in %APP%")
    }

    private func clearAsk(_ askId: String, detail: String) {
        guard let i = agents.firstIndex(where: { $0.asks.contains { $0.id == askId } }) else { return }
        agents[i].asks.removeAll { $0.id == askId }
        if agents[i].asks.isEmpty && agents[i].mood == .needsYou {
            agents[i].mood = .working
            agents[i].detail = detail.replacingOccurrences(of: "%APP%", with: agents[i].appName)
        }
    }

    func focus(_ a: Agent) {
        if a.desktop {
            // the app's own deep link opens that exact session; otherwise just bring the app forward
            if let id = a.localId, let url = URL(string: "claude://code/continue?session=\(id)") {
                openInDesktopApp(url, home: a.desktopHome)
            } else {
                bringAppForward("com.anthropic.claudefordesktop")
            }
            return
        }
        if a.otherApp { bringAppForward(a.appId); return }
        // Chat-panel tabs: the helper extension opens the session by id through the Claude extension's
        // own command (reveals its tab, or reopens it), so VS Code never asks "allow extension to open URI?".
        if a.panel, a.id.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil {
            writeCommand("focus", a, extra: ["session_id": a.id])
            bringVSCodeForward()
            return
        }
        if a.claudePid > 0 { writeCommand("focus", a) }
        bringVSCodeForward()
    }

    /// × on a row: closes the session's tab in VS Code (terminal tab by pid, chat tab by its title, via the
    /// Agent Huddle helper extension). Already-closed sessions just leave the list.
    func close(_ a: Agent) {
        guard let i = agents.firstIndex(where: { $0.id == a.id }) else { return }
        // desktop app chats can't be closed from outside: × just clears the row (it comes back if the chat is used again)
        if a.desktop || a.otherApp || a.endedAt != nil || a.claudePid == 0 || kill(pid_t(a.claudePid), 0) != 0 {
            for ask in a.asks { answer(ask.id, nil) }  // its questions go back to Claude's own prompt
            agents.remove(at: i)
            if openId == a.id { openId = nil }
            return
        }
        for ask in a.asks { answer(ask.id, nil) }
        var extra: [String: Any] = a.titleRank == 1 || a.titleRank == 2 ? ["title": a.name] : [:]
        if a.panel { extra["session_id"] = a.id }  // chat tab: the extension (0.0.10+) closes it by session id
        let file = writeCommand("close", a, extra: extra)
        agents[i].detail = "closing…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let j = self.agents.firstIndex(where: { $0.id == a.id }) else { return }
            // gone, or a chat tab whose close the extension picked up (its process can outlive the tab)
            let claimed = a.panel && file.map { !FileManager.default.fileExists(atPath: $0.path) } == true
            if kill(pid_t(a.claudePid), 0) != 0 || claimed {
                self.agents.remove(at: j)
                if self.openId == a.id { self.openId = nil }
            } else if self.agents[j].detail == "closing…" {
                self.agents[j].detail = "couldn't close it · close the tab in \(a.appName)"
            }
        }
    }

    @discardableResult
    private func writeCommand(_ action: String, _ a: Agent, extra: [String: Any] = [:]) -> URL? {
        try? FileManager.default.createDirectory(at: commandsDir, withIntermediateDirectories: true)
        let json: [String: Any] = ["action": action, "claude_pid": a.claudePid, "claude_ppid": a.claudePpid,
                                   "session_id": a.id, "cwd": a.cwd, "panel": a.panel,
                                   "at": Date().timeIntervalSince1970].merging(extra) { x, _ in x }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(Int.random(in: 1000...9999))"
        let tmp = commandsDir.appendingPathComponent(name + ".tmp")
        try? data.write(to: tmp)
        let dest = commandsDir.appendingPathComponent(name + ".json")
        try? FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    /// With two copies of the desktop app (one per account, each on its own data folder), a plain claude:// link
    /// goes to whichever copy macOS picks. Hand it to the copy that runs this session instead: the running app
    /// started with --user-data-dir=<its data folder> (none for the main app's own folder).
    private func openInDesktopApp(_ url: URL, home: String?) {
        let mainHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude").path
        guard let home, home != mainHome else {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop"),
               app.path == "/Applications/Claude.app" {
                NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(url)
            }
            return
        }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,args="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let line = out.split(separator: "\n").first { $0.hasSuffix("/Contents/MacOS/Claude --user-data-dir=\(home)") }
        guard let pid = line.flatMap({ Int32($0.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") }),
              let app = NSRunningApplication(processIdentifier: pid)?.bundleURL else {
            NSWorkspace.shared.open(url)  // that copy isn't running: let macOS (or your link router) pick
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--user-data-dir=\(home)"]
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: cfg)
    }

    private func bringVSCodeForward() { bringAppForward("com.microsoft.VSCode") }

    private func bringAppForward(_ bundleId: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }

    /// Every few seconds: drop closed sessions, notice killed ones, sweep stale command files.
    func tidy() {
        let now = Date()
        for i in agents.indices where agents[i].endedAt == nil && agents[i].claudePid > 0 && agents[i].asks.isEmpty {
            if kill(pid_t(agents[i].claudePid), 0) != 0 {
                if agents[i].listedByApp {  // still open in the desktop app, just without a process now
                    agents[i].claudePid = 0
                    agents[i].mood = .idle
                    agents[i].detail = "idle"
                    agents[i].helpers = 0
                } else {
                    agents[i].mood = .done
                    agents[i].detail = "session closed"
                    agents[i].endedAt = now
                }
            }
        }
        agents.removeAll { a in
            if a.listedByApp { return false }
            if let end = a.endedAt { return now.timeIntervalSince(end) > 6 }
            return a.claudePid == 0 && now.timeIntervalSince(a.lastSeen) > 7200
        }
        tails = tails.filter { id, _ in agents.contains { $0.id == id } }
        if let id = openId, !agents.contains(where: { $0.id == id }) { openId = nil }
        if let files = try? FileManager.default.contentsOfDirectory(at: commandsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for f in files {
                let mod = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
                if now.timeIntervalSince(mod) > 20 { try? FileManager.default.removeItem(at: f) }
            }
        }
        syncDesktop()
    }

    /// Mirror the desktop app's open Code-tab sessions (read off the main thread, applied here).
    func syncDesktop() {
        guard !syncing, !testMode else { return }  // the stress test uses only its own fake sessions
        syncing = true
        desktopIndex.queue.async { [weak self] in
            guard let self else { return }
            let r = self.desktopIndex.refresh()
            let accounts = claudeAccounts()
            DispatchQueue.main.async {
                if self.accountLabels != accounts.labels { self.accountLabels = accounts.labels }
                self.configAccounts = accounts.configs
                self.applyDesktop(r.byCli, r.done)
                self.syncing = false
            }
        }
    }

    private func visible(_ s: DesktopSession, _ done: Set<String>) -> Bool {
        !s.archived && !s.sideChat && !done.contains(s.localId)
    }

    private func applyDesktop(_ byCli: [String: DesktopSession], _ done: Set<String>) {
        doneLocals = done
        desktopByCli = byCli
        let cliFor = Dictionary(byCli.values.map { ($0.localId, $0.cliId) }, uniquingKeysWith: { x, _ in x })
        var listed = Set<String>()
        for i in agents.indices {
            guard let s = byCli[agents[i].id] else {
                // no longer in the app, or the app's session moved on to a new CLI session id (a new row takes over)
                let movedOn = agents[i].localId.map { cliFor[$0] != nil && cliFor[$0] != agents[i].id } ?? false
                if agents[i].listedByApp || movedOn { agents[i].listedByApp = false; agents[i].hidden = true }
                continue
            }
            listed.insert(s.cliId)
            mirror(s, done, into: &agents[i])
        }
        for s in byCli.values.sorted(by: { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) })
        where !listed.contains(s.cliId) && visible(s, done) {
            var a = Agent(id: s.cliId, color: palette[nextColor % palette.count])
            nextColor += 1
            a.appId = "com.anthropic.claudefordesktop"
            a.cwd = s.cwd
            a.detail = "idle"
            mirror(s, done, into: &a)
            agents.append(a)
        }
        releaseUnseenAsks()
    }

    private func mirror(_ s: DesktopSession, _ done: Set<String>, into a: inout Agent) {
        let show = visible(s, done)
        if a.localId != s.localId { a.localId = s.localId }
        if !a.desktop { a.desktop = true }
        if a.hidden == show { a.hidden = !show }
        if a.listedByApp != show { a.listedByApp = show }
        if show && !a.seen { a.seen = true }
        if a.account != s.account { a.account = s.account }
        if a.desktopHome == nil { a.desktopHome = s.home }  // the hook's own value, when there is one, is exact
        // listed again (unarchived, moved out of Done…) after it was marked closed: back to idle, not stuck unseen
        if show && (a.mood == .done || a.endedAt != nil) { a.mood = .idle; a.detail = "idle"; a.endedAt = nil }
        if a.summary != s.summary { a.summary = s.summary }
        if a.summaryFor != s.summaryFor { a.summaryFor = s.summaryFor }
        // its transcript, so subagents show for desktop sessions the hooks haven't reported since the widget started
        if a.transcript == nil, let t = s.transcript { a.transcript = t }
        if a.needsAction != s.needsAction { a.needsAction = s.needsAction }
        if a.lastActivity != s.lastActivity { a.lastActivity = s.lastActivity }
        if a.cwd.isEmpty && !s.cwd.isEmpty { a.cwd = s.cwd }
        // the sidebar's title wins over a name guessed from the first prompt
        if !s.title.isEmpty, a.titleRank <= 2, a.name != s.title { a.name = s.title; a.titleRank = 2; a.named = true }
    }
}

// MARK: - Claude desktop app sessions

/// A brand-new desktop session, before the next index pass: find its file now. Searches the data folder of the app
/// copy that runs it (the hook's desktop_home), or every "Application Support/Claude*" one; only files saved in the
/// last 3 days (a session that's sending events was just saved).
func desktopSession(_ cliId: String, home: String?) -> (localId: String, sideChat: Bool, account: String)? {
    let fm = FileManager.default
    let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    let homes = home.map { [URL(fileURLWithPath: $0)] }
        ?? ((try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix("Claude") }
    let since = Date().addingTimeInterval(-3 * 86400)
    let needle = Data(cliId.utf8)
    for h in homes {
        let base = h.appendingPathComponent("claude-code-sessions")
        for acct in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: acct.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)) ?? [] {
                let files = (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                for f in files where f.lastPathComponent.hasPrefix("local_") && f.pathExtension == "json" {
                    guard ((try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) > since,
                          let data = try? Data(contentsOf: f), data.range(of: needle) != nil,
                          let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          j["cliSessionId"] as? String == cliId else { continue }
                    let local = j["sessionId"] as? String ?? f.deletingPathExtension().lastPathComponent
                    // a "btw" side chat: started from another session as a side question
                    let side = (j["spawnedFrom"] as? [String: Any])?["btw"] as? Bool == true
                    return (local, side, "\(acct.lastPathComponent)/\(org.lastPathComponent)")
                }
            }
        }
    }
    return nil
}

struct DesktopSession {
    let localId: String  // local_…
    let cliId: String    // the session id the hooks report
    let title: String
    let cwd: String
    let archived: Bool
    let sideChat: Bool
    let parent: String?  // local_… of the session it was started from (nested under it in the sidebar)
    let lastActivity: Date?
    let summary: String?      // postTurnSummary.status_detail: the sidebar's one-line status after the last turn
    let needsAction: String?  // postTurnSummary.needs_action: what it's waiting for from you
    let account: String       // "<account uuid>/<org uuid>"
    let home: String          // data folder of the app copy that runs it
    let summaryFor: String?   // postTurnSummaryFor: the turn the summary is about
    let transcript: String?   // <config folder>/projects/<folder>/<cliSessionId>.jsonl, when found
}

/// Where Claude Code keeps a session's transcript: <config folder>/projects/<cwd with every non-alphanumeric
/// character as "-">/<session id>.jsonl. A folder name over 200 characters is cut there and given a hash suffix.
func transcriptPath(cwd: String, sessionId: String) -> String? {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    let enc = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    let roots = ((try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.lastPathComponent.hasPrefix(".claude") }.map { $0.appendingPathComponent("projects") }
    for r in roots {
        let p = r.appendingPathComponent(enc).appendingPathComponent(sessionId + ".jsonl").path
        if fm.fileExists(atPath: p) { return p }
    }
    guard enc.count > 200 else { return nil }
    let prefix = String(enc.prefix(200))
    for r in roots {
        for d in (try? fm.contentsOfDirectory(atPath: r.path)) ?? [] where d.hasPrefix(prefix) {
            let p = r.appendingPathComponent(d).appendingPathComponent(sessionId + ".jsonl").path
            if fm.fileExists(atPath: p) { return p }
        }
    }
    return nil
}

/// The desktop app's Code-tab sessions and sidebar groups, for every copy of the app on this Mac (one per account,
/// each with its own data folder, e.g. "Application Support/Claude" and "Application Support/Claude-Gmail").
/// Only used on `queue`.
/// - Sessions: one local_….json per session under <data folder>/claude-code-sessions/<account>/<org>/ (a copy may
///   link to another's folder; each folder is read once). Files are parsed again only when they change.
/// - Done: the sidebar's custom group named "Done" (you or a scheduled task file sessions there). Each copy stores
///   it in its claude_desktop_config.json → preferences.epitaxyPrefs["dframe-group-scopes"][<account>/<org>]:
///   groups [{id, name}] and assignments {"code:local_…": group id}. A nested session has no entry of its own: it
///   goes where the session it was started from goes.
final class DesktopSessions {
    let queue = DispatchQueue(label: "agent-huddle.desktop-sessions", qos: .utility)
    private var cache: [String: (mtime: Date, s: DesktopSession?)] = [:]  // file path → parsed
    private var configs: [String: (mtime: Date?, scopes: [String: (assignments: [String: String], done: Set<String>)])] = [:]

    func refresh() -> (byCli: [String: DesktopSession], done: Set<String>) {
        let fm = FileManager.default
        let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let homes = ((try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Claude") }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("claude-code-sessions").path) }
        // the sidebar groups of every copy, merged by account
        var groups: [String: (assignments: [String: String], done: Set<String>)] = [:]
        for h in homes {
            for (key, g) in loadGroups(h.appendingPathComponent("claude_desktop_config.json")) {
                groups[key, default: ([:], [])].assignments.merge(g.assignments) { x, _ in x }
                groups[key, default: ([:], [])].done.formUnion(g.done)
            }
        }
        // each account folder once (by its real path); it belongs to the copy whose config lists it
        var folders: [String: (key: String, url: URL, home: String)] = [:]
        for h in homes {
            let base = h.appendingPathComponent("claude-code-sessions")
            for acct in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
                for org in (try? fm.contentsOfDirectory(at: acct.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)) ?? [] {
                    let key = "\(acct.lastPathComponent)/\(org.lastPathComponent)"
                    let real = org.resolvingSymlinksInPath().path
                    let owns = loadGroups(h.appendingPathComponent("claude_desktop_config.json"))[key] != nil
                    if folders[real] == nil || owns { folders[real] = (key, org, h.path) }
                }
            }
        }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var byLocal: [String: DesktopSession] = [:]
        var fresh: [String: (mtime: Date, s: DesktopSession?)] = [:]
        for (_, f) in folders {
            let files = ((try? fm.contentsOfDirectory(at: f.url, includingPropertiesForKeys: Array(keys))) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("local_") && $0.pathExtension == "json" }
            for url in files {
                let mtime = (try? url.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
                var entry: (mtime: Date, s: DesktopSession?)
                if let c = cache[url.path], c.mtime == mtime {
                    entry = c
                } else if let s = parse(url, account: f.key, home: f.home) {
                    entry = (mtime, s)
                } else {
                    // caught mid-save by the app: keep the last good read and try again next time
                    entry = (cache[url.path]?.mtime ?? .distantPast, cache[url.path]?.s)
                }
                fresh[url.path] = entry
                if let s = entry.s { byLocal[s.localId] = s }
            }
        }
        cache = fresh
        var done = Set<String>()
        for (id, s) in byLocal {
            let g = groups[s.account] ?? ([:], [])
            var cur: String? = id
            for _ in 0..<8 {  // own group, else the parent's
                guard let c = cur else { break }
                if let group = g.assignments["code:" + c] { if g.done.contains(group) { done.insert(id) }; break }
                cur = byLocal[c]?.parent
            }
        }
        var byCli: [String: DesktopSession] = [:]
        // A session copied to the other account keeps its CLI session id: keep the copy used most recently.
        for s in byLocal.values where !s.cliId.isEmpty {
            if let o = byCli[s.cliId], (o.lastActivity ?? .distantPast) >= (s.lastActivity ?? .distantPast) { continue }
            byCli[s.cliId] = s
        }
        return (byCli, done)
    }

    private func parse(_ url: URL, account: String, home: String) -> DesktopSession? {
        guard let data = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let spawned = j["spawnedFrom"] as? [String: Any]
        let turn = j["postTurnSummary"] as? [String: Any]
        func text(_ v: Any?) -> String? {
            guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        return DesktopSession(localId: j["sessionId"] as? String ?? url.deletingPathExtension().lastPathComponent,
                              cliId: j["cliSessionId"] as? String ?? "",
                              title: j["title"] as? String ?? "",
                              cwd: j["cwd"] as? String ?? "",
                              archived: j["isArchived"] as? Bool == true,
                              sideChat: spawned?["btw"] as? Bool == true,
                              parent: spawned?["sessionId"] as? String,
                              lastActivity: (j["lastActivityAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                              summary: text(turn?["status_detail"]),
                              needsAction: text(turn?["needs_action"]),
                              account: account, home: home,
                              summaryFor: text(j["postTurnSummaryFor"]) ?? text(turn?["summarizes_uuid"]),
                              transcript: (j["isArchived"] as? Bool == true) ? nil
                                  : text(j["cliSessionId"]).flatMap { id in text(j["cwd"]).flatMap { transcriptPath(cwd: $0, sessionId: id) } })
    }

    /// A copy's sidebar groups, re-read when the app saves its config (you moved a session, or the daily task did).
    private func loadGroups(_ file: URL) -> [String: (assignments: [String: String], done: Set<String>)] {
        let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let c = configs[file.path], c.mtime == mtime { return c.scopes }
        var out: [String: (assignments: [String: String], done: Set<String>)] = [:]
        if let data = try? Data(contentsOf: file),
           let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let prefs = (j["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any],
           let all = prefs["dframe-group-scopes"] as? [String: Any] {
            for (key, v) in all {
                guard let v = v as? [String: Any] else { continue }
                let groups = v["groups"] as? [[String: Any]] ?? []
                let done = Set(groups.compactMap { g -> String? in
                    (g["name"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() == "done" ? g["id"] as? String : nil
                })
                out[key] = (v["assignments"] as? [String: String] ?? [:], done)
            }
        }
        configs[file.path] = (mtime, out)
        return out
    }
}

/// Every Claude Code config folder in your home folder (~/.claude, ~/.claude-gmail…) and the account it's signed
/// in to (its .claude.json; the default ~/.claude keeps it in ~/.claude.json). Labels: the organisation's name, or
/// the email address for a personal account ("…'s Organization").
func claudeAccounts() -> (labels: [String: String], configs: [String: String]) {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    var labels: [String: String] = [:], configs: [String: String] = [:]
    let dirs = ((try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
        .filter { $0.lastPathComponent.hasPrefix(".claude") && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    for dir in dirs {
        let file = dir.lastPathComponent == ".claude" ? home.appendingPathComponent(".claude.json") : dir.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: file),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = j["oauthAccount"] as? [String: Any],
              let acct = o["accountUuid"] as? String, let org = o["organizationUuid"] as? String else { continue }
        let key = "\(acct)/\(org)"
        configs[dir.path] = key
        let orgName = (o["organizationName"] as? String) ?? ""
        let email = (o["emailAddress"] as? String) ?? ""
        labels[key] = !orgName.isEmpty && !orgName.hasSuffix("'s Organization") ? orgName : (email.isEmpty ? orgName : email)
    }
    return (labels, configs)
}

// MARK: - Test endpoints (AGENT_HUDDLE_TEST=1 only)

extension Store {
    /// "state": every agent with its mood and asks. "answer": clicks a button on an ask, as you would:
    /// {session_id, index (which ask, default 0), decision "allow"/"deny"/"vscode", always (suggestion index),
    ///  answers {question: label}}.
    func testCommand(_ cmd: String, _ body: [String: Any]) -> String {
        if cmd == "answer" {
            guard let sid = body["session_id"] as? String, let a = agents.first(where: { $0.id == sid }) else { return #"{"ok":false,"why":"no agent"}"# }
            let n = body["index"] as? Int ?? 0
            guard n < a.asks.count else { return #"{"ok":false,"why":"no ask"}"# }
            let ask = a.asks[n]
            if let ans = body["answers"] as? [String: String] { answer(ask.id, answers: ans) }
            else {
                let d = body["decision"] as? String
                let always = (body["always"] as? Int).flatMap { $0 < ask.suggestions.count ? ask.suggestions[$0] : nil }
                answer(ask.id, d == "vscode" ? nil : d, always: always)
            }
            return #"{"ok":true}"#
        }
        let list: [[String: Any]] = agents.map { a in
            ["id": a.id, "name": a.name, "seen": a.seen, "mood": "\(a.mood)", "detail": a.detail, "helpers": a.helpers,
             "ended": a.endedAt != nil, "panel": a.panel, "pid": a.claudePid,
             "asks": a.asks.map { ["text": $0.text, "full": ([$0.text] + $0.code.map(\.text)).joined(separator: "\n"), "questions": $0.questions.count, "suggestions": $0.suggestions.map { suggestionLabel($0, cwd: a.cwd) }] }]
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["agents": list, "held": held.count, "order": shown.map(\.id)])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

// MARK: - Subagents

extension Store {
    /// Every 2 s: each listed session's subagents, from <transcript without .jsonl>/subagents/agent-<id>.meta.json
    /// ({agentType, description, finished}) and the latest tool call in agent-<id>.jsonl.
    func pollSubagents() {
        let fm = FileManager.default
        let now = Date()
        for i in agents.indices where agents[i].seen && canSee(agents[i]) && agents[i].mood != .done {
            guard let t = agents[i].transcript, t.hasSuffix(".jsonl") else { continue }
            let dir = URL(fileURLWithPath: String(t.dropLast(6))).appendingPathComponent("subagents")
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
                if !agents[i].subagents.isEmpty { agents[i].subagents = [] }
                continue
            }
            var subs: [(Subagent, Date)] = []
            for n in names where n.hasSuffix(".meta.json") {
                let base = String(n.dropLast(10))  // agent-<id>
                let log = dir.appendingPathComponent(base + ".jsonl")
                let mod = (try? log.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let age = now.timeIntervalSince(mod)
                guard age < 900 else { continue }  // nothing for 15 min: gone (finished long ago, or its session died)
                guard let data = try? Data(contentsOf: dir.appendingPathComponent(n)),
                      let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let finished = m["finished"] as? Bool == true
                if finished && age > 20 { continue }  // a finished one stays ~20 s, so you see it complete
                let activity = finished ? "done" : subActivity(log, mod)
                subs.append((Subagent(id: base, type: m["agentType"] as? String ?? "agent",
                                      description: m["description"] as? String ?? "",
                                      running: !finished, activity: activity), mod))
            }
            let list = subs.sorted { ($0.0.running ? 0 : 1, $1.1) < ($1.0.running ? 0 : 1, $0.1) }.map(\.0)
            if agents[i].subagents != list { agents[i].subagents = list }
        }
    }

    /// The latest tool call in a subagent's transcript (last 64 KB), as "Bash · git status".
    private func subActivity(_ log: URL, _ mod: Date) -> String {
        if let c = subCache[log.path], c.mtime == mod { return c.text }
        var text = "thinking…"
        if let fh = try? FileHandle(forReadingFrom: log) {
            defer { try? fh.close() }
            let size = (try? fh.seekToEnd()) ?? 0
            try? fh.seek(toOffset: size > 65536 ? size - 65536 : 0)
            let data = (try? fh.readToEnd()) ?? Data()
            for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
                guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      row["type"] as? String == "assistant",
                      let parts = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
                if let use = parts.last(where: { $0["type"] as? String == "tool_use" }) {
                    let name = use["name"] as? String ?? "tool"
                    let input = use["input"] as? [String: Any] ?? [:]
                    let what = ["description", "command", "file_path", "pattern", "url", "query", "prompt"]
                        .compactMap { input[$0] as? String }.first ?? ""
                    let short = what.split(separator: "\n").first.map(String.init) ?? ""
                    text = short.isEmpty ? name : "\(name) · \(rel(short))"
                } else {
                    text = "writing…"
                }
                break
            }
        }
        subCache[log.path] = (mod, clip(text, 80))
        return clip(text, 80)
    }
}

// MARK: - Live transcript (steps + actions)

let stepPattern = try! NSRegularExpression(pattern: #"(?m)^[ \t>*_]*[▰▱]{2,}\s*(\d+)\s*/\s*(\d+)\s*·\s*([^\n]+)"#)

extension Store {
    /// Every second: read whatever each agent's transcript gained since last time.
    func pollTranscripts() {
        for i in agents.indices {
            guard let path = agents[i].transcript, agents[i].endedAt == nil || openId == agents[i].id,
                  let fh = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? fh.close() }
            let id = agents[i].id
            var tail = tails[id] ?? Tail()
            let size = (try? fh.seekToEnd()) ?? 0
            if !tail.started {  // first look: only the last 1.5 MB, starting at a line break
                tail.started = true
                tail.offset = size > 1_500_000 ? size - 1_500_000 : 0
                tail.skipFirst = tail.offset > 0
            }
            if size < tail.offset { tail = Tail(offset: 0, rest: Data(), started: true, skipFirst: false) }
            guard size > tail.offset else { tails[id] = tail; continue }
            try? fh.seek(toOffset: tail.offset)
            let data = fh.readData(ofLength: Int(min(size - tail.offset, 4_000_000)))
            tail.offset += UInt64(data.count)
            var lines = (tail.rest + data).split(separator: 0x0a, omittingEmptySubsequences: false)
            tail.rest = Data(lines.removeLast())
            if tail.skipFirst, !lines.isEmpty { lines.removeFirst(); tail.skipFirst = false }
            tails[id] = tail
            var a = agents[i]
            var changed = false
            for line in lines where apply(Data(line), to: &a) { changed = true; a.seen = true }
            if changed { agents[i] = a }
        }
    }

    private func apply(_ line: Data, to a: inout Agent) -> Bool {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        // VS Code's tab title: auto ("ai-title") or renamed by you ("custom-title"); a skill name still wins
        for (kind, key, rank) in [("ai-title", "aiTitle", 1), ("custom-title", "customTitle", 2)] where row["type"] as? String == kind {
            guard let t = row[key] as? String, !t.isEmpty, rank >= a.titleRank, a.name != t || a.titleRank != rank else { return false }
            a.name = t
            a.titleRank = rank
            return true
        }
        guard let msg = row["message"] as? [String: Any] else { return false }
        // Stopped with Esc / the stop button: no Stop hook fires, but the transcript says so, so the bot stops moving.
        // Only an interrupt newer than the last hook event counts: older ones are history replayed on first read.
        let content = msg["content"]
        let texts = (content as? String).map { [$0] } ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        if row["type"] as? String == "user", a.mood == .working, a.asks.isEmpty,
           texts.contains(where: { $0.hasPrefix("[Request interrupted by user") }),
           let ts = (row["timestamp"] as? String).flatMap(parseISODate), ts >= a.lastSeen.addingTimeInterval(-2) {
            a.mood = .idle
            a.helpers = 0
            a.detail = "stopped · waiting for you"
            return true
        }
        // A new request from you clears a finished progress bar ("6/6 · Done"); an unfinished one stays
        // (a "go" or an answer mid-job carries on the same job).
        if row["type"] as? String == "user", isPrompt(row, msg["content"]), let s = a.step, s.n >= s.total {
            a.step = nil
            return true
        }
        guard let parts = msg["content"] as? [[String: Any]] else { return false }
        var changed = false
        for part in parts {
            switch part["type"] as? String {
            case "text":
                let text = part["text"] as? String ?? ""
                let ns = text as NSString
                // only Claude's own lines: user rows carry CLAUDE.md, whose example bar ends "6/6 · Done"
                if row["type"] as? String == "assistant",
                   let m = stepPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).last {
                    let label = ns.substring(with: m.range(at: 3)).replacingOccurrences(of: "✅", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    a.step = Step(n: Int(ns.substring(with: m.range(at: 1))) ?? 0,
                                  total: Int(ns.substring(with: m.range(at: 2))) ?? 0, label: label)
                    changed = true
                }
            case "tool_use":
                let id = part["id"] as? String ?? UUID().uuidString
                useKeys[id] = toolKey(part["name"] as? String ?? "", part["input"])  // removed again by its result
                if useKeys.count > 400 { useKeys.removeAll() }
                a.actions.append(makeAction(id, part["name"] as? String ?? "tool", part["input"] as? [String: Any] ?? [:], cwd: a.cwd))
                if a.actions.count > 40 { a.actions.removeFirst(a.actions.count - 40) }
                changed = true
            case "tool_result":
                if let id = part["tool_use_id"] as? String, let key = useKeys.removeValue(forKey: id) {
                    let ids = a.asks.filter { $0.key == key }.map(\.id)
                    if !ids.isEmpty { settle(&a, ids); changed = true }
                }
                guard let id = part["tool_use_id"] as? String, let k = a.actions.lastIndex(where: { $0.id == id }) else { continue }
                a.actions[k].result = clip(resultText(part["content"]), 20000)
                a.actions[k].state = part["is_error"] as? Bool == true ? .failed : .done
                changed = true
            default:
                break
            }
        }
        return changed
    }
}

/// A user row you typed (not a tool result, skill text, task notification or compaction summary).
func isPrompt(_ row: [String: Any], _ content: Any?) -> Bool {
    if row["isMeta"] as? Bool == true || row["isCompactSummary"] as? Bool == true { return false }
    var text = content as? String ?? ""
    if let parts = content as? [[String: Any]] {
        if parts.contains(where: { $0["type"] as? String == "tool_result" }) { return false }
        text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
    }
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !t.isEmpty && !t.hasPrefix("<")
}

func resultText(_ c: Any?) -> String {
    if let s = c as? String { return s }
    if let arr = c as? [[String: Any]] { return arr.compactMap { $0["text"] as? String }.joined(separator: "\n") }
    return ""
}

/// A path as short as it can go: relative to the session's folder, else with ~ for your home folder.
func rel(_ p: String, _ cwd: String = "") -> String {
    var p = p
    if !cwd.isEmpty { p = p.replacingOccurrences(of: cwd.hasSuffix("/") ? cwd : cwd + "/", with: "") }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return p.replacingOccurrences(of: home + "/", with: "~/")
}

func lines(_ s: String, _ kind: CodeLine.Kind, max: Int = 60) -> [CodeLine] {
    s.split(separator: "\n", omittingEmptySubsequences: false).prefix(max).map { CodeLine(text: String($0), kind: kind) }
}

func makeAction(_ id: String, _ tool: String, _ input: [String: Any], cwd: String = "") -> Action {
    let path = input["file_path"] as? String ?? ""
    switch tool {
    case "Read":
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: [])
    case "Edit":
        let lead = lines(input["old_string"] as? String ?? "", .del, max: 30) + lines(input["new_string"] as? String ?? "", .add, max: 30)
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lead)
    case "MultiEdit":
        let edits = input["edits"] as? [[String: Any]] ?? []
        let lead = edits.prefix(4).flatMap { lines($0["old_string"] as? String ?? "", .del, max: 12) + lines($0["new_string"] as? String ?? "", .add, max: 12) }
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lead)
    case "Write":
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lines(input["content"] as? String ?? "", .add))
    case "Bash":
        return Action(id: id, tool: tool, title: clip(input["description"] as? String ?? "Command", 40),
                      path: input["description"] as? String ?? "",
                      lead: lines("$ " + (input["command"] as? String ?? ""), .cmd, max: 12))
    case "Grep", "Glob":
        return Action(id: id, tool: tool, title: clip(input["pattern"] as? String ?? "search", 40), path: rel(input["path"] as? String ?? "", cwd), lead: [])
    case "Skill":
        return Action(id: id, tool: tool, title: input["skill"] as? String ?? "skill", path: "Skill",
                      lead: lines(input["args"] as? String ?? "", .dim, max: 8))
    case "Agent", "Task":
        return Action(id: id, tool: tool, title: clip(input["description"] as? String ?? "Helper", 40), path: "Helper agent",
                      lead: lines(input["prompt"] as? String ?? "", .dim, max: 20))
    case "WebFetch", "WebSearch":
        return Action(id: id, tool: tool, title: tool == "WebFetch" ? "Fetch page" : "Web search",
                      path: clip(input["url"] as? String ?? input["query"] as? String ?? "", 60), lead: [])
    default:
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let short = tool.hasPrefix("mcp__") ? mcpName(tool) : tool
        return Action(id: id, tool: tool, title: short, path: tool.hasPrefix("mcp__") ? (tool.components(separatedBy: "__").dropFirst().first ?? "") : "",
                      lead: lines(String(decoding: data, as: UTF8.self), .dim, max: 20))
    }
}

func icon(_ tool: String) -> String {
    switch tool {
    case "Read": return "doc.text"
    case "Edit", "MultiEdit", "Write", "NotebookEdit": return "pencil"
    case "Bash": return "apple.terminal"
    case "Grep", "Glob": return "magnifyingglass"
    case "Skill": return "sparkles"
    case "Agent", "Task": return "person.2"
    case "WebFetch", "WebSearch": return "globe"
    default: return tool.contains("firecrawl") || tool.contains("chrome") ? "globe" : "wrench.and.screwdriver"
    }
}

// MARK: - Naming and descriptions

/// "Review · auth flow" when the prompt starts with a slash command (/review auth flow); nil otherwise.
/// A command name beats the chat's auto title, since it says what the session is for.
func skillName(_ prompt: String) -> String? {
    let p = firstLine(prompt)
    guard p.hasPrefix("/"), let m = p.range(of: #"^/([A-Za-z0-9][A-Za-z0-9:_-]*)"#, options: .regularExpression) else { return nil }
    let cmd = String(p[m].dropFirst()).split(separator: ":").last.map(String.init) ?? ""
    let label = cmd.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
    let rest = p[m.upperBound...].trimmingCharacters(in: .whitespaces)
    return rest.isEmpty ? label : "\(label) · " + clip(rest.split(separator: " ").prefix(4).joined(separator: " "), 24)
}

/// The first line you actually typed (skips injected blocks like <browser_instruction>…).
func firstLine(_ prompt: String) -> String {
    let lines = prompt.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    return lines.first(where: { !$0.isEmpty && !$0.hasPrefix("<") && !$0.hasPrefix("#") }) ?? (lines.first ?? prompt)
}

func nameFor(_ prompt: String) -> String {
    clip(firstLine(prompt).split(separator: " ").prefix(5).joined(separator: " "), 30)
}

/// mcp__github__create_issue → "github · create issue" (server, then the tool with spaces).
func mcpName(_ t: String) -> String {
    let parts = t.components(separatedBy: "__").dropFirst()
    guard let server = parts.first else { return t }
    let tool = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
    let srv = server.replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ")
    return tool.isEmpty ? srv : "\(srv) · \(tool)"
}

func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n - 1)) + "…" : s }

func base(_ path: Any?) -> String { ((path as? String) ?? "").split(separator: "/").last.map(String.init) ?? "a file" }

func toolName(_ e: [String: Any]) -> String {
    let t = e["tool_name"] as? String ?? "tool"
    if t.hasPrefix("mcp__") { return mcpName(t) }
    return t
}

/// Short status line for PreToolUse.
func describe(_ e: [String: Any]) -> String {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    switch e["tool_name"] as? String ?? "" {
    case "Bash": return clip((input["description"] as? String) ?? (input["command"] as? String) ?? "running a command", 60)
    case "Edit", "Write", "MultiEdit", "NotebookEdit": return "editing \(base(input["file_path"]))"
    case "Read": return "reading \(base(input["file_path"]))"
    case "Grep", "Glob": return "searching files"
    case "Skill": return "running \(input["skill"] as? String ?? "a skill")"
    case "Agent", "Task": return "helper: " + clip(input["description"] as? String ?? "working", 40)
    case "WebFetch", "WebSearch": return "browsing the web"
    default:
        let t = e["tool_name"] as? String ?? ""
        if t.contains("firecrawl") || t.contains("chrome") { return "browsing the web" }
        return "using \(toolName(e))"
    }
}

/// Title line of the permission card.
func askText(_ e: [String: Any]) -> String {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    let tool = e["tool_name"] as? String ?? "tool"
    switch tool {
    case "Bash": return clip(input["description"] as? String ?? "Run a command", 120)
    case "Edit", "Write", "MultiEdit", "NotebookEdit", "Read":
        let path = rel(input["file_path"] as? String ?? input["notebook_path"] as? String ?? "", e["cwd"] as? String ?? "")
        return "\(tool) · \(clip(path, 200))"
    case "WebFetch": return "Fetch · " + clip(input["url"] as? String ?? "", 200)
    default: return toolName(e)
    }
}

/// Everything the card shows under the title: the whole command, the edit as a red/green diff, or the input.
func askCode(_ e: [String: Any]) -> [CodeLine] {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    let tool = e["tool_name"] as? String ?? "tool"
    switch tool {
    case "Bash": return lines("$ " + (input["command"] as? String ?? ""), .cmd, max: 400)
    case "Edit", "MultiEdit", "Write": return makeAction("", tool, input, cwd: e["cwd"] as? String ?? "").lead
    case "NotebookEdit": return lines(input["new_source"] as? String ?? "", .add, max: 60)
    case "Read": return []
    case "WebFetch": return lines(input["prompt"] as? String ?? "", .dim, max: 20)
    default:
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return lines(String(decoding: data, as: UTF8.self), .dim, max: 60)
    }
}

// MARK: - Local server (127.0.0.1 only, bearer token)

final class Server {
    let store: Store
    let token = UUID().uuidString
    var listener: NWListener!

    init(store: Store) { self.store = store }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            self?.read(c, Data())
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let self, let port = self.listener.port?.rawValue { self.writeServerFile(Int(port)) }
        }
        listener.start(queue: .main)
    }

    private func writeServerFile(_ port: Int) {
        // The folder and the token file are only ever readable by you: the file is created 0600 from the start
        // (in a temp file, then moved into place), never written first and locked down after.
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        chmod(stateDir.path, 0o700)
        let json = "{\"port\":\(port),\"token\":\"\(token)\",\"pid\":\(getpid())}"
        let tmp = stateDir.appendingPathComponent(".server.json.tmp")
        unlink(tmp.path)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        _ = json.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        rename(tmp.path, serverFile.path)
    }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = soFar
            if let data { buf.append(data) }
            if let (head, body) = Server.parse(buf) { self.respond(c, head, body); return }
            if done || err != nil || buf.count > 4_000_000 { c.cancel(); return }
            self.read(c, buf)
        }
    }

    static func parse(_ buf: Data) -> (String, Data)? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
        var length = 0
        for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = buf[end.upperBound...]
        return body.count >= length ? (head, Data(body.prefix(length))) : nil
    }

    private func respond(_ c: NWConnection, _ head: String, _ body: Data) {
        let lower = head.lowercased()
        if testMode, lower.hasPrefix("post /test/"), lower.contains("authorization: bearer \(token.lowercased())") {
            Server.reply(c, store.testCommand(lower.hasPrefix("post /test/answer ") ? "answer" : "state",
                                              (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]))
            return
        }
        guard lower.hasPrefix("post /event "), lower.contains("authorization: bearer \(token.lowercased())"),
              let e = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { Server.reply(c, "{}", status: "403 Forbidden"); return }
        guard let askId = store.handle(e, conn: c) else { Server.reply(c, "{}"); return }
        // Held open for your click. If the hook goes away first (answered in VS Code / timeout), forget it.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
            if done || err != nil { self?.store.dropAsk(askId) }
        }
    }

    static func reply(_ c: NWConnection, _ body: String, status: String = "200 OK") {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        c.send(content: Data(text.utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}

// MARK: - The blob

struct Pose { var lift = 0.0, sx = 1.0, sy = 1.0, rot = 0.0, look = 0.0 }

func pose(_ mood: Mood, _ t: Double) -> Pose {
    func hop(_ speed: Double, _ height: Double) -> Pose {
        let ph = (t * speed).truncatingRemainder(dividingBy: 1)
        let ground = max(0, 1 - min(ph, 1 - ph) * 7)  // 1 right at landing
        var p = Pose()
        p.lift = sin(ph * .pi) * height
        p.sx = 1 + 0.16 * ground
        p.sy = 1 - 0.16 * ground + 0.05 * (1 - ground)
        return p
    }
    switch mood {
    case .working:
        var p = hop(2.0, 8)
        p.look = sin(t * 1.3) * 1.8
        return p
    case .needsYou:
        var p = hop(2.8, 11)
        p.rot = sin(t * 9) * 7
        return p
    case .idle, .done:
        let b = sin(t * 1.6) * 0.035
        return Pose(lift: 0, sx: 1 + b, sy: 1 - b)
    }
}

// Cursor bots: each agent is a terminal block cursor with pixel eyes and two little legs.
// Working = steps and types (code glyphs drift out), needs you = jumps with a lime outline + "?",
// plan ready = "!" badge, idle = classic cursor blink, done = hollow outline, "– –" eyes, z.
let ink = rgb(0x0b0b0b)
let glyphs = [">_", "{}", "01", "</>", "$", "=>", "fn", "[]"]

// Drawn with one Canvas per frame (not ~15 stacked SwiftUI shapes): same look, a fraction of the CPU.
// Frame rate by mood: moving bots 20 fps, idle/closed ones 5 fps (enough for the blink). All bots share one
// clock, so the window redraws once per tick instead of once per bot.
let clockStart = Date(timeIntervalSinceReferenceDate: 0)
/// false while the panel can't be seen (covered, screen off): bots stop animating, so no CPU is spent.
final class Visibility: ObservableObject { @Published var on = true }
let visibility = Visibility()
struct Blob: View {
    let mood: Mood
    let color: Color
    let seed: Double
    var size: CGFloat = 52
    @ObservedObject private var vis = visibility

    /// Only a bot with something going on moves: working, or waiting for your answer. Idle and done ones hold still.
    var animated: Bool { mood == .working || mood == .needsYou }

    var body: some View {
        Group {
            if animated {
                TimelineView(.periodic(from: clockStart, by: vis.on ? 1.0 / 20 : 3600)) { tl in
                    frame(tl.date.timeIntervalSinceReferenceDate + seed)
                }
            } else {
                frame(0.5)  // a fixed moment: eyes open, solid block (idle), still "z" (done)
            }
        }
        .frame(width: 52, height: 52)
        .scaleEffect(size / 52)
        .frame(width: size, height: size)
        .opacity(mood == .done ? 0.55 : 1)
    }

    // bigger than the bot's 52×52 box so the hop, "?" badge and z aren't clipped; the box sits in the middle
    func frame(_ t: Double) -> some View {
        Canvas { ctx, _ in ctx.translateBy(x: 10, y: 14); draw(&ctx, t, pose(mood, t)) }
            .frame(width: 72, height: 80)
    }

    func draw(_ ctx: inout GraphicsContext, _ t: Double, _ p: Pose) {
        let alert = mood == .needsYou
        // idle: the cursor blinks (solid ↔ outline) once a second; done: always outline
        let hollow = mood == .done || (mood == .idle && t.truncatingRemainder(dividingBy: 1.1) > 0.75)
        let step = mood == .working ? sin(t * 10) : 0
        func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r, style: .continuous)
        }
        // shadow on the ground
        let sw = 24 * (1 - p.lift / 40)
        ctx.fill(Path(ellipseIn: CGRect(x: 26 - sw / 2, y: 47.25, width: sw, height: 3.5)), with: .color(.black.opacity(0.3)))
        if mood == .working {  // typed characters drifting up-right and fading
            for k in 0..<2 {
                let ph = (t * 0.9 + Double(k) * 0.5).truncatingRemainder(dividingBy: 1)
                let g = glyphs[Int(t * 0.9 + Double(k) * 0.5 + seed) % glyphs.count]
                ctx.draw(Text(g).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(lime.opacity(0.9 * (1 - ph))),
                         at: CGPoint(x: 43 + ph * 6, y: 24 - ph * 16))
            }
        }
        // the bot: offset (hop), then rotate + squash around its bottom edge
        var b = ctx
        b.translateBy(x: 0, y: -1 - p.lift)
        b.translateBy(x: 26, y: 45)
        b.rotate(by: .degrees(p.rot * 0.6))
        b.scaleBy(x: p.sx, y: p.sy)
        b.translateBy(x: -26, y: -45)
        // legs
        b.fill(rr(19, 41 + (step > 0 ? -1.5 : 0), 3, 6, 1.5), with: .color(color))
        b.fill(rr(30, 41 + (step < 0 ? -1.5 : 0), 3, 6, 1.5), with: .color(color))
        // the cursor block
        let block = rr(13, 10, 26, 32, 3.5)
        if hollow { b.stroke(block, with: .color(color), lineWidth: 2.2) } else { b.fill(block, with: .color(color)) }
        if alert { b.stroke(rr(10, 7, 32, 38, 5), with: .color(lime.opacity(0.6 + 0.4 * sin(t * 8))), lineWidth: 2) }
        // eyes
        let blink = t.truncatingRemainder(dividingBy: 3.7) < 0.13
        let ew: CGFloat, eh: CGFloat
        switch mood {
        case .done: (ew, eh) = (5.5, 1.8)  // asleep – –
        case .needsYou: (ew, eh) = (5, blink ? 1 : 6.5)  // wide
        default: (ew, eh) = (4, blink ? 1 : 5)
        }
        let eye = Color(white: hollow ? 1 : 0.043).opacity(hollow ? 0.75 : 1)
        for side in [-1.0, 1.0] {
            let cx = 26 + p.look + side * (ew / 2 + 3)
            b.fill(rr(cx - ew / 2, 22 - eh / 2, ew, eh, mood == .done ? 0 : 1), with: .color(eye))
        }
        // underscore "prompt" line at the bottom of the block while working
        if mood == .working, t.truncatingRemainder(dividingBy: 0.6) < 0.35 {
            b.fill(Path(CGRect(x: 18.5, y: 34, width: 9, height: 2)), with: .color(ink.opacity(0.85)))
        }
        if mood == .done {
            let z = (t * 0.6).truncatingRemainder(dividingBy: 1)
            ctx.draw(Text("z").font(.system(size: 9 + z * 4, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.7 * (1 - z))),
                     at: CGPoint(x: 43 + z * 5, y: 14 - z * 10))
        }
        if alert {
            let y = 9 - p.lift
            ctx.fill(rr(36.5, y - 7.5, 15, 15, 3), with: .color(lime))
            ctx.draw(Text("?").font(.system(size: 11, weight: .heavy, design: .monospaced)).foregroundColor(.black), at: CGPoint(x: 44, y: y))
        }
    }
}

// MARK: - Panel content

struct DragHandle: NSViewRepresentable {
    final class V: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { V() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Transcript timestamps: "2026-11-29T01:02:03.456Z" (fractional seconds or not).
func parseISODate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

/// Reorders live while a row is dragged over another, so you see where it lands.
struct RowDrop: DropDelegate {
    let target: String
    let store: Store
    func dropEntered(info: DropInfo) {
        guard let d = store.dragging, d != target else { return }
        withAnimation(.easeInOut(duration: 0.15)) { store.move(d, to: target) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { store.dragging = nil; return true }
}

/// "3 min ago", "2 h ago", "4 d ago"
func ago(_ d: Date) -> String {
    let s = max(0, Date().timeIntervalSince(d))
    if s < 60 { return "just now" }
    if s < 3600 { return "\(Int(s / 60)) min ago" }
    if s < 86400 { return "\(Int(s / 3600)) h ago" }
    return "\(Int(s / 86400)) d ago"
}

/// Header pill: which Claude account's sessions to show. Opens a plain menu (a SwiftUI Menu ignores the styling
/// inside this panel).
struct AccountPicker: View {
    @ObservedObject var store: Store
    var body: some View {
        Button {
            let menu = NSMenu()
            func add(_ title: String, _ key: String?) {
                let item = MenuAction.item(title) { store.accountFilter = key }
                item.state = store.accountFilter == key ? .on : .off
                menu.addItem(item)
            }
            add("All accounts", nil)
            menu.addItem(.separator())
            for c in store.accountChoices { add(c.label, c.key) }
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        } label: {
            HStack(spacing: 3) {
                Text(store.label(store.accountFilter) ?? "All accounts").lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.75))
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(Color.white.opacity(0.1)))
            .frame(maxWidth: 120)
        }
        .buttonStyle(.plain).help("Show the sessions of one Claude account")
    }
}

/// NSMenuItem that runs a closure.
final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
    static func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let target = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: "")
        item.target = target
        item.representedObject = target  // NSMenuItem holds its target weakly; this keeps it alive
        return item
    }
}

struct Pill: View {
    let title: String
    var filled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .foregroundColor(filled ? .black : .white)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(filled ? lime : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

struct Row: View {
    let a: Agent
    @ObservedObject var store: Store
    @State private var armed = false  // × clicked once; a second click within 3 s closes

    /// Grey line: account (when showing all and there's more than one) · project · how long it's been idle.
    var meta: String? {
        var parts: [String] = []
        if store.accountFilter == nil, store.accountChoices.count > 1, let l = store.label(store.accountOf(a)) { parts.append(l) }
        if a.cwd.contains("/scratch-workspaces/") { parts.append("no folder") }
        else if !a.cwd.isEmpty { parts.append((a.cwd as NSString).lastPathComponent) }
        if a.mood == .idle { parts.append(ago(a.lastActivity ?? a.lastSeen)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Blob(mood: a.mood, color: a.color, seed: a.seed)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(a.name).font(.system(size: 12, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                        if a.helpers > 0 {
                            Text("+\(a.helpers)").font(.system(size: 9, weight: .bold)).foregroundColor(.black)
                                .padding(.horizontal, 4).padding(.vertical, 1).background(Capsule().fill(a.color))
                        }
                    }
                    // idle desktop sessions: the app's own status after the last turn, or what it's waiting for
                    if a.mood == .idle, let need = store.needsLine(a) {
                        HStack(alignment: .top, spacing: 4) {
                            Text("Needs you: " + need).font(.system(size: 11, weight: .medium)).foregroundColor(lime).lineLimit(2)
                            Button { store.dismissNeeds(a) } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundColor(lime.opacity(0.6))
                            }
                            .buttonStyle(.plain).help("Dismiss (it shows again if a later turn asks something new)")
                        }
                    } else if a.mood == .idle, let s = a.summary {
                        Text(s).font(.system(size: 11)).foregroundColor(.white.opacity(0.6)).lineLimit(2)
                    } else {
                        Text(a.detail).font(.system(size: 11)).foregroundColor(.white.opacity(0.6)).lineLimit(2)
                    }
                    if let m = meta { Text(m).font(.system(size: 10)).foregroundColor(.white.opacity(0.38)).lineLimit(1) }
                    if let s = a.step { StepBar(step: s, color: a.color).padding(.top, 3) }
                    // its subagents, one line each: ● type · task — latest action
                    ForEach(a.subagents) { s in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Circle().fill(s.running ? lime : Color.white.opacity(0.3)).frame(width: 5, height: 5)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(s.description.isEmpty ? s.type : "\(s.type) · \(s.description)")
                                    .font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.75)).lineLimit(1)
                                Text(s.activity).font(.system(size: 9.5, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.42)).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .padding(.leading, 2).padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
                VStack(spacing: 2) {
                    IconButton(symbol: "eye") { store.pickedAction = nil; store.openId = a.id }.help("Watch this agent live")
                    if a.listedByApp {
                        // open in the desktop app's sidebar: it leaves the list when you move it to Done there
                    } else if armed {
                        Button { armed = false; store.close(a) } label: {
                            Text("Close").font(.system(size: 9.5, weight: .bold)).foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(rgb(0xe5484d)))
                        }
                        .buttonStyle(.plain).help(a.otherApp || a.desktop ? "Click again to remove it from the list" : "Click again to close this session in VS Code")
                    } else {
                        IconButton(symbol: "xmark") {
                            armed = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { armed = false }
                        }
                        .help(a.endedAt == nil ? "Close this session (asks once more)" : "Remove from the list")
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { store.focus(a) }
            .help("Click to open this session in \(a.appName) · drag to reorder · right-click for more")
            .contextMenu {
                Button("Open in \(a.appName)") { store.focus(a) }
                Button("Watch live") { store.pickedAction = nil; store.openId = a.id }
                Divider()
                Button("Move to top") { store.moveToEdge(a, top: true) }
                Button("Move to bottom") { store.moveToEdge(a, top: false) }
                Divider()
                if a.mood == .needsYou || !a.asks.isEmpty || store.needsLine(a) != nil {
                    Button("Dismiss “Needs you”") { store.dismissNeeds(a) }
                }
                if store.userHidden.contains(store.key(a)) {
                    Button("Show again") { store.setHidden(a, false) }
                } else {
                    Button("Hide from the huddle") { store.setHidden(a, true) }
                }
            }
            if let ask = a.asks.first, !ask.questions.isEmpty {
                QuestionCard(ask: ask, store: store, more: a.asks.count - 1, appName: a.appName) { store.answer(ask.id, nil); store.focus(a) }
                    .id(ask.id)
            } else if let ask = a.asks.first {
                AskBody(ask: ask)
                HStack(spacing: 6) {
                    Pill(title: "Allow", filled: true) { store.answer(ask.id, "allow") }
                    Pill(title: "Deny") { store.answer(ask.id, "deny") }
                    Pill(title: "In " + a.appName) { store.answer(ask.id, nil); store.focus(a) }
                    if a.asks.count > 1 {
                        Text("+\(a.asks.count - 1) more").font(.system(size: 10)).foregroundColor(.white.opacity(0.5))
                    }
                }
                ForEach(Array(ask.suggestions.enumerated()), id: \.offset) { _, s in
                    Pill(title: suggestionLabel(s, cwd: a.cwd)) { store.answer(ask.id, "allow", always: s) }
                        .help("Allow, and don't ask again for this")
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(a.mood == .needsYou ? 0.08 : 0.04)))
        .opacity(store.userHidden.contains(store.key(a)) ? 0.45 : 1)  // hidden, shown because "Show" is on
    }
}

/// AskUserQuestion in the widget: tap options (several when multi-select), then Send.
struct QuestionCard: View {
    let ask: Ask
    @ObservedObject var store: Store
    let more: Int
    var appName = "VS Code"
    let inVSCode: () -> Void
    @State private var picked: [Int: [String]] = [:]
    @State private var page = 0  // one question at a time; tabs + Back to move around

    var ready: Bool { ask.questions.allSatisfy { !(picked[$0.id] ?? []).isEmpty } }
    var q: Question { ask.questions[min(page, ask.questions.count - 1)] }
    var last: Bool { page >= ask.questions.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if ask.questions.count > 1 {  // tabs: lime = answered, outlined = this one
                HStack(spacing: 4) {
                    ForEach(ask.questions) { x in
                        let done = !(picked[x.id] ?? []).isEmpty
                        Button { page = x.id } label: {
                            Text(x.header.isEmpty ? "Q\(x.id + 1)" : x.header.uppercased())
                                .font(.system(size: 8.5, weight: .heavy)).lineLimit(1)
                                .foregroundColor(done ? .black : .white.opacity(x.id == page ? 1 : 0.55))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Capsule().fill(done ? lime : Color.white.opacity(x.id == page ? 0.18 : 0.07)))
                                .overlay(Capsule().stroke(x.id == page ? lime : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    Text("\(page + 1) of \(ask.questions.count)").font(.system(size: 9)).foregroundColor(.white.opacity(0.45))
                }
            } else if !q.header.isEmpty {
                Text(q.header.uppercased()).font(.system(size: 8.5, weight: .heavy)).foregroundColor(.black)
                    .padding(.horizontal, 5).padding(.vertical, 1.5).background(Capsule().fill(lime))
            }
            Text(q.text).font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
            if q.multi { Text("pick any, then Next").font(.system(size: 9)).foregroundColor(.white.opacity(0.45)) }
            ForEach(Array(q.options.enumerated()), id: \.offset) { _, o in option(q, o.label, o.desc) }
            HStack(spacing: 6) {
                if page > 0 { Pill(title: "‹ Back") { page -= 1 } }
                if last {
                    Pill(title: "Send", filled: ready) {
                        guard ready else {  // jump to the first unanswered question
                            if let x = ask.questions.first(where: { (picked[$0.id] ?? []).isEmpty }) { page = x.id }
                            return
                        }
                        var answers: [String: String] = [:]
                        for x in ask.questions { answers[x.text] = (picked[x.id] ?? []).joined(separator: ", ") }
                        store.answer(ask.id, answers: answers)
                    }
                    .opacity(ready ? 1 : 0.5)
                } else {
                    Pill(title: "Next ›", filled: !(picked[q.id] ?? []).isEmpty) { page += 1 }
                }
                Pill(title: "Type in \(appName)", action: inVSCode)
                if more > 0 { Text("+\(more) more").font(.system(size: 10)).foregroundColor(.white.opacity(0.5)) }
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
        .animation(.easeOut(duration: 0.15), value: page)
    }

    func option(_ q: Question, _ label: String, _ desc: String) -> some View {
        let on = (picked[q.id] ?? []).contains(label)
        return Button {
            var cur = picked[q.id] ?? []
            if q.multi { if on { cur.removeAll { $0 == label } } else { cur.append(label) } } else { cur = [label] }
            picked[q.id] = cur
            if !q.multi && !last {  // single choice: move on by itself after a beat
                let at = q.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if page == at { page += 1 } }
            }
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: on ? (q.multi ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multi ? "square" : "circle"))
                    .font(.system(size: 11)).foregroundColor(on ? lime : .white.opacity(0.4)).padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.system(size: 11, weight: .medium)).foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    if !desc.isEmpty {
                        Text(desc).font(.system(size: 9.5)).foregroundColor(.white.opacity(0.5)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? lime.opacity(0.12) : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? lime.opacity(0.7) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Permission card body: the title, then the whole command / diff, scrolling once it gets long.
struct AskBody: View {
    let ask: Ask
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(ask.text).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white.opacity(0.9)).lineLimit(2)
            if !ask.code.isEmpty {
                ScrollView(.vertical, showsIndicators: height >= 170) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(ask.code.enumerated()), id: \.offset) { _, l in codeLine(l) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: height)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7).background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
    }

    /// Wrapped lines at ~42 monospaced characters each; past 170 pt it scrolls.
    var height: CGFloat {
        let rows = ask.code.reduce(0) { $0 + max(1, Int(ceil(Double($1.text.count + 2) / 42))) }
        return min(170, CGFloat(rows) * 13.5 + 2)
    }

    func codeLine(_ l: CodeLine) -> some View {
        let color: Color = l.kind == .add ? rgb(0x8ee59b) : l.kind == .del ? rgb(0xff8a8a) : l.kind == .dim ? .white.opacity(0.6) : .white.opacity(0.9)
        let bg: Color = l.kind == .add ? rgb(0x2ea043).opacity(0.15) : l.kind == .del ? rgb(0xf85149).opacity(0.15) : .clear
        let mark = l.kind == .add ? "+ " : l.kind == .del ? "- " : ""
        return Text(mark + (l.text.isEmpty ? " " : l.text)).font(.system(size: 10.5, design: .monospaced)).foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).background(bg)
    }
}

struct StepBar: View {
    let step: Step
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("\(step.n)/\(step.total)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(lime)
                Text(step.label).font(.system(size: 10)).foregroundColor(.white.opacity(0.7)).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule().fill(lime).frame(width: max(4, g.size.width * step.fraction))
                }
            }
            .frame(height: 4)
            .animation(.easeOut(duration: 0.4), value: step.fraction)
        }
    }
}

/// Spinner / tick / cross in front of each action.
struct StateIcon: View {
    let state: ActState
    var body: some View {
        switch state {
        case .running:
            TimelineView(.animation) { tl in
                Circle().trim(from: 0, to: 0.7).stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    .rotationEffect(.degrees(tl.date.timeIntervalSinceReferenceDate * 360))
            }
            .frame(width: 12, height: 12)
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundColor(.white.opacity(0.35))
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundColor(rgb(0xff6b6b))
        }
    }
}

/// The big live view: blob + step + recent actions on the left, the picked action's code on the right.
struct Detail: View {
    let a: Agent
    @ObservedObject var store: Store

    var shown: Action? {
        if let id = store.pickedAction, let x = a.actions.first(where: { $0.id == id }) { return x }
        return a.actions.last
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            left.frame(width: 178, alignment: .leading)
            CodePane(action: shown)
        }
        .padding(10)
        .frame(width: 660, height: 360)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.04)))
    }

    var left: some View {
        VStack(alignment: .leading, spacing: 6) {
            Blob(mood: a.mood, color: a.color, seed: a.seed, size: 76).padding(.leading, -4)
            Text(a.name).font(.system(size: 14, weight: .bold)).foregroundColor(.white).lineLimit(2)
            Text(a.detail).font(.system(size: 11)).foregroundColor(.white.opacity(0.55)).lineLimit(2)
            if let s = a.step { StepBar(step: s, color: a.color) }
            if let ask = a.asks.first, !ask.questions.isEmpty {
                Pill(title: "Answer question", filled: true) { store.openId = nil }
            } else if let ask = a.asks.first {
                Text(ask.text).font(.system(size: 9.5, design: .monospaced)).foregroundColor(.white.opacity(0.85)).lineLimit(3)
                HStack(spacing: 4) {
                    Pill(title: "Allow", filled: true) { store.answer(ask.id, "allow") }
                    Pill(title: "Deny") { store.answer(ask.id, "deny") }
                }
                ForEach(Array(ask.suggestions.enumerated()), id: \.offset) { _, s in
                    Pill(title: suggestionLabel(s, cwd: a.cwd)) { store.answer(ask.id, "allow", always: s) }
                }
            }
            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 2)
            ForEach(a.actions.suffix(6).reversed()) { act in
                Button { store.pickedAction = act.id } label: {
                    HStack(spacing: 7) {
                        StateIcon(state: act.state)
                        Image(systemName: icon(act.tool)).font(.system(size: 10)).foregroundColor(.white.opacity(0.5)).frame(width: 12)
                        Text(act.title).font(.system(size: 11.5, weight: act.id == shown?.id ? .semibold : .regular))
                            .foregroundColor(.white.opacity(act.id == shown?.id ? 1 : act.state == .running ? 0.9 : 0.5)).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

struct CodePane: View {
    let action: Action?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let a = action {
                    HStack(spacing: 5) {
                        Image(systemName: icon(a.tool)).font(.system(size: 10)).foregroundColor(lime)
                        Text(a.tool == "Bash" ? "Terminal" : a.title).font(.system(size: 11.5, design: .monospaced)).foregroundColor(.white.opacity(0.9)).lineLimit(1)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
                    Spacer()
                    Text(a.path).font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.35)).lineLimit(1).truncationMode(.head)
                } else {
                    Text("Waiting for the first action…").font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                    Spacer()
                }
            }
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView([.vertical]) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(content(action).enumerated()), id: \.offset) { i, line in
                            row(i, line)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: action?.result.count ?? 0) { _ in
                    if action?.tool == "Bash" { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.45)))
    }

    /// What to show: the call (diff / command) then the result.
    func content(_ a: Action?) -> [CodeLine] {
        guard let a else { return [] }
        var out = a.lead
        let result = a.result.replacingOccurrences(of: "→", with: "  ")
        switch a.tool {
        case "Edit", "MultiEdit", "Write":
            if a.state == .failed { out += lines(result, .del, max: 10) }
        case "Bash":
            let all = result.split(separator: "\n", omittingEmptySubsequences: false)
            out += all.suffix(80).map { CodeLine(text: String($0), kind: a.state == .failed ? .del : .plain) }
            if a.state == .running { out.append(CodeLine(text: "…", kind: .dim)) }
        default:
            out += lines(result, .plain, max: 120)
        }
        return out
    }

    func row(_ i: Int, _ line: CodeLine) -> some View {
        let color: Color = {
            switch line.kind {
            case .add: return rgb(0x8ee59b)
            case .del: return rgb(0xff8a8a)
            case .cmd: return lime
            case .dim: return .white.opacity(0.45)
            case .plain: return .white.opacity(0.85)
            }
        }()
        let bg: Color = line.kind == .add ? rgb(0x2ea043).opacity(0.15) : line.kind == .del ? rgb(0xf85149).opacity(0.15) : .clear
        let mark = line.kind == .add ? "+ " : line.kind == .del ? "- " : ""
        return Text(mark + (line.text.isEmpty ? " " : clip(line.text, line.kind == .cmd ? 600 : 220)))
            .font(.system(size: 11, design: .monospaced)).foregroundColor(color)
            .lineLimit(line.kind == .cmd ? 6 : 1).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).background(bg)
    }
}

struct IconButton: View {
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.6))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
    }
}

struct SizeKey: PreferenceKey {
    static var defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct RowsKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct Root: View {
    @State private var rowsHeight: CGFloat = 0
    @ObservedObject var store: Store
    let onSize: (CGSize) -> Void

    var body: some View {
        Group {
            if store.collapsed { collapsed } else { expanded }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.05).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
        .fixedSize()
        .background(GeometryReader { g in Color.clear.preference(key: SizeKey.self, value: g.size) })
        .onPreferenceChange(SizeKey.self) { onSize($0) }
    }

    var header: some View {
        HStack(spacing: 6) {
            if open != nil {
                IconButton(symbol: "chevron.left") { store.openId = nil }.help("Back to all agents")
                ForEach(store.shown) { a in  // switch agents without going back
                    Blob(mood: a.mood, color: a.color, seed: a.seed, size: 24)
                        .opacity(a.id == store.openId ? 1 : 0.55)
                        .onTapGesture { store.pickedAction = nil; store.openId = a.id }
                }
            } else {
                Circle().fill(lime).frame(width: 6, height: 6)
                Text("Agent Huddle").font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.85))
                    .lineLimit(1).fixedSize()
                if !store.shown.isEmpty {
                    Text("\(store.shown.count)").font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.45))
                        .fixedSize()
                }
                if store.accountChoices.count > 1 || store.accountFilter != nil {
                    AccountPicker(store: store).layoutPriority(1)  // room for "Sparklink" before the spacer shrinks it
                }
            }
            Spacer()
            if let a = open { IconButton(symbol: "arrow.up.forward.app") { store.focus(a) }.help("Jump to this agent in \(a.appName)") }
            IconButton(symbol: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") { store.muted.toggle() }
            IconButton(symbol: "chevron.up") { store.collapsed = true }
            IconButton(symbol: "xmark") { (NSApp.delegate as? AppDelegate)?.hidePanel() }.help("Close (the menu bar icon opens it again)")
        }
        .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 6)
    }

    var open: Agent? { store.openId.flatMap { id in store.agents.first { $0.id == id } } }

    @ViewBuilder var expanded: some View {
        if let a = open {
            VStack(spacing: 6) {
                header
                Detail(a: a, store: store)
            }
            .padding(.horizontal, 6).padding(.bottom, 8)
        } else {
            list
        }
    }

    var list: some View {
        VStack(spacing: 6) {
            header
            if store.shown.isEmpty {
                HStack(spacing: 8) {
                    Blob(mood: .idle, color: Color(white: 0.5), seed: 0)
                    Text("No agents running").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    Spacer()
                }
                .padding(.horizontal, 8)
            }
            // Rows scroll once they'd run past ~85% of the screen; the panel stays content-sized below that.
            ScrollView(.vertical, showsIndicators: rowsHeight > maxRows) {
                VStack(spacing: 6) {
                    ForEach(store.shown) { a in
                        Row(a: a, store: store)
                            // drag a row onto another to put it there (saved)
                            .onDrag {
                                store.dragging = store.key(a)
                                return NSItemProvider(object: store.key(a) as NSString)
                            }
                            .onDrop(of: [.text], delegate: RowDrop(target: store.key(a), store: store))
                    }
                    if store.hiddenCount > 0 {
                        Button { store.showHidden.toggle() } label: {
                            Text(store.showHidden ? "Hide the \(store.hiddenCount) hidden again"
                                                  : "\(store.hiddenCount) hidden · Show")
                                .font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.45))
                                .frame(maxWidth: .infinity).padding(.vertical, 3)
                        }
                        .buttonStyle(.plain).help("Sessions you hid (right-click a row to hide or show it again)")
                    }
                }
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { rowsHeight = g.size.height }
                            .onChange(of: g.size.height) { rowsHeight = $0 }
                    })
            }
            .frame(height: min(max(rowsHeight, 1), maxRows))
        }
        .padding(.horizontal, 6).padding(.bottom, 8)
        .frame(width: 300)
    }

    var maxRows: CGFloat { ((NSScreen.main?.visibleFrame.height ?? 900) * 0.85) - 60 }

    var collapsed: some View {
        HStack(spacing: 2) {
            if store.shown.isEmpty {
                Blob(mood: .idle, color: Color(white: 0.5), seed: 0, size: 30)
            }
            ForEach(store.shown) { a in
                Blob(mood: a.mood, color: a.color, seed: a.seed, size: 30)
                    .onTapGesture { store.pickedAction = nil; store.openId = a.id; store.collapsed = false }
            }
            if store.needsYouCount > 0 {
                Text("\(store.needsYouCount)").font(.system(size: 10, weight: .heavy)).foregroundColor(.black)
                    .frame(width: 16, height: 16).background(Circle().fill(lime))
            }
            IconButton(symbol: "chevron.down") { store.collapsed = false }
        }
        .padding(.leading, 8).padding(.trailing, 6).padding(.vertical, 4)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = Store()
    var panel: NSPanel!
    var server: Server!
    var timer: Timer?
    var tailTimer: Timer?
    var subTimer: Timer?
    var signals: [DispatchSourceSignal] = []
    var statusItem: NSStatusItem!
    var clickOutside: Any?
    var storeWatch: AnyObject?

    func applicationDidFinishLaunching(_ note: Notification) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: Root(store: store) { [weak self] size in self?.fit(size) })

        // Menu bar icon: left click opens the window below it, right click offers Quit.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = botIcon()
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Agent Huddle"
        }
        // The number of sessions waiting for you, next to the icon.
        storeWatch = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateBadge() }
        } as AnyObject
        updateBadge()
        store.onRequest = { [weak self] in
            // open on the full list, where the card is (not the one-row view or another agent's live view)
            self?.store.collapsed = false
            self?.store.openId = nil
            self?.showPanel()
        }
        if testMode { showPanel() }  // the stress test snapshots the window

        server = Server(store: store)
        do { try server.start() } catch { NSLog("agent-huddle: server failed: \(error)"); NSApp.terminate(nil) }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.store.tidy() }
        store.syncDesktop()  // list the desktop app's open sessions right away
        tailTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.store.pollTranscripts() }
        subTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.store.pollSubagents() }

        for sig in [SIGTERM, SIGINT] {  // launchd stops us with SIGTERM: clean up server.json first
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            signals.append(s)
        }
        // `kill -USR1 <pid>` saves the panel to ~/.agent-huddle/snapshot.png (for checking the look).
        signal(SIGUSR1, SIG_IGN)
        let snap = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        snap.setEventHandler { [weak self] in self?.snapshot() }
        snap.resume()
        signals.append(snap)
        // `kill -USR2 <pid>` opens the live view of the busiest agent (or closes it), for checking without a click.
        signal(SIGUSR2, SIG_IGN)
        let peek = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        peek.setEventHandler { [weak self] in
            guard let s = self?.store else { return }
            s.collapsed = false
            s.openId = s.openId == nil ? s.agents.max(by: { $0.actions.count < $1.actions.count })?.id : nil
        }
        peek.resume()
        signals.append(peek)
    }

    private func snapshot() {
        // Always at 2x, whatever screen the window is on, so screenshots stay sharp.
        guard let view = panel.contentView,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                         pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0) else { return }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: stateDir.appendingPathComponent("snapshot.png"))
    }

    func applicationWillTerminate(_ note: Notification) {
        for c in store.held.values { Server.reply(c, "{\"retry\":true}") }  // hook re-asks the next widget (VS Code still shows it)
        try? FileManager.default.removeItem(at: serverFile)
    }

    // MARK: Menu bar

    /// A small bot face (rounded body, two eyes) as a template image, so macOS tints it for light/dark menu bars.
    private func botIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 2.5, width: 15, height: 13), xRadius: 5.5, yRadius: 5.5)
            NSColor.black.setFill()
            body.fill()
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(roundedRect: NSRect(x: 5, y: 6.5, width: 2.4, height: 5), xRadius: 1.2, yRadius: 1.2).fill()
            NSBezierPath(roundedRect: NSRect(x: 10.6, y: 6.5, width: 2.4, height: 5), xRadius: 1.2, yRadius: 1.2).fill()
            return true
        }
        img.isTemplate = true
        return img
    }

    private func updateBadge() {
        let n = store.needsYouCount
        statusItem?.button?.title = n > 0 ? " \(n)" : ""
        statusItem?.button?.toolTip = n > 0 ? "Agent Huddle · \(n) waiting for you" : "Agent Huddle"
    }

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Quit Agent Huddle", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil  // so the next left click toggles the window again
            return
        }
        panel.isVisible ? hidePanel() : showPanel()
    }

    func showPanel() {
        place(size: panel.frame.size)
        panel.orderFrontRegardless()
        statusItem?.button?.highlight(true)
        // Close when you click anywhere outside it (clicks in other apps only; our own clicks are handled above).
        if clickOutside == nil {
            clickOutside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.hidePanel()
            }
        }
    }

    func hidePanel() {
        panel.orderOut(nil)
        statusItem?.button?.highlight(false)
        if let m = clickOutside { NSEvent.removeMonitor(m); clickOutside = nil }
    }

    /// Put the window just below the menu bar icon, centered on it, kept on screen.
    private func place(size: CGSize) {
        var f = NSRect(origin: panel.frame.origin, size: size)
        if let button = statusItem?.button, let win = button.window {
            let icon = win.convertToScreen(button.convert(button.bounds, to: nil))
            let screen = (win.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            f.origin.x = min(max(icon.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
            f.origin.y = icon.minY - 4 - size.height
        }
        panel.setFrame(f, display: true)
        panel.invalidateShadow()
    }

    /// Resize to the content, staying anchored under the menu bar icon.
    func fit(_ size: CGSize) {
        guard size.width > 0, size.height > 0, panel != nil else { return }
        place(size: size)
    }

    func windowDidChangeOcclusionState(_ note: Notification) {
        visibility.on = panel.occlusionState.contains(.visible)
    }
}

// One widget at a time.
if let data = try? Data(contentsOf: serverFile),
   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let pid = json["pid"] as? Int, pid != Int(getpid()), kill(pid_t(pid), 0) == 0 {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
