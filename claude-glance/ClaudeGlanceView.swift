import ScreenSaver
import AppKit

// MARK: - Data

struct Period: Decodable { let cost: Double; let tokens: Int; let output: Int; let sessions: Int; let activeMinutes: Int }
struct Top: Decodable { let name: String; let share: Int }
struct Stats: Decodable {
    let updated: String
    let today: Period, week: Period, month: Period
    let last30: [Double]
    let streak: Int
    let topModel: Top, topProject: Top
    let peakHour: Int?
    let live: [Live]?
    let lastActivity: Activity?
}
struct Live: Decodable {
    let project: String; let title: String; let model: String?
    let status: String; let action: String?
    let since: String; let last: String
    let turnCost: Double; let sessionCost: Double; let agents: Int?
    let workspace: String?   // worktree the session runs in; nil in the main checkout or from older collectors
}
struct Activity: Decodable { let at: String; let project: String }

private func loadStats() -> Stats? {
    // The screensaver host is sandboxed; NSHomeDirectory() points into its container, so use the real home.
    guard let pw = getpwuid(getuid()), let home = String(validatingUTF8: pw.pointee.pw_dir) else { return nil }
    let url = ProcessInfo.processInfo.environment["GLANCE_STATS"].map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: home).appendingPathComponent(".claude-glance/stats.json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Stats.self, from: data)
}

// MARK: - Formatting

private func money(_ v: Double) -> String { v >= 1000 ? String(format: "$%.1fk", v / 1000) : String(format: "$%.2f", v) }
private func compact(_ v: Double) -> String {
    switch v {
    case 1e9...: return String(format: "%.1fB", v / 1e9)
    case 1e6...: return String(format: "%.1fM", v / 1e6)
    case 1e3...: return String(format: "%.0fk", v / 1e3)
    default: return String(format: "%.0f", v)
    }
}
private func duration(_ m: Int) -> String { m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m" }
private let isoF: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
private func since(_ iso: String) -> TimeInterval? { isoF.date(from: iso).map { Date().timeIntervalSince($0) } }
private func elapsed(_ sec: TimeInterval) -> String {
    let m = Int(sec / 60)
    return m < 1 ? "\(Int(sec))s" : m < 60 ? "\(m)m" : m < 1440 ? "\(m / 60)h \(m % 60)m" : "\(m / 1440)d \(m % 1440 / 60)h"
}
private func ago(_ iso: String) -> String {
    guard let sec = since(iso) else { return "" }
    return sec < 60 ? "just now" : "\(elapsed(sec)) ago"
}

// MARK: - Animation helpers

private func clamp(_ x: CGFloat) -> CGFloat { max(0, min(1, x)) }
private func easeOut(_ x: CGFloat) -> CGFloat { let t = clamp(x); return 1 - pow(1 - t, 3) }
/// Progress of an element that starts `delay` seconds into the cycle and lasts `dur`.
private func stage(_ t: CGFloat, _ delay: CGFloat, _ dur: CGFloat = 0.9) -> CGFloat { easeOut((t - delay) / dur) }

private let blue = NSColor(srgbRed: 0.45, green: 0.72, blue: 1.0, alpha: 1)
private let pink = NSColor(srgbRed: 0.93, green: 0.55, blue: 0.95, alpha: 1)
private let white = NSColor(white: 0.96, alpha: 1)
private let dim = NSColor(white: 0.55, alpha: 1)
private let faint = NSColor(white: 0.32, alpha: 1)
private let green = NSColor(srgbRed: 0.42, green: 0.86, blue: 0.55, alpha: 1)
private let amber = NSColor(srgbRed: 0.98, green: 0.76, blue: 0.36, alpha: 1)

// MARK: - View

@objc(ClaudeGlanceView)
final class ClaudeGlanceView: ScreenSaverView {
    private var stats: Stats?
    private var start = Date()
    private var lastLoad = Date()
    private var crewK: CGFloat = 1
    private var shown: [String: Double] = [:]     // eased money values, so live costs roll up smoothly

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = 1.0 / 30.0
        stats = loadStats()
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func startAnimation() { super.startAnimation(); restart() }
    override func animateOneFrame() { needsDisplay = true }
    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }

    private func restart() {
        start = Date(); lastLoad = start
        stats = loadStats() ?? stats
        crewK = (stats?.live ?? []).isEmpty ? 1 : 0.55
    }

    override func draw(_ rect: NSRect) {
        NSColor.black.setFill(); bounds.fill()
        let t = CGFloat(Date().timeIntervalSince(start))
        if Date().timeIntervalSince(lastLoad) > 3 {        // refresh numbers in place, no restart
            lastLoad = Date(); stats = loadStats() ?? stats
        }
        let out: CGFloat = 1                               // intro plays once, then the scene stays up
        let s = bounds.width / 1512                        // scale: 1512pt = 14" MacBook Pro
        let w = 860 * s
        // Very slow wander so nothing sits on the same pixels (burn-in), without ever fading out.
        let x0 = bounds.width * (0.5 + 0.05 * sin(t * .pi * 2 / 610)) - w / 2
        let wy = (10 * sin(t * .pi * 2 / 830 + 1) + 4 * sin(t / 60 * .pi * 2)) * s
        let ground = bounds.height * 0.06 + (8 + 8 * sin(t * .pi * 2 / 730)) * s

        // Smaller Clawds while agents are running, so the live list gets the room.
        let busy = !(stats?.live ?? []).isEmpty
        crewK += ((busy ? 0.55 : 1) - crewK) * 0.05
        let playTop = ground + 215 * s * crewK            // highest a jumping Clawd reaches

        guard let st = stats else {
            text("Run collect.mjs to create ~/.claude-glance/stats.json", at: CGPoint(x: x0, y: bounds.height / 2),
                 size: 18 * s, color: dim, alpha: out)
            return
        }

        NSGraphicsContext.current?.saveGraphicsState()
        defer { NSGraphicsContext.current?.restoreGraphicsState() }
        var y = bounds.height - 70 * s + wy  // draw top-down

        // Header: pulsing gradient dot · "Claude" · date and time
        let a0 = stage(t, 0.1) * out
        y -= 30 * s
        let pulse = 0.75 + 0.25 * sin(t * 2.2)
        dot(center: CGPoint(x: x0 + 7 * s, y: y + 11 * s), r: 6 * s * pulse, alpha: a0)
        let nameW = gradientText("Claude", at: CGPoint(x: x0 + 24 * s, y: y), size: 26 * s, weight: .semibold, alpha: a0)
        let df = DateFormatter(); df.dateFormat = "EEEE d MMM  ·  HH:mm"
        text(df.string(from: Date()), at: CGPoint(x: x0 + 36 * s + nameW, y: y + 3 * s), size: 20 * s, color: dim, alpha: a0)

        // Divider drawing in from the left; Clawd walks along it
        y -= 34 * s
        line(from: CGPoint(x: x0, y: y), length: w * stage(t, 0.4, 1.4), alpha: 0.5 * out)
        clawd(t: t, ground: y, left: x0 + w * 0.62, right: x0 + w, s: s, alpha: out)

        // Three columns: today / last 7 days / last 30 days (rolling, so they never reset to zero)
        y -= 118 * s
        let cols: [(String, Period)] = [("today", st.today), ("last 7 days", st.week), ("last 30 days", st.month)]
        let colW = w / 3
        for (i, (label, p)) in cols.enumerated() {
            let a = stage(t, 0.7 + CGFloat(i) * 0.18)
            let x = x0 + CGFloat(i) * colW
            let lift = (1 - a) * 14 * s
            let count = stage(t, 0.7 + CGFloat(i) * 0.18, 1.8)   // numbers count up
            text(label, at: CGPoint(x: x, y: y + 82 * s - lift), size: 19 * s, color: dim, alpha: a * out)
            text(money(eased(label, p.cost) * Double(count)), at: CGPoint(x: x, y: y + 30 * s - lift), size: 46 * s, weight: .semibold,
                 color: white, alpha: a * out, mono: true)
            text("\(compact(Double(p.tokens) * Double(count))) tokens", at: CGPoint(x: x, y: y + 2 * s - lift),
                 size: 18 * s, color: dim, alpha: a * out, mono: true)
            text("\(p.sessions) sessions · \(duration(p.activeMinutes))", at: CGPoint(x: x, y: y - 22 * s - lift),
                 size: 18 * s, color: faint, alpha: a * out, mono: true)
            if i > 0 {
                NSColor(white: 1, alpha: 0.10 * a * out).setFill()
                NSRect(x: x - 22 * s, y: y - 22 * s, width: max(1, s), height: 128 * s).fill()
            }
        }

        // Motto
        y -= 72 * s
        let am = stage(t, 2.2, 1.6)
        text("What did we do tonight to get 1% closer?", at: CGPoint(x: x0, y: y + (1 - am) * 10 * s),
             size: 24 * s, weight: .light, color: white, alpha: 0.8 * am, italic: true)

        // Live agents
        y -= 58 * s
        liveAgents(st, top: y, bottom: playTop, x0: x0, w: w, s: s, t: t)

        // Playground: a few more Clawds run around and leapfrog each other
        playground(t: t, ground: ground, left: bounds.width * 0.07, right: bounds.width * 0.93, s: s, alpha: out)
    }

    private func eased(_ key: String, _ target: Double) -> Double {
        let v = shown[key].map { $0 + (target - $0) * 0.08 } ?? target
        shown[key] = abs(v - target) < 0.005 ? target : v
        return shown[key]!
    }

    // MARK: Live agents

    /// Running sessions grouped by project: one row per project.
    private struct ProjectRow {
        var name: String; var sessions: [Live] = []
        var turn: Double { sessions.reduce(0) { $0 + $1.turnCost } }
        var total: Double { sessions.reduce(0) { $0 + $1.sessionCost } }
        var agents: Int { sessions.reduce(0) { $0 + ($1.agents ?? 0) } }
        func count(_ status: String) -> Int { sessions.filter { $0.status == status }.count }
        var status: String { count("needs-you") > 0 ? "needs-you" : count("working") > 0 ? "working" : "waiting" }
    }

    private func liveAgents(_ st: Stats, top: CGFloat, bottom: CGFloat, x0: CGFloat, w: CGFloat, s: CGFloat, t: CGFloat) {
        let a = stage(t, 2.6, 1.2)
        guard a > 0.001 else { return }
        let live = st.live ?? []
        var y = top
        let pulse = 0.55 + 0.45 * sin(t * 3)

        if live.isEmpty {
            NSColor(white: 0.4, alpha: a).setFill()
            NSBezierPath(ovalIn: NSRect(x: x0 + 1 * s, y: y + 6 * s, width: 8 * s, height: 8 * s)).fill()
            var msg = "No agents running"
            if let la = st.lastActivity { msg += "  ·  last active \(ago(la.at)) in \(la.project)" }
            text(msg, at: CGPoint(x: x0 + 18 * s, y: y), size: 17 * s, color: dim, alpha: a)
            return
        }

        // Group by project, keeping the collector's order (needs-you first, then most recent).
        var rows: [ProjectRow] = []
        for l in live {
            if let i = rows.firstIndex(where: { $0.name == l.project }) { rows[i].sessions.append(l) }
            else { rows.append(ProjectRow(name: l.project, sessions: [l])) }
        }
        let rank = ["needs-you": 0, "working": 1, "waiting": 2]
        rows = rows.enumerated().sorted { (rank[$0.element.status]!, $0.offset) < (rank[$1.element.status]!, $1.offset) }.map(\.element)

        // Section label
        let blocked = live.filter { $0.status == "needs-you" }.count
        let headColor = blocked > 0 ? pink : green
        headColor.withAlphaComponent(a * (0.35 + 0.65 * pulse)).setFill()
        NSBezierPath(ovalIn: NSRect(x: x0 + 1 * s, y: y + 6 * s, width: 8 * s, height: 8 * s)).fill()
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var head = "\(plural(rows.count, "project"))  ·  \(plural(live.count, "session")) running"
        if blocked > 0 { head += "  ·  \(blocked) waiting for you" }
        text(head.uppercased(), at: CGPoint(x: x0 + 18 * s, y: y), size: 15 * s, weight: .semibold, color: headColor, alpha: a, kern: 1.5 * s)
        let costLabel = "\(money(eased("live", live.reduce(0) { $0 + $1.turnCost }))) this turn"
        let cw = measure(costLabel, size: 15 * s, mono: true)
        text(costLabel, at: CGPoint(x: x0 + w - cw, y: y), size: 15 * s, color: dim, alpha: a, mono: true)
        y -= 14 * s

        // Rows
        let rowH = 64 * s
        let fit = max(1, Int((y - bottom) / rowH))
        let shownRows = rows.count > fit ? fit - 1 : rows.count
        for (i, r) in rows.prefix(max(0, shownRows)).enumerated() {
            let ra = stage(t, 2.8 + CGFloat(i) * 0.15) * a
            y -= rowH
            let color = r.status == "needs-you" ? pink : r.status == "waiting" ? amber : green
            NSColor(white: 1, alpha: 0.06 * ra).setFill()
            NSRect(x: x0, y: y + rowH - 6 * s, width: w, height: max(1, s)).fill()

            // line 1: project · N sessions · titles ............ $turn
            let costStr = money(eased("turn:\(r.name)", r.turn))
            let costW = measure(costStr, size: 26 * s, weight: .semibold, mono: true)
            text(costStr, at: CGPoint(x: x0 + w - costW, y: y + 26 * s), size: 26 * s, weight: .semibold, color: white, alpha: ra, mono: true)
            var x = x0
            x += text(r.name, at: CGPoint(x: x, y: y + 30 * s), size: 20 * s, weight: .semibold, color: white, alpha: ra)
            x += text("  ·  " + plural(r.sessions.count, "session"), at: CGPoint(x: x, y: y + 31 * s), size: 18 * s,
                      weight: .medium, color: white, alpha: 0.85 * ra)
            text("  ·  " + r.sessions.map { l in l.workspace.map { "\($0): \(l.title)" } ?? l.title }.joined(separator: "  /  "), at: CGPoint(x: x, y: y + 31 * s), size: 18 * s,
                 color: dim, alpha: ra, maxWidth: x0 + w - costW - 24 * s - x)

            // line 2: ● 2 working · 1 needs you · elapsed · subagents · latest action ..... sessions $
            let ss = "sessions \(money(r.total))"
            let ssW = measure(ss, size: 14 * s, mono: true)
            text(ss, at: CGPoint(x: x0 + w - ssW, y: y + 6 * s), size: 14 * s, color: faint, alpha: ra, mono: true)
            let dotA = r.status == "working" ? 0.35 + 0.65 * pulse : 1
            color.withAlphaComponent(ra * dotA).setFill()
            NSBezierPath(ovalIn: NSRect(x: x0 + 1 * s, y: y + 10 * s, width: 7 * s, height: 7 * s)).fill()
            x = x0 + 14 * s
            var first = true
            for (st, label, c) in [("needs-you", "needs you", pink), ("working", "working", green), ("waiting", "waiting", amber)] {
                let n = r.count(st)
                guard n > 0 else { continue }
                if !first { x += text("  ·  ", at: CGPoint(x: x, y: y + 5 * s), size: 15 * s, color: dim, alpha: ra) }
                x += text(r.sessions.count > 1 ? "\(n) \(label)" : label, at: CGPoint(x: x, y: y + 5 * s),
                          size: 15 * s, weight: .medium, color: c, alpha: ra)
                first = false
            }
            var parts: [String] = []
            if let sec = r.sessions.compactMap({ since($0.since) }).max() { parts.append(elapsed(sec)) }
            if r.agents > 0 { parts.append(plural(r.agents, "subagent")) }
            if let act = r.sessions.first?.action, !act.isEmpty { parts.append(act) }
            text("  ·  " + parts.joined(separator: "  ·  "), at: CGPoint(x: x, y: y + 5 * s), size: 15 * s, color: dim, alpha: ra,
                 maxWidth: x0 + w - ssW - 20 * s - x)
        }
        if rows.count > shownRows {
            y -= 30 * s
            let rest = rows.dropFirst(shownRows)
            text("+ \(plural(rest.count, "more project"))  ·  " + rest.map { "\($0.name) (\($0.sessions.count))" }.joined(separator: ", "),
                 at: CGPoint(x: x0 + 14 * s, y: y), size: 15 * s, color: dim, alpha: a, maxWidth: w - 14 * s)
        }
    }

    // MARK: Clawd

    private struct Look {
        var color: NSColor; var scale: CGFloat
        var look = 0; var blink = false; var stride = -1; var armsUp = false   // stride: -1 standing, 0/1 leg frame
    }

    /// Pixel Clawd from the Claude Code welcome logo (18 x 5 grid, row 0 = top), feet at `baseY`.
    private func sprite(x: CGFloat, baseY: CGFloat, ground: CGFloat, s: CGFloat, _ k: Look, alpha: CGFloat) {
        let px = 5 * s * k.scale, py = 9.5 * s * k.scale    // terminal block pixels are ~2x taller than wide
        let width = 18 * px
        // Soft shadow on the ground, smaller while airborne
        let air = baseY - ground
        let sw = width * (1 - min(0.5, air / (80 * s)))
        NSColor(white: 1, alpha: 0.06 * alpha).setFill()
        NSBezierPath(ovalIn: NSRect(x: x + (width - sw) / 2, y: ground - 2 * s, width: sw, height: 4 * s)).fill()

        k.color.withAlphaComponent(alpha).setFill()
        let bob: CGFloat = k.stride == 1 ? py * 0.15 : 0
        func cell(_ c: CGFloat, _ r: CGFloat, h: CGFloat = 1) {
            NSRect(x: (x + c * px).rounded(), y: (baseY + (4 - r) * py + (1 - h) * py + (r < 4 ? bob : 0)).rounded(),
                   width: px.rounded(.up), height: (py * h).rounded(.up)).fill()
        }
        let eyes: Set<Int> = k.blink ? [] : [5 + k.look, 12 + k.look]
        for c in 3...14 { cell(CGFloat(c), 0) }                                  // head
        for c in 3...14 where !eyes.contains(c) { cell(CGFloat(c), 1) }          // eye row
        for c in 2...15 { cell(CGFloat(c), 2) }                                  // body
        for c in 3...14 { cell(CGFloat(c), 3) }
        if k.armsUp { cell(1, 1); cell(16, 1) } else { cell(1, 2); cell(16, 2) }
        for c: CGFloat in [4, 11] { cell(c, 4, h: k.stride == 0 ? 0.5 : 1) }   // legs take turns lifting
        for c: CGFloat in [6, 13] { cell(c, 4, h: k.stride == 1 ? 0.5 : 1) }
    }

    /// The header Clawd: drops onto the divider, wanders, blinks, hops now and then.
    private func clawd(t: CGFloat, ground: CGFloat, left: CGFloat, right: CGFloat, s: CGFloat, alpha: CGFloat) {
        let start: CGFloat = 0.9
        let span = right - left - 90 * s
        guard alpha > 0.001, span > 0, t >= start else { return }
        let phase = (t - start) * 0.32
        let x = left + span * (0.5 + 0.5 * sin(phase))
        let vel = cos(phase)
        let walking = abs(vel) > 0.25 && t > start + 0.6
        let fall = clamp((t - start) / 0.6)
        var lift = (1 - fall) * (1 - fall) * 60 * s
        var hopping = false
        let ht = fmod(t - 2.6, 12)                          // hop every 12 s, forever
        if t >= 2.6 && ht < 0.45 { lift += sin(ht / 0.45 * .pi) * 22 * s; hopping = true }
        let k = Look(color: terracotta, scale: 1, look: walking ? (vel > 0 ? 1 : -1) : 0,
                     blink: fmod(t + 0.7, 4.3) < 0.14, stride: walking ? Int(t * 6) % 2 : -1, armsUp: hopping)
        sprite(x: x, baseY: ground + max(1, s) + lift, ground: ground, s: s, k, alpha: alpha)
    }

    private let terracotta = NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
    // color, size, two wander speeds, phases
    private let crew: [(NSColor, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1), 1.90, 0.55, 0.23, 0.0),
        (NSColor(srgbRed: 0.96, green: 0.67, blue: 0.53, alpha: 1), 1.40, 0.83, 0.31, 2.1),
        (NSColor(srgbRed: 0.68, green: 0.34, blue: 0.25, alpha: 1), 1.64, 0.41, 0.67, 4.0),
        (NSColor(srgbRed: 0.93, green: 0.83, blue: 0.71, alpha: 1), 1.16, 0.97, 0.45, 5.3),
        (NSColor(srgbRed: 0.80, green: 0.55, blue: 0.48, alpha: 1), 1.32, 0.62, 0.38, 1.2),
    ]

    /// Clawds of different sizes and shades chase around one strip; when two meet, the smaller one leapfrogs.
    private func playground(t: CGFloat, ground: CGFloat, left: CGFloat, right: CGFloat, s: CGFloat, alpha: CGFloat) {
        guard alpha > 0.001 else { return }
        NSColor(white: 1, alpha: 0.07 * alpha * stage(t, 1.2, 1.2)).setFill()
        NSRect(x: left, y: ground, width: (right - left) * stage(t, 1.2, 1.2), height: max(1, s)).fill()

        struct Pose { var x, vel, scale, lift: CGFloat; var i: Int }
        var poses: [Pose] = crew.enumerated().map { i, c in
            let (_, baseScale, a, b, p) = c
            let scale = baseScale * crewK
            let width = 90 * s * scale, span = right - left - width
            let f = 0.6 * sin(a * t + p) + 0.4 * sin(b * t + p * 1.7)
            let df = 0.6 * a * cos(a * t + p) + 0.4 * b * cos(b * t + p * 1.7)
            return Pose(x: left + span * (0.5 + 0.5 * f), vel: df, scale: scale, lift: 0, i: i)
        }
        let jump = 110 * s * crewK
        for i in poses.indices {
            for j in poses.indices where j != i && (poses[i].scale, i) < (poses[j].scale, j) {   // smaller one jumps
                let wMax = 90 * s * max(poses[i].scale, poses[j].scale)
                let ci = poses[i].x + 45 * s * poses[i].scale, cj = poses[j].x + 45 * s * poses[j].scale
                let near = clamp(1 - abs(ci - cj) / wMax)
                poses[i].lift = max(poses[i].lift, jump * near * near * (3 - 2 * near))   // smoothstep arc
            }
            let hopEvery = 5 + CGFloat(i) * 1.7, ht = fmod(t + CGFloat(i), hopEvery)
            if ht < 0.4 { poses[i].lift = max(poses[i].lift, sin(ht / 0.4 * .pi) * 30 * s * crewK) }
        }
        for p in poses.sorted(by: { $0.lift < $1.lift }) {        // jumpers drawn on top
            let a = stage(t, 1.5 + CGFloat(p.i) * 0.25, 0.8) * alpha
            let moving = abs(p.vel) > 0.08
            let k = Look(color: crew[p.i].0, scale: p.scale, look: moving ? (p.vel > 0 ? 1 : -1) : 0,
                         blink: fmod(t + CGFloat(p.i) * 1.3, 3.7) < 0.13,
                         stride: moving && p.lift < 2 ? Int(t * (5 + 9 * min(1, abs(p.vel)))) % 2 : -1,
                         armsUp: p.lift > jump * 0.35)
            sprite(x: p.x, baseY: ground + max(1, s) + p.lift, ground: ground, s: s, k, alpha: a)
        }
    }

    // MARK: Drawing primitives

    @discardableResult
    private func text(_ str: String, at p: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor, alpha: CGFloat, mono: Bool = false, italic: Bool = false,
                      kern: CGFloat? = nil, maxWidth: CGFloat? = nil) -> CGFloat {
        guard alpha > 0.001 else { return 0 }
        var font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        if italic { font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font }
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let s = NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: color.withAlphaComponent(alpha),
                                                            .kern: kern ?? (weight == .semibold ? -0.5 : 0), .paragraphStyle: para])
        let sz = s.size()
        if let mw = maxWidth, sz.width > mw {
            guard mw > 10 else { return 0 }
            s.draw(with: NSRect(x: p.x, y: p.y, width: mw, height: sz.height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            return mw
        }
        s.draw(at: p)
        return sz.width
    }

    private func measure(_ str: String, size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> CGFloat {
        let font = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        return NSAttributedString(string: str, attributes: [.font: font, .kern: weight == .semibold ? -0.5 : 0]).size().width
    }

    private func gradientText(_ str: String, at p: CGPoint, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let attr = NSAttributedString(string: str, attributes: [.font: font, .foregroundColor: NSColor.white])
        let sz = attr.size()
        guard alpha > 0.001, sz.width > 0, let ctx = NSGraphicsContext.current?.cgContext else { return sz.width }
        let img = NSImage(size: sz, flipped: false) { _ in attr.draw(at: .zero); return true }
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return sz.width }
        let r = CGRect(origin: p, size: sz)
        ctx.saveGState()
        ctx.clip(to: r, mask: cg)
        NSGradient(starting: blue.withAlphaComponent(alpha), ending: pink.withAlphaComponent(alpha))?.draw(in: r, angle: 0)
        ctx.restoreGState()
        return sz.width
    }

    private func dot(center c: CGPoint, r: CGFloat, alpha: CGFloat) {
        let glow = NSBezierPath(ovalIn: NSRect(x: c.x - r * 2, y: c.y - r * 2, width: r * 4, height: r * 4))
        NSGradient(colors: [pink.withAlphaComponent(0.35 * alpha), pink.withAlphaComponent(0)])?.draw(in: glow, relativeCenterPosition: .zero)
        let core = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        NSGradient(starting: blue.withAlphaComponent(alpha), ending: pink.withAlphaComponent(alpha))?.draw(in: core, angle: 45)
    }

    private func line(from p: CGPoint, length: CGFloat, alpha: CGFloat) {
        NSColor(white: 1, alpha: 0.18 * alpha).setFill()
        NSRect(x: p.x, y: p.y, width: length, height: max(1, bounds.width / 1512)).fill()
    }
}
