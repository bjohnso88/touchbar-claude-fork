import AppKit
import Foundation

/// Account-wide plan usage, read from Claude Code's own `/usage` command.
///
/// No drawing here: the renderers read `ClaudeUsage.usable` / `.isUnavailable` and format it
/// themselves. We never read credentials and never call Anthropic directly: `claude -p "/usage"`
/// prints what the account already knows, and these runs carry `disableAllHooks` plus
/// `--no-session-persistence` so they leave no session and never trip this app's own hooks.
enum ClaudeUsage {
    struct Snapshot {
        var fiveHour: Double?, fiveReset: Double?
        var week: Double?, weekReset: Double?
        var at = Date()

        /// The same snapshot with any window whose reset time has passed removed, so a stale
        /// percentage is never shown as current. Nil when nothing is left.
        func current(now: Date = Date()) -> Snapshot? {
            var s = self
            if let r = s.fiveReset, r <= now.timeIntervalSince1970 { s.fiveHour = nil; s.fiveReset = nil }
            if let r = s.weekReset, r <= now.timeIntervalSince1970 { s.week = nil; s.weekReset = nil }
            return s.fiveHour == nil && s.week == nil ? nil : s
        }
    }

    private(set) static var snapshot: Snapshot?
    private static var lastRunFailed = false
    /// True once a run has failed or reported no plan usage (a cost-only run: no subscription
    /// login) and nothing current is left to show. Until the first run finishes this stays false
    /// and the bar behaves exactly as it did before.
    static var isUnavailable: Bool { lastRunFailed && usable == nil }

    static var usable: Snapshot? { snapshot?.current() }

    // MARK: Running the CLI

    private static let every: TimeInterval = 15 * 60
    private static let maxBackoff: TimeInterval = 60 * 60
    private static let timeout: TimeInterval = 60
    private static var nextRun = Date.distantPast
    private static var backoff: TimeInterval = every
    private static var running = false

    /// A start-at-login app gets a minimal PATH, so the binary is found by path, never by name:
    /// `claude` on this user's shell is a function that wraps it.
    private static let binary: String? = {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                "\(home)/.claude/local/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Its own empty folder, so a run never picks up a project's files or settings.
    private static let workdir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/claudebar/usage-cwd")

    static func start() {
        if Demo.active {   // the same made-up numbers as the demo's details, and no CLI run:
            let now = Date().timeIntervalSince1970   // "nothing is read from ~/.claude" stays true
            snapshot = Snapshot(fiveHour: 23, fiveReset: now + 2 * 3600 + 14 * 60,
                                week: 41, weekReset: now + 3 * 86400 + 5 * 3600)
            return
        }
        guard binary != nil else { lastRunFailed = true; return }   // no CLI on this Mac
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in tick() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            nextRun = .distantPast       // numbers slept with the Mac: refresh on wake
            tick()
        }
        tick()
    }

    private static func tick() {
        guard !running, Date() >= nextRun, let bin = binary else { return }
        running = true
        DispatchQueue.global(qos: .utility).async {
            let out = capture(bin)
            DispatchQueue.main.async { apply(out) }
        }
    }

    private static func apply(_ out: String?) {
        running = false
        if let out, let s = parse(out) {
            snapshot = s
            lastRunFailed = false
            backoff = every
        } else {
            // Keep the last good numbers: they may still be inside their window, and they carry
            // their age. Ask less often while it keeps failing.
            lastRunFailed = true
            backoff = min(maxBackoff, backoff * 2)
        }
        nextRun = Date().addingTimeInterval(lastRunFailed ? backoff : every)
    }

    private static func capture(_ bin: String) -> String? {
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                       "--settings", #"{"disableAllHooks":true}"#]
        p.currentDirectoryURL = workdir
        // The login session's environment is what makes the subscription visible; only the config
        // dir is forced, so a shell that points `claude` elsewhere can't change what we read.
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              o["is_error"] as? Bool != true else { return nil }
        return o["result"] as? String
    }

    // MARK: Parsing

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Reads only the two summary lines. Everything below them ("What's contributing to your
    /// usage?") carries percentages of its own and is ignored.
    ///
    ///     Current session: 81% used · 4h 30m of 5h · resets Dec 15 at 12:50pm (America/Chicago)
    ///     Current week (all models): 69% used · day 5 of 7 · resets Dec 17 at 1pm (America/Chicago)
    ///
    /// The middle segment is time elapsed, not time left, and is sometimes absent; it is not used.
    static func parse(_ text: String, now: Date = Date()) -> Snapshot? {
        var s = Snapshot(at: now)
        (s.fiveHour, s.fiveReset) = window("Current session:", in: text, now: now)
        (s.week, s.weekReset) = window(#"Current week \(all models\):"#, in: text, now: now)
        return s.fiveHour == nil && s.week == nil ? nil : s
    }

    private static func window(_ head: String, in text: String, now: Date) -> (Double?, Double?) {
        let pattern = "^" + head
            + #"\s*([0-9]+(?:\.[0-9]+)?)% used\b.*?resets ([A-Za-z]{3,9}) ([0-9]{1,2}) at "#
            + #"([0-9]{1,2})(?::([0-9]{2}))?\s*([ap])\.?m\.?\s*\(([^)]+)\)"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines, .caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return (nil, nil) }
        func group(_ i: Int) -> String? {
            guard let r = Range(m.range(at: i), in: text) else { return nil }
            return String(text[r])
        }
        guard let pctText = group(1), let pct = Double(pctText),
              let monthText = group(2)?.prefix(3).lowercased(), let month = months.firstIndex(of: String(monthText)),
              let day = group(3).flatMap(Int.init), let hour12 = group(4).flatMap(Int.init),
              let half = group(6)?.lowercased(), let zone = group(7).flatMap(TimeZone.init(identifier:))
        else { return (nil, nil) }
        let minute = group(5).flatMap(Int.init) ?? 0
        let hour = (hour12 % 12) + (half == "p" ? 12 : 0)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        var parts = DateComponents(year: cal.component(.year, from: now), month: month + 1, day: day,
                                   hour: hour, minute: minute)
        guard var reset = cal.date(from: parts) else { return (nil, nil) }
        // The year isn't printed, so around New Year take the one that puts the reset near today.
        let halfYear: TimeInterval = 182 * 24 * 3600
        if reset.timeIntervalSince(now) > halfYear || now.timeIntervalSince(reset) > halfYear {
            parts.year! += reset < now ? 1 : -1
            guard let fixed = cal.date(from: parts) else { return (nil, nil) }
            reset = fixed
        }
        return (pct, reset.timeIntervalSince1970)
    }

    // MARK: Self-check (`Touchbar Claude --selftest`)

    /// Checks the parser against saved output, including the cost-only case (no subscription login).
    static func selfTest() -> Bool {
        let tz = TimeZone(identifier: "America/Chicago")!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let now = cal.date(from: DateComponents(year: 2025, month: 12, day: 15, hour: 12, minute: 0))!
        func epoch(_ mo: Int, _ d: Int, _ h: Int, _ mi: Int, year: Int = 2025) -> Double {
            cal.date(from: DateComponents(year: year, month: mo, day: d, hour: h, minute: mi))!.timeIntervalSince1970
        }
        var failures: [String] = []
        func check(_ name: String, _ got: Snapshot?, _ want: (Double, Double, Double, Double)?) {
            guard let want else {
                if got != nil { failures.append("\(name): expected no usage, got some") }
                return
            }
            guard let got, let f = got.fiveHour, let fr = got.fiveReset, let w = got.week, let wr = got.weekReset else {
                failures.append("\(name): expected usage, got \(String(describing: got))"); return
            }
            if f != want.0 || fr != want.1 || w != want.2 || wr != want.3 {
                failures.append("\(name): got (\(f), \(fr), \(w), \(wr)) want \(want)")
            }
        }

        // As pasted from a real run, with the section that must be ignored.
        let full = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 81% used · 4h 30m of 5h · resets Dec 15 at 12:50pm (America/Chicago)
        Current week (all models): 69% used · day 5 of 7 · resets Dec 17 at 1pm (America/Chicago)

        What's contributing to your usage?
        Approximate · sessions on this machine only · shares overlap

        Last 24h · 13 requests · 1 session
          78%  Turn off MCP servers you don't use · 54k tokens per request
          16%  Turn off plugins you don't need
        """
        check("full", parse(full, now: now), (81, epoch(12, 15, 12, 50), 69, epoch(12, 17, 13, 0)))

        // No elapsed segment, and a week line with minutes.
        let short = """
        Current session: 1% used · resets Dec 15 at 5:50pm (America/Chicago)
        Current week (all models): 71% used · day 5 of 7 · resets Dec 17 at 1:05pm (America/Chicago)
        """
        check("no elapsed", parse(short, now: now), (1, epoch(12, 15, 17, 50), 71, epoch(12, 17, 13, 5)))

        // Midnight and noon, and a reset in January read on 31 December.
        let newYear = """
        Current session: 12% used · resets Jan 1 at 12:00am (America/Chicago)
        Current week (all models): 50% used · day 7 of 7 · resets Jan 2 at 12:00pm (America/Chicago)
        """
        let eve = cal.date(from: DateComponents(year: 2025, month: 12, day: 31, hour: 23, minute: 30))!
        check("new year", parse(newYear, now: eve),
              (12, epoch(1, 1, 0, 0, year: 2026), 50, epoch(1, 2, 12, 0, year: 2026)))

        // Cost-only output: no subscription login, so no plan usage at all.
        let cost = """
        Estimated cost:        $0.0000
        Total duration (API):  0s
        Usage:                 0 input, 0 output, 0 cache read, 0 cache write
        """
        check("cost only", parse(cost, now: now), nil)

        // A week line for one model must not be read as the all-models line.
        let perModel = """
        Current session: 5% used · resets Dec 15 at 1pm (America/Chicago)
        Current week (Opus): 90% used · day 5 of 7 · resets Dec 17 at 1pm (America/Chicago)
        """
        let one = parse(perModel, now: now)
        if one?.week != nil { failures.append("per-model: read a per-model week line") }
        if one?.fiveHour != 5 || one?.fiveReset != epoch(12, 15, 13, 0) { failures.append("per-model: session line wrong") }

        // A window whose reset has passed is dropped rather than shown as current.
        let past = Snapshot(fiveHour: 10, fiveReset: now.timeIntervalSince1970 - 60,
                            week: 20, weekReset: now.timeIntervalSince1970 + 3600, at: now)
        if past.current(now: now)?.fiveHour != nil { failures.append("expiry: kept a window past its reset") }
        if past.current(now: now)?.week != 20 { failures.append("expiry: dropped a live window") }
        if Snapshot(fiveHour: 10, fiveReset: now.timeIntervalSince1970 - 60, at: now).current(now: now) != nil {
            failures.append("expiry: expected nothing left")
        }

        failures.forEach { print("FAIL \($0)") }
        print(failures.isEmpty ? "usage parser: all checks passed" : "usage parser: \(failures.count) failed")
        return failures.isEmpty
    }
}
