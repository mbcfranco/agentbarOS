// ClaudeBarLocal.swift
//
// The Claude provider of AIStatus: Claude Code in the menu bar.
//
// Four sources, from the most live to the most stubborn:
//
//   1. Claude Code itself, on demand: `claude -p /usage`
//        The provider runs the Claude Code CLI (a local command: zero model
//        tokens, $0 cost, ~4s) and the CLI fetches the usage, with its own
//        login. The answer lands in the cache of source 3, which the provider
//        already reads. The provider never touches credentials: no Keychain,
//        no token, no network call of its own.
//        It fires when YOU open the panel, with a 60s floor, and on a 300s timer
//        that stays quiet while some passive source is fresh and has its reset
//        time resolved. It works for every account: for an account outside
//        ~/.claude, the CLI runs with CLAUDE_CONFIG_DIR pointing at it. See
//        Store.maybeFetchUsage and ClaudeCLI.
//
//   2. History of the native Claude app (the good passive source)
//        ~/Library/Application Support/Claude/plan-usage-history.json
//        The app polls /api/organizations/<org>/usage every 300s on its own and
//        keeps 30 days of samples. Reading it costs zero requests and zero
//        credentials. Percentages only: there is no resets_at, and it only moves
//        while the app is open (a sleeping machine leaves gaps in the series).
//
//   3. Claude Code's own cache (instant start and safety net)
//        ~/.claude.json -> cachedUsageUtilization
//        Claude Code keeps the last raw /api/oauth/usage response there, with a
//        5 min write throttle. It is only rewritten when some Claude Code
//        process actually fetches usage -- a terminal session or
//        `claude -p /usage`, which is exactly what source 1 triggers. Working
//        in VS Code does not refresh this value by itself: it has been seen
//        11h old while source 2 stayed fresh.
//
//   4. Disk (written by the statusline and the hooks)
//        ~/.claude/claude-bar/usage.json        -> 5h/7d limits (last resort)
//        ~/.claude/claude-bar/sessions/*.json   -> state of each session
//        The statusline only runs in the CLI: its invocation lives inside the
//        TUI, so neither the VS Code extension nor the native app runs it.
//        That is why it is the last fallback, not the first.
//
// The panel always shows the freshest of the four, with its origin and age.
// Fields the winner cannot carry (resets_at, extra credits) are inherited --
// see Store.publishUsage, which explains when inheriting would be a lie.
//
// Cost and tokens come from another source, independent of the others:
//        ~/.claude/projects/**/*.jsonl -> Claude Code transcripts
// Every assistant message carries the full `usage` and the project's `cwd`.
// Read-only, no network and no credentials; prices are a fixed table in code.
//
// What it does NOT do:
//   - never reads, stores or refreshes a token: it does not open the Keychain
//     and does not talk to any server. Claude Code is what talks to Anthropic,
//     with its own login (and Claude Code refreshes the token, as always).
//   - never writes to ~/.claude (the provider's only write is its display
//     preferences, in its UserDefaults suite). What writes there, when running
//     `/usage`, is Claude Code itself: the usage cache in .claude.json and an
//     empty `projects/<dir>/memory` folder for the directory the CLI runs in
//     -- fixed, so it is a single folder, created once.
//   - never decides permissions (you approve, in the terminal)
//
// Built by AIStatus's build.sh. Requires macOS 13+.

import Foundation
import SwiftUI

// MARK: - Constants

private enum K {
    /// Never go below this. `/usage` hits the same endpoint that punishes
    /// polling: there are reports of 429s at 30s to 300s intervals lasting 30+
    /// minutes, with no Retry-After. Going through the CLI does not change the
    /// endpoint, only who holds the token.
    static let apiInterval: TimeInterval = 300
    static let apiBackoffFloor: TimeInterval = 600    // first step after a 429
    static let apiBackoffCeiling: TimeInterval = 3600 // backoff ceiling

    /// Deadline for `claude -p /usage` to answer. Normal is ~4s; a hung
    /// subprocess must not hold the CLI queue forever.
    static let cliTimeout: TimeInterval = 45

    /// Key inside ~/.claude.json where Claude Code keeps the last
    /// /api/oauth/usage response.
    static let cacheKey = "cachedUsageUtilization"

    static let fileInterval: TimeInterval = 5
    static let staleAfter: TimeInterval = 60 * 60 * 6 // session without SessionEnd
    static let dataStale: TimeInterval = 60 * 15      // old data -> dimmed

    /// Floor between two refreshes triggered by opening the panel. Clicks are
    /// human paced, so 60s here is nowhere near the polling that causes 429s --
    /// but it keeps opening and closing the panel in a row from becoming a burst.
    static let panelRefreshFloor: TimeInterval = 60

    /// How long the native app's history counts as a live source. It samples
    /// every 300s; the slack covers jitter without letting the poller sleep
    /// past one missed cycle.
    static let passiveFresh: TimeInterval = 420
}

// MARK: - Model

enum SessionState: String {
    case waiting, working, done, idle

    /// Lower number = higher priority in the menu bar.
    var priority: Int {
        switch self {
        case .waiting: return 0
        case .working: return 1
        case .done:    return 2
        case .idle:    return 3
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "circle.dotted"
        case .done:    return "checkmark.circle"
        case .idle:    return "circle"
        }
    }

    var tint: Color {
        switch self {
        case .waiting: return .orange
        case .working: return .blue
        case .done:    return .green
        case .idle:    return .secondary
        }
    }

    /// Menu bar icon palette -- deliberately poorer than the panel's.
    ///
    /// The background here is the wallpaper, not a controlled surface: no
    /// saturated tone survives a wallpaper of a similar color (blue on blue
    /// disappears). `labelColor` is the only color with guaranteed contrast,
    /// because macOS itself inverts it according to what is behind the bar.
    ///
    /// So color is only spent on the two states that are *events* -- someone
    /// stuck waiting for you, and a turn that just finished. `working` does not
    /// need it: the robot is moving, and motion draws more attention than hue.
    /// `idle` has nothing to signal.
    var barTint: NSColor {
        switch self {
        case .waiting: return .systemOrange
        case .done:    return .systemGreen
        case .working, .idle: return .labelColor
        }
    }
}

extension NSColor {
    /// Red of the percentage in the menu bar.
    ///
    /// `systemRed` is a red for controlled surfaces. At 12pt over a wallpaper
    /// it fails: the typical bar background is dark and bluish, close to red
    /// in luminance, and the number becomes a dark smudge instead of an alert
    /// -- precisely in the state that most needs to be read.
    ///
    /// The hue stays the same; what changes is luminance, and it flips sides
    /// with the appearance: coral in dark mode, where the number must be
    /// lighter than the background, and crimson in light mode, where it must be
    /// darker. Resolved by `dynamicProvider` because the icon is drawn under
    /// the menu bar's appearance, not the app's.
    static let barCritical = NSColor(name: "barCritical") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1.00, green: 0.45, blue: 0.39, alpha: 1)
            : NSColor(srgbRed: 0.72, green: 0.08, blue: 0.05, alpha: 1)
    }

    /// Background of the critical-limit badge.
    ///
    /// It can be saturated precisely because it is a background: what needs
    /// contrast against the wallpaper is the whole badge, a solid block, and
    /// the white text on top only needs contrast against it. This solves the
    /// problem `barCritical` only softens -- red text still depends on luck
    /// with the wallpaper, and at small sizes (the two lines of the "both"
    /// mode, 8.5pt) the luck gets worse.
    static let barBadge = NSColor(name: "barBadge") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.86, green: 0.21, blue: 0.17, alpha: 1)
            : NSColor(srgbRed: 0.76, green: 0.11, blue: 0.09, alpha: 1)
    }

    /// Percentage with old data (see `Usage.isStale`).
    ///
    /// `secondaryLabelColor` is the obvious move and the wrong one here: it
    /// dims through alpha, and what sits behind the number in the menu bar is
    /// the wallpaper, not a controlled surface. Over a background of similar
    /// luminance the composite simply vanishes -- measured with a mid-blue
    /// wallpaper, "0%" became unreadable while its neighbors in the bar stayed
    /// sharp.
    ///
    /// So the dimming uses an opaque color: the number is visibly fainter than
    /// `labelColor` without letting the background through. As with
    /// `barCritical`, which way it fades depends on the bar's appearance.
    static let barStale = NSColor(name: "barStale") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.74, alpha: 1)
            : NSColor(white: 0.36, alpha: 1)
    }
}

enum Severity: String {
    case normal, warning, critical

    var color: Color {
        switch self {
        case .normal:   return .green
        case .warning:  return .orange
        case .critical: return .red
        }
    }

    /// Used when the API sends no severity (or the data came from disk).
    static func fromPct(_ pct: Double) -> Severity {
        if pct >= 85 { return .critical }
        if pct >= 60 { return .warning }
        return .normal
    }
}

struct Session: Identifiable {
    let id: String
    let project: String
    let state: SessionState
    let label: String
    let model: String
    let contextPct: Int?
    let updatedAt: Date
    /// The user's first message -- the conversation's identity. Nil while the
    /// transcript has not been read, or when it is only an image/attachment.
    var title: String?
    /// The session's directory. It is what a click opens, and what matches the
    /// session with the editor window.
    let cwd: String
    /// Which account this session belongs to. It does not come from the file:
    /// it comes from the config dir the file was in, the one thing the scripts
    /// could not get wrong.
    let accountID: String
    let accountTag: String
    /// The account's config dir. The editor window lock lives in
    /// `<config dir>/ide`, and each account writes to its own -- looking in the
    /// wrong dir would find another session's window.
    let configDir: URL

    /// What is shown prominently in the row. The conversation wins; the folder
    /// is the fallback, because two sessions in the same folder would look
    /// identical.
    var headline: String { title ?? project }
}

struct Limit {
    var pct: Double
    var resetsAt: Date?
    var severity: Severity
    /// `resetsAt` was inferred from history, not read from a field. It earns a
    /// "~" on screen: the margin is minutes (see PlanHistory.inferReset), enough
    /// for "2h left" and too little for "12min left".
    var resetsAtIsEstimate = false

    /// The window rolled over after the snapshot was taken: the percentage no
    /// longer holds. Better to say "reset" than to repeat an 85% that is gone.
    ///
    /// An estimate does not drop the percentage: being ten minutes early would
    /// erase from the bar a number that still holds. An estimate only moves the
    /// countdown forward.
    var rolledOver: Bool {
        guard let r = resetsAt, !resetsAtIsEstimate else { return false }
        return r <= Date()
    }
}

/// Extra (paid) credits used after exceeding the plan's limit.
struct ExtraUsage {
    var pct: Double
    var used: Double
    var limit: Double
    var currency: String
    var severity: Severity
    var capReached: Bool
}

enum DataSource: String {
    case cache, planHistory, statusline, none

    var label: String {
        switch self {
        case .cache:       return "Claude Code"
        case .planHistory: return "Claude app"
        case .statusline:  return "statusline"
        case .none:        return "no data"
        }
    }

    /// Whether the source carries the extra-credits block. Telling "the format
    /// has no such field" from "the field is there and came empty" is what
    /// keeps us from inheriting an extra_usage the API stopped sending because
    /// it was turned off.
    var carriesExtra: Bool { self == .cache }
}

struct Usage {
    var fiveHour: Limit?
    var sevenDay: Limit?
    var extra: ExtraUsage?
    var source: DataSource = .none
    var at: Date?

    var isStale: Bool {
        guard let at = at else { return true }
        return Date().timeIntervalSince(at) > K.dataStale
    }
}

/// Why that account's usage is not being refreshed right now. Becomes text in
/// the panel -- an app that silently stops refreshing is worse than one that
/// explains why.
enum UsageStatus {
    case ok
    case cliNotFound
    case signedOut
    case rateLimited(until: Date)
    case failed(String)

    var note: String? {
        switch self {
        case .ok: return nil
        case .cliNotFound:
            return "Claude Code (claude) not found — showing what is already on disk."
        case .signedOut:
            return "Account not signed in to Claude Code — showing the last saved data."
        case .rateLimited(let until):
            let m = max(1, Int(until.timeIntervalSinceNow / 60))
            return "Request limit (429) — retrying in ~\(m)min."
        case .failed(let why): return "Could not refresh usage: \(why)"
        }
    }

    var isRateLimited: Bool {
        if case .rateLimited = self { return true }
        return false
    }
}

// MARK: - Parsing

private enum Parse {
    /// `resets_at` comes in two formats: epoch seconds (statusline) and an
    /// ISO-8601 string with microseconds (API, e.g. "2026-07-30T14:30:00.380291+00:00").
    static func date(_ any: Any?) -> Date? {
        if let n = any as? Double, n > 0 { return Date(timeIntervalSince1970: n) }
        guard var s = any as? String, !s.isEmpty else { return nil }

        // ISO8601DateFormatter is picky about 6-digit fractional seconds.
        // Sub-second precision does not matter for a countdown, so drop it.
        if let dot = s.firstIndex(of: ".") {
            let tail = s[s.index(after: dot)...]
            if let tz = tail.firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
                s.removeSubrange(dot..<tz)
            } else {
                s.removeSubrange(dot..<s.endIndex)
            }
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    /// The API's `utilization` is 0-100 (confirmed empirically: five_hour 100.0,
    /// seven_day 38.0). Do not normalize: multiplying a legitimate 0.5% by 100
    /// would be worse than the problem the "defense" would solve.
    static func pct(_ any: Any?) -> Double? {
        guard let n = any as? Double, n.isFinite else { return nil }
        return min(max(n, 0), 100)
    }
}

// MARK: - Accounts

/// A Claude Code account on this machine.
///
/// Claude Code separates accounts by **config dir**: the default one uses
/// `~/.claude`, with `~/.claude.json` next to it (outside it); any other lives
/// entirely inside the `CLAUDE_CONFIG_DIR` it points to -- its `.claude.json`,
/// `projects/`, `ide/` and the `claude-bar/` the scripts write. That is what
/// lets two accounts fit in this provider without any heuristics: the account
/// of a piece of data is the directory it came from, never a guess about which
/// session produced it.
struct Account: Identifiable, Equatable {
    /// `accountUuid` from `oauthAccount`. With no login in that config dir there
    /// is no uuid, and the path serves as identity: it collides with no uuid and
    /// the account keeps showing, because its sessions and cost are already on
    /// disk.
    let id: String

    /// The letter shown in the panel and the menu bar. "P" is always the default
    /// (primary) account -- the one this provider tracked when there was only one.
    let tag: String

    /// Display name: the nickname the machine's owner gave it, or the e-mail.
    let name: String

    /// The account's e-mail (or the directory name, without a login). Only goes
    /// in the tooltip: the panel shows the name, never the e-mail printed out.
    let email: String

    /// `organizationUuid`. It is how the native app's history samples, stamped
    /// per org, find the right account.
    let org: String?

    let configDir: URL
    let claudeJSON: URL
    let isDefault: Bool

    var stateDir: URL { configDir.appendingPathComponent("claude-bar") }
    var sessionsDir: URL { stateDir.appendingPathComponent("sessions") }
    var usageFile: URL { stateDir.appendingPathComponent("usage.json") }
    var projectsDir: URL { configDir.appendingPathComponent("projects") }
}

enum Accounts {
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    /// Account + snapshot of each config dir's `.claude.json`, with a **single**
    /// parse per file: the same JSON carries the account identity and the
    /// `cachedUsageUtilization`, and it is ~60KB that Claude Code rewrites all
    /// the time -- parsing twice per tick would pay double for the same bytes.
    /// `tags` and `names` are the nicknames the machine's owner gave, by account
    /// id (see Settings.setName). They come in as parameters instead of being
    /// read from Settings here because this scan runs on the IO queue, and
    /// reading observable state off the main thread is the kind of shortcut
    /// that only breaks in production.
    static func scan(tags: [String: String] = [:],
                     names: [String: String] = [:]) -> [(account: Account, snapshot: ClaudeConfig.Snapshot)] {
        var out: [(account: Account, snapshot: ClaudeConfig.Snapshot)] = []
        var extras = 0
        var used = Set<String>()

        for (index, dir) in configDirs().enumerated() {
            let isDefault = index == 0
            // The format's only asymmetry: the default account keeps .claude.json
            // next to the config dir, not inside it.
            let json = isDefault ? home.appendingPathComponent(".claude.json")
                                 : dir.appendingPathComponent(".claude.json")
            let snapshot = ClaudeConfig.read(at: json)

            // The uuid is the preferred identity because it survives moving the
            // config dir. The same account signed in to two config dirs would
            // repeat the uuid, and two entries with the same id would mix up
            // sources, cost and nicknames -- in that case the path breaks the tie.
            var id = snapshot.identity?.uuid ?? dir.path
            if !used.insert(id).inserted { id = dir.path; used.insert(id) }

            let tag: String
            if isDefault {
                tag = "P"
            } else {
                extras += 1
                tag = extras == 1 ? "E" : "E\(extras)"
            }

            out.append((Account(id: id,
                                tag: tags[id] ?? tag,
                                name: names[id] ?? snapshot.identity?.email ?? dir.lastPathComponent,
                                email: snapshot.identity?.email ?? dir.lastPathComponent,
                                org: snapshot.identity?.org,
                                configDir: dir,
                                claudeJSON: json,
                                isDefault: isDefault),
                        snapshot))
        }
        return out
    }

    /// The config dirs, the default one always first.
    ///
    /// `CLAUDE_CONFIG_DIR` accepts any path, but the app has no way to read the
    /// environment of a shell it did not open -- so the search is by convention:
    /// siblings of `~/.claude` that start with `.claude-` and have a
    /// `.claude.json` inside. That is the layout used in practice
    /// (`~/.claude-work`), and the cost of being wrong is asymmetric: a config
    /// dir outside $HOME simply does not show in the panel, while guessing more
    /// than that would put one account's numbers under another's name.
    ///
    /// A backup copy with a `.claude.json` inside would join the list -- which
    /// is why each card shows the account's e-mail, not just the letter.
    private static func configDirs() -> [URL] {
        let fm = FileManager.default
        var dirs = [home.appendingPathComponent(".claude")]

        let entries = (try? fm.contentsOfDirectory(at: home,
                                                   includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [])) ?? []
        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.lastPathComponent.hasPrefix(".claude-"),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  fm.fileExists(atPath: url.appendingPathComponent(".claude.json").path)
            else { continue }
            dirs.append(url)
        }
        return dirs
    }
}

// MARK: - Claude Code cache (<config dir>/.claude.json)

/// Who the account of that config dir is. Comes from the `oauthAccount` block,
/// which Claude Code keeps up to date on every profile refresh.
struct AccountIdentity {
    let uuid: String
    let email: String
    let org: String?
}

/// An account's `.claude.json`, read in one go.
enum ClaudeConfig {

    struct Snapshot {
        var identity: AccountIdentity?
        var usage: UsageCache.Result = .noFile
    }

    /// Reads identity and `cachedUsageUtilization` from `.claude.json`.
    ///
    /// The file is ~60KB and Claude Code rewrites it often. Reading and parsing
    /// it every tick is cheap, but it MUST happen off the main thread and it
    /// MUST tolerate failure: catching a half-done write returns `.unreadable`,
    /// and the caller keeps the last good value instead of flashing "no data".
    static func read(at url: URL) -> Snapshot {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Snapshot(identity: nil, usage: .noFile)
        }
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return Snapshot(identity: nil, usage: .unreadable) }

        return Snapshot(identity: identity(root), usage: UsageCache.read(root))
    }

    private static func identity(_ root: [String: Any]) -> AccountIdentity? {
        guard let oauth = root["oauthAccount"] as? [String: Any],
              let uuid = oauth["accountUuid"] as? String, !uuid.isEmpty
        else { return nil }
        let org = oauth["organizationUuid"] as? String
        return AccountIdentity(uuid: uuid,
                               email: (oauth["emailAddress"] as? String) ?? uuid,
                               org: (org?.isEmpty == false) ? org : nil)
    }
}

enum UsageCache {

    enum Result {
        case success(Usage)
        case noFile
        case noUsageKey
        case unreadable
    }

    /// Extracts `cachedUsageUtilization` from an already parsed `.claude.json`.
    static func read(_ root: [String: Any]) -> Result {
        guard let cache = root[K.cacheKey] as? [String: Any],
              let util = cache["utilization"] as? [String: Any]
        else { return .noUsageKey }

        var u = decode(util)
        u.source = .cache
        // fetchedAtMs is when Claude Code fetched from the API -- not when the
        // file was touched. That is the honest stamp for the age shown in the panel.
        if let ms = cache["fetchedAtMs"] as? Double, ms > 0 {
            u.at = Date(timeIntervalSince1970: ms > 1e12 ? ms / 1000 : ms)
        } else {
            u.at = Date()
        }
        guard u.fiveHour != nil || u.sevenDay != nil else { return .noUsageKey }
        return .success(u)
    }

    /// Builds the Usage from the `utilization` block -- which is the raw
    /// /api/oauth/usage response. That is exactly why it serves both sources:
    /// what Claude Code keeps on disk is byte for byte what the API returns.
    /// The `five_hour` / `seven_day` objects are the stable source; `limits[]`
    /// only adds severity when it exists.
    static func decode(_ obj: [String: Any]) -> Usage {
        var u = Usage()

        let severities = severityByGroup(obj["limits"])

        if let d = obj["five_hour"] as? [String: Any], let p = Parse.pct(d["utilization"]) {
            u.fiveHour = Limit(pct: p,
                               resetsAt: Parse.date(d["resets_at"]),
                               severity: severities["session"] ?? .fromPct(p))
        }
        if let d = obj["seven_day"] as? [String: Any], let p = Parse.pct(d["utilization"]) {
            u.sevenDay = Limit(pct: p,
                               resetsAt: Parse.date(d["resets_at"]),
                               severity: severities["weekly"] ?? .fromPct(p))
        }

        // extra_usage: credits charged after exceeding the plan. used_credits and
        // monthly_limit come in the currency's minor unit (decimal_places says how much to divide).
        if let e = obj["extra_usage"] as? [String: Any],
           (e["is_enabled"] as? Bool) == true,
           let p = Parse.pct(e["utilization"]) {
            let dp = (e["decimal_places"] as? Double) ?? 2
            let div = pow(10.0, dp)
            let used = ((e["used_credits"] as? Double) ?? 0) / div
            let limit = ((e["monthly_limit"] as? Double) ?? 0) / div
            let sev = (obj["spend"] as? [String: Any])
                .flatMap { Severity(rawValue: ($0["severity"] as? String) ?? "") }
            u.extra = ExtraUsage(pct: p,
                                 used: used,
                                 limit: limit,
                                 currency: (e["currency"] as? String) ?? "",
                                 severity: sev ?? .fromPct(p),
                                 capReached: (e["spend_limit_reached"] as? Bool) ?? false)
        }
        return u
    }

    private static func severityByGroup(_ any: Any?) -> [String: Severity] {
        guard let arr = any as? [[String: Any]] else { return [:] }
        var out: [String: Severity] = [:]
        for row in arr {
            if let g = row["group"] as? String,
               let s = row["severity"] as? String,
               let sev = Severity(rawValue: s) {
                out[g] = sev
            }
        }
        return out
    }
}

// MARK: - Native app history (~/Library/Application Support/Claude)

/// The Claude app polls `/api/organizations/<org>/usage` by itself every 300s
/// and records each sample in a 30-day history. Reading that file costs zero
/// requests and zero credentials: the work was already done by whoever had to
/// do it.
///
/// Two limitations, both of format and not bugs:
///   - percentages only. There is no `resets_at` -- the publisher inherits the
///     schedule from another snapshot, and without one it infers the 5h
///     window's from the series itself (see inferReset).
///   - it only moves while the app is open. Closed, or with the machine
///     asleep, the last sample ages and loses to the other sources when
///     compared by stamp.
private enum PlanHistory {

    /// v2 format keys. `so`/`sn` are per-model limits, which only show up on
    /// accounts that have them; `xu` is the extra-credits percentage, without
    /// enough (used, cap, currency) to build an honest ExtraUsage.
    private static let fiveHourKey = "fh"
    private static let sevenDayKey = "sd"

    /// Length of the short window. Not from the file -- it is the plan's rule.
    private static let window: TimeInterval = 5 * 3600

    /// A gap in the series that invalidates the inference. The app samples
    /// every 300s; a gap larger than this means the app was closed or the
    /// machine asleep, and then a whole window may have rolled over unseen --
    /// including the one we are trying to date.
    private static let maxGap: TimeInterval = 30 * 60

    /// One series per organization, plus the unstamped series.
    struct Series {
        var byOrg: [String: Usage] = [:]
        /// The whole series, and only when **no** sample carries `org` -- old
        /// format, from when the native app did not stamp. Only valid for the
        /// default account: on a single-account machine there is no ambiguity
        /// at all, and on a two-account one the file already comes stamped.
        var legacy: Usage?
    }

    /// Reads the file once and splits the samples by organization.
    ///
    /// The org filter is not fussiness: the native app polls the account *it*
    /// is signed in to, and each sample says which org it belongs to. Without
    /// splitting, one account's series would show under the other's name -- and
    /// a wrong number that looks fresh is the worst possible state of this
    /// panel, worse than having no source.
    static func read(at url: URL) -> Series {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let samples = root["samples"] as? [[String: Any]]
        else { return Series() }

        let valid = samples.filter { stamp($0) > 0 }
        var grouped: [String: [[String: Any]]] = [:]
        for sample in valid {
            guard let org = sample["org"] as? String, !org.isEmpty else { continue }
            grouped[org, default: []].append(sample)
        }

        var series = Series()
        if grouped.isEmpty {
            series.legacy = usage(from: valid)
            return series
        }
        for (org, rows) in grouped {
            let u = usage(from: rows)
            if u.at != nil { series.byOrg[org] = u }
        }
        return series
    }

    /// Builds the Usage of a series already split by account.
    private static func usage(from samples: [[String: Any]]) -> Usage {
        // Sorted, not max(by:): in practice the file is chronological, but
        // nothing in the format promises that -- an out-of-order sample would
        // show an old number as the current one, and break the series reading
        // below.
        let ordered = samples.sorted { stamp($0) < stamp($1) }
        guard let newest = ordered.last else { return Usage() }

        // v2 nests the percentages in `u`; v1 leaves them at the sample's root.
        let vals = (newest["u"] as? [String: Any]) ?? newest

        var u = Usage()
        u.source = .planHistory
        u.at = Date(timeIntervalSince1970: stamp(newest) / 1000)
        if let p = Parse.pct(vals[fiveHourKey]) {
            let guess = inferReset(ordered)
            u.fiveHour = Limit(pct: p, resetsAt: guess, severity: .fromPct(p),
                               resetsAtIsEstimate: guess != nil)
        }
        if let p = Parse.pct(vals[sevenDayKey]) {
            // The 7-day window is left out on purpose: it almost never resets
            // in this series, and without an observed edge the same math would
            // become an extrapolation of days out of nothing.
            u.sevenDay = Limit(pct: p, resetsAt: nil, severity: .fromPct(p))
        }
        // Without either of them the stamp alone is worth nothing -- and it
        // would win the freshness comparison with no number to show.
        guard u.fiveHour != nil || u.sevenDay != nil else { return Usage() }
        return u
    }

    /// Infers the end of the 5h window from the series itself.
    ///
    /// The window does not run on a fixed grid: it anchors on the **first use**
    /// after a reset and dies 5h later. That is visible here -- the current run
    /// of samples with usage > 0 starts exactly at that first use, so the reset
    /// is the start of the run plus 5h.
    ///
    /// Measured against the last 8 resets of this series and against the
    /// `five_hour_resets_at` the statusline recorded on 07/31: an error of -10
    /// to +2 min, median -7. The sign is systematic and has a known cause --
    /// with 300s sampling the first use falls somewhere *before* the sample
    /// that reveals it, so the estimate runs early. Early is the right side to
    /// err on: the countdown expires before the window, never after.
    ///
    /// Returns nil instead of guessing when the series does not support the math.
    private static func inferReset(_ ordered: [[String: Any]]) -> Date? {
        guard let last = ordered.last, (pct(last) ?? 0) > 0 else { return nil }

        // Walk backwards while there is usage, until the zero sample that
        // precedes the run. A sample without `fh` is not zero: it is missing
        // data, and stepping over it would date the wrong window.
        var i = ordered.count - 1
        while i >= 0 {
            guard let v = pct(ordered[i]) else { return nil }
            if v == 0 { break }
            i -= 1
        }
        // The run touches the start of the file: the real start fell outside
        // the 30-day window the app keeps, and there is nothing to date.
        guard i >= 0, i + 1 < ordered.count else { return nil }

        let start = Date(timeIntervalSince1970: stamp(ordered[i + 1]) / 1000)

        // The series must be continuous from the start of the run until now,
        // otherwise the run may be stitching two windows with the app closed
        // in between.
        for j in i..<(ordered.count - 1) {
            let gap = (stamp(ordered[j + 1]) - stamp(ordered[j])) / 1000
            guard gap <= maxGap else { return nil }
        }

        let reset = start.addingTimeInterval(window)
        // Past due and the series did not show the zero: what is old is the
        // last sample, not the window. No date beats an expired date.
        guard reset > Date() else { return nil }
        return reset
    }

    /// A sample's 5h-window percentage, in both formats.
    private static func pct(_ sample: [String: Any]) -> Double? {
        Parse.pct(((sample["u"] as? [String: Any]) ?? sample)[fiveHourKey])
    }

    /// Epoch in milliseconds.
    private static func stamp(_ sample: [String: Any]) -> Double {
        (sample["t"] as? Double) ?? 0
    }
}

// MARK: - Claude Code CLI (`claude -p /usage`)

/// Asks Claude Code itself for the plan usage, without ever touching credentials.
///
/// `/usage` is a local CLI command: it does not call a model ($0 cost, zero
/// tokens) and Claude Code is what talks to Anthropic, with the login it
/// already has -- and it is Claude Code that refreshes the token, as always.
/// The structured answer (percentage and `resets_at` of the windows) is written
/// by Claude Code to that account's `.claude.json` `cachedUsageUtilization`,
/// which the provider already reads as source 3. That is why the result here is
/// only "it worked, or why not": the number comes from the cache.
///
/// Account outside ~/.claude: the CLI runs with CLAUDE_CONFIG_DIR pointing at
/// its config dir, and that account's login answers. That was the gap of the
/// token-based version, which only covered the default account.
enum ClaudeCLI {

    enum Result {
        case ok
        case notFound
        case signedOut
        case rateLimited
        case failed(String)
    }

    /// Where the official installer and Homebrew put `claude`. An app launched
    /// by launchd gets a minimal PATH, so searching only the PATH would find
    /// nothing.
    static func locate() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Blocks until the CLI answers (or K.cliTimeout runs out). Never call it
    /// on the main thread.
    static func refreshUsage(for account: Account) -> Result {
        guard let bin = locate() else { return .notFound }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        let p = Process()
        p.executableURL = bin
        // --no-session-persistence: no new transcript in projects/ (which the
        // cost scanner would read) and no session to resume.
        p.arguments = ["-p", "/usage", "--no-session-persistence", "--output-format", "json"]

        var env = ProcessInfo.processInfo.environment
        if account.isDefault {
            env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        } else {
            env["CLAUDE_CONFIG_DIR"] = account.configDir.path
        }
        let path = env["PATH"] ?? ""
        env["PATH"] = ([bin.deletingLastPathComponent().path, "/opt/homebrew/bin",
                        "/usr/local/bin", "/usr/bin", "/bin"] + [path])
            .filter { !$0.isEmpty }.joined(separator: ":")
        p.environment = env

        // Fixed directory: Claude Code creates a folder in projects/ per
        // working directory, so a fixed one becomes a single folder, not one
        // per run. The account's claude-bar/ when it exists; otherwise $HOME.
        let stateDir = account.stateDir
        p.currentDirectoryURL = fm.fileExists(atPath: stateDir.path) ? stateDir : home

        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        do { try p.run() } catch { return .failed(error.localizedDescription) }

        // The timeout must come from outside: readDataToEndOfFile only returns
        // when the CLI closes its output, so a loop after it would never fire.
        var timedOut = false
        let killer = DispatchWorkItem {
            if p.isRunning { timedOut = true; p.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + K.cliTimeout,
                                                       execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        if timedOut { return .failed("Claude Code did not answer in time") }

        return interpret(data, exitCode: p.terminationStatus)
    }

    /// Reads the output of `claude -p /usage --output-format json`. Separate
    /// from refreshUsage so it can be tested without running the CLI.
    static func interpret(_ data: Data, exitCode: Int32) -> Result {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let text = (obj?["result"] as? String) ?? String(decoding: data, as: UTF8.self)
        let lower = text.lowercased()

        // With a number in the answer, it worked -- and the rest of the text
        // (which lists counts like "7323 requests" and tips like "run /clear")
        // must not be read as an error.
        if lower.contains("% used") { return .ok }

        if lower.contains("not logged in") || lower.contains("/login")
            || lower.contains("please log in") || lower.contains("invalid api key") {
            return .signedOut
        }
        if lower.contains("rate limit") || lower.contains("rate_limit")
            || lower.contains("too many requests") {
            return .rateLimited
        }
        let isError = (obj?["is_error"] as? Bool) ?? (exitCode != 0)
        if obj == nil || isError {
            let first = text.split(separator: "\n").first.map(String.init) ?? ""
            return .failed(first.isEmpty ? "unexpected output from Claude Code" : String(first.prefix(120)))
        }
        return .ok
    }
}

// MARK: - Store

/// One menu bar text line, already resolved: what to write, in which color,
/// and whether it goes inside a badge (and what its background color is).
struct BarLine {
    let text: String
    let color: NSColor
    /// Badge background. Nil = plain text over the wallpaper.
    let badge: NSColor?
}

/// An account with its usage already resolved -- one of these per panel card.
struct AccountUsage: Identifiable {
    let account: Account
    var usage: Usage
    var id: String { account.id }
}

public final class Store: ObservableObject {
    @Published var sessions: [Session] = []

    /// One entry per account, the default first. With a single account -- the
    /// case of a single config dir install -- it is a one-element list, and the
    /// panel is exactly what it used to be.
    @Published var accounts: [AccountUsage] = []

    /// Per account: why its usage is not refreshing, when it is not.
    @Published var usageStatus: [String: UsageStatus] = [:]

    @Published var cost = CostStats()

    /// A separate object (not a @Published here) so the icon animation does
    /// not drag the whole panel into a redraw on every frame.
    let pulse = Pulse()

    private let scanner = CostScanner()
    private var scanning = false
    /// Lives on the IO queue together with readSessions(), its only reader.
    private let titles = SessionTitles()

    /// The native app's history. If the app is not installed the file does
    /// not exist, the read returns an empty series and the source simply does
    /// not compete -- there is nothing to treat as an error.
    private let planHistoryJSON = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
    private var timer: Timer?
    private let io = DispatchQueue(label: "io.github.mbcfranco.aistatus.claude.io", qos: .utility)
    private let costQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.claude.cost", qos: .utility)
    /// A dedicated queue for `claude -p /usage`: it takes seconds per account,
    /// and on the IO queue that would hold up the session reads.
    private let cliQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.claude.cli", qos: .utility)

    /// The four sources stay separate so the freshest can be picked on every
    /// tick, instead of one overwriting another -- and there is one set of
    /// these per account, keyed by its id. Mixing two accounts' sources in one
    /// bucket would make the freshness comparison choose between numbers of
    /// different owners, the one way this panel could lie badly.
    private struct Sources {
        var cache = Usage()
        var history = Usage()
        var file = Usage()
    }
    private var sources: [String: Sources] = [:]

    /// The accounts found in the last scan, in the order they appear.
    private var known: [Account] = []

    private var nextAPIFetch = Date.distantPast
    private var backoff = K.apiInterval
    private var fetching = false
    private var lastPanelFetch = Date.distantPast

    public init() {
        reload()
        start()
    }

    deinit { timer?.invalidate() }

    /// Idempotent: invalidates the previous timer before creating another.
    /// Without that, each call left an orphan timer alive in the run loop.
    func start() {
        timer?.invalidate()
        let t = Timer(timeInterval: K.fileInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        // .common: in .default mode the timer freezes while the popover is in
        // a tracking loop -- exactly when you are looking at it.
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    var headline: SessionState {
        visibleSessions.map(\.state).min(by: { $0.priority < $1.priority }) ?? .idle
    }

    // MARK: Panel scope (same pattern as the Gemini provider)

    /// Accounts the machine's owner did not hide. A hidden one disappears from
    /// everything: card, bar, sessions and cost -- it comes back via "Manage
    /// accounts" or via the notice.
    var visibleAccounts: [AccountUsage] {
        accounts.filter { !Settings.shared.isHidden($0.id) }
    }

    var hiddenAccountCount: Int {
        accounts.filter { Settings.shared.isHidden($0.id) }.count
    }

    /// The account the panel shows. Nil = "All" (per-account summary). With a
    /// single visible account, it is that one: a one-account summary would
    /// swap the bars for a compact row with no gain at all.
    var selectedEntry: AccountUsage? {
        let visible = visibleAccounts
        if let id = Settings.shared.selectedAccount,
           let hit = visible.first(where: { $0.id == id }) { return hit }
        return visible.count == 1 ? visible.first : nil
    }

    /// "All" chosen with more than one visible account.
    var showsAllAccounts: Bool { selectedEntry == nil && visibleAccounts.count > 1 }

    var visibleSessions: [Session] {
        sessions.filter { !Settings.shared.isHidden($0.accountID) }
    }

    /// Sessions in the panel's scope.
    var panelSessions: [Session] {
        guard let sel = selectedEntry else { return visibleSessions }
        return visibleSessions.filter { $0.accountID == sel.id }
    }

    /// The account has an open session right now -- the selector's green dot.
    func hasSession(_ accountID: String?) -> Bool {
        guard let id = accountID else { return !visibleSessions.isEmpty }
        return visibleSessions.contains { $0.accountID == id }
    }

    /// Ids that count toward cost: the selected one, or the visible ones when
    /// some are hidden. Nil = all (the usual slice, no filter).
    private var costScope: Set<String>? {
        if let sel = selectedEntry, visibleAccounts.count > 1 || hiddenAccountCount > 0 {
            return [sel.id]
        }
        return hiddenAccountCount > 0 ? Set(visibleAccounts.map(\.id)) : nil
    }

    /// Why this account's usage is not refreshing, when it is not.
    func statusNote(for accountID: String) -> String? {
        usageStatus[accountID]?.note
    }

    func panelCostReport(days: Int) -> CostReport {
        costReport(days: days, only: costScope)
    }

    /// The account the menu bar represents: the one of the session driving the icon.
    ///
    /// It is not "the most recent" nor "the worst off" -- it is the same session
    /// the robot is describing, because `sessions` already comes sorted by state
    /// priority and, within it, by recency. An icon and a number talking about
    /// different sessions would leave the bar saying account E is stuck while
    /// showing P's percentage.
    ///
    /// With no session at all, the first account remains, always the default.
    private var active: AccountUsage? {
        let visible = visibleAccounts
        if let id = visibleSessions.first?.accountID,
           let hit = visible.first(where: { $0.id == id }) { return hit }
        return visible.first
    }

    var activeAccount: Account? { active?.account }

    /// The usage the bar shows. A derived field, no longer a @Published: keeping
    /// a copy of the active account's usage was one more state to fall out of sync.
    var usage: Usage { active?.usage ?? Usage() }

    var multiAccount: Bool { visibleAccounts.count > 1 }

    /// Cost slice with the accounts already named. The totals are keyed by id
    /// (the letter changes when the machine's owner renames the account), so
    /// the translation happens here, once, when the screen is built.
    func costReport(days: Int, only: Set<String>? = nil) -> CostReport {
        cost.report(days: days,
                    accountLabels: Dictionary(visibleAccounts.map { ($0.id, $0.account.tag) },
                                              uniquingKeysWith: { first, _ in first }),
                    only: only)
    }

    /// The account the bar shows when the preference is not "both".
    ///
    /// Pinning an account that disappeared does not freeze the bar blank: it
    /// falls back to the active one, the default behavior.
    private var barEntry: AccountUsage? {
        let choice = Settings.shared.barAccount
        if choice == Settings.barAccountActive || choice == Settings.barAccountBoth { return active }
        return visibleAccounts.first(where: { $0.id == choice }) ?? active
    }

    /// What is written next to the robot: one line, or two in "both" mode.
    ///
    /// A list, not a String, because the macOS menu bar does not wrap by itself
    /// -- the icon drawing stacks the lines (see MenuIcon.image), and it needs
    /// each line's color separately: two accounts have different severities,
    /// and painting both with the worst would hide exactly which one hurts.
    var menuLines: [BarLine] {
        guard Settings.shared.barMode != .iconOnly else { return [] }
        let report = costReport(days: 1,
                                only: hiddenAccountCount > 0 ? Set(visibleAccounts.map(\.id)) : nil)

        // "Both" only makes sense with two: with one account the mode behaves
        // like any other, without becoming a lone line in a smaller font.
        if Settings.shared.barAccount == Settings.barAccountBoth, multiAccount {
            return visibleAccounts.compactMap { line(for: $0, report: report, showTag: true) }
        }
        guard let entry = barEntry else { return [] }
        return [line(for: entry, report: report, showTag: multiAccount)].compactMap { $0 }
    }

    /// One bar line. Nil when nothing is left to write -- a rolled-over limit
    /// with no countdown, for example -- so the robot does not get an empty
    /// space next to it.
    private func line(for entry: AccountUsage, report: CostReport, showTag: Bool) -> BarLine? {
        let usage = entry.usage
        var text: String
        switch Settings.shared.barMode {
        case .iconOnly:
            return nil
        case .percent:
            text = percentText(usage)
        case .resetTimer:
            text = resetText(usage)
        case .percentAndReset:
            // Each half already knows how to vanish on its own -- a rolled-over
            // limit erases the percentage, a missing resets_at erases the clock.
            // The separator only goes in when both survived; building the string
            // with it fixed would leave "| 1h34" or "54% |" in the bar, which
            // reads as a bug.
            text = [percentText(usage), resetText(usage)]
                .filter { !$0.isEmpty }.joined(separator: " | ")
        case .costToday:
            // With more than one account the cost is per account too: the letter
            // in front promises that number belongs to that login, and a summed
            // total there would break the promise. With one account, it is the
            // usual total.
            text = Money.short(multiAccount
                ? (report.byAccount.first(where: { $0.id == entry.id })?.bucket.cost ?? 0)
                : report.total.cost)
        }
        guard !text.isEmpty else { return nil }
        if showTag { text = "\(entry.account.tag) \(text)" }
        let look = emphasis(for: usage)
        return BarLine(text: text, color: look.color, badge: look.badge)
    }

    private func percentText(_ usage: Usage) -> String {
        guard let five = usage.fiveHour, !five.rolledOver else { return "" }
        return "\(Int(five.pct.rounded()))%"
    }

    /// Countdown until the 5h window rolls over. Minutes below one hour,
    /// otherwise the bar would show "0h" for 59 minutes.
    ///
    /// With zero usage there is no countdown because there is no window: it
    /// anchors on the first use and dies 5h later, so before that there is no
    /// time to count. The field says "on use" instead of vanishing -- a field
    /// that disappears reads as missing data, and that is exactly how the bar
    /// looked broken: "0%" alone, nothing next to it, indistinguishable from a bug.
    private func resetText(_ usage: Usage) -> String {
        if let five = usage.fiveHour, five.pct == 0, five.resetsAt == nil { return "on use" }
        guard let five = usage.fiveHour, let at = five.resetsAt else { return "" }
        let secs = at.timeIntervalSinceNow
        guard secs > 0 else { return "0m" }
        // A date inferred from history is off by minutes (see
        // PlanHistory.inferReset). The tilde costs a few points of width and
        // keeps the bar from claiming "12m" when what it knows is "about".
        let tilde = five.resetsAtIsEstimate ? "~" : ""
        if secs < 3600 { return "\(tilde)\(Int(secs / 60))m" }
        return "\(tilde)\(Int(secs / 3600))h\(String(format: "%02d", Int(secs.truncatingRemainder(dividingBy: 3600) / 60)))"
    }

    /// How that line shows in the bar. The default is `labelColor` -- a calm
    /// number must behave like any other bar item; emphasis is reserved for
    /// when the limit is close to hurting.
    ///
    /// A session waiting for a decision does not count here: the robot signals
    /// that, turning orange and blinking. Emphasizing the number too would cost
    /// the only data it carries -- the percentage would start lying about the
    /// usage severity precisely when it is high.
    ///
    /// Old data never gets emphasis: an alert about a frozen number alarms
    /// about a state that may no longer exist.
    private func emphasis(for usage: Usage) -> (color: NSColor, badge: NSColor?) {
        if usage.isStale { return (.barStale, nil) }
        guard let five = usage.fiveHour, !five.rolledOver else { return (.labelColor, nil) }

        switch Settings.shared.barEmphasis {
        case .plain:
            return (.labelColor, nil)
        case .tint:
            switch five.severity {
            case .critical: return (.barCritical, nil)
            case .warning:  return (.systemOrange, nil)
            case .normal:   return (.labelColor, nil)
            }
        case .badge:
            // Badge only when critical. Two solid colors in the bar at once
            // would compete, and orange text is already readable -- it has
            // high luminance, exactly what red lacks.
            switch five.severity {
            case .critical: return (.white, .barBadge)
            case .warning:  return (.systemOrange, nil)
            case .normal:   return (.labelColor, nil)
            }
        }
    }

    private func tick() {
        reload()
        maybeFetchUsage()
        scanCost()
    }

    /// Its own queue, not the IO one: the first scan reads hundreds of MB of
    /// transcripts, and on a shared serial queue it would hold up the session
    /// refresh for seconds. One scan at a time -- two in parallel would read
    /// the same stretch twice.
    private func scanCost() {
        guard !scanning else { return }
        // No account discovered yet means nothing to scan: the first reload()
        // arrives in milliseconds and the scan joins the next tick.
        let roots = known.map { (id: $0.id, url: $0.projectsDir) }
        guard !roots.isEmpty else { return }
        scanning = true
        costQueue.async { [weak self] in
            guard let self = self else { return }
            let changed = self.scanner.scan(roots: roots)
            let snapshot = self.scanner.stats
            DispatchQueue.main.async {
                self.scanning = false
                if changed { self.cost = snapshot }
            }
        }
    }

    // MARK: Disk

    func reload() {
        // Read here, on main, and carried to the IO queue as values.
        let tags = Settings.shared.accountTags
        let names = Settings.shared.accountNames
        io.async { [weak self] in
            guard let self = self else { return }
            // One account scan per tick, and everything per account comes out
            // of it: which .claude.json to read, where the sessions are, which
            // org to filter in the history. Listing $HOME and parsing the
            // .claude.json files costs the same as the single read before.
            let scanned = Accounts.scan(tags: tags, names: names)
            let accounts = scanned.map(\.account)
            let loaded = self.readSessions(accounts)
            var files: [String: Usage] = [:]
            for account in accounts { files[account.id] = self.readUsageFile(account) }
            let history = PlanHistory.read(at: self.planHistoryJSON)

            DispatchQueue.main.async {
                self.sessions = loaded
                self.pulse.sync(with: self.headline)
                self.apply(scanned, files: files, history: history)
                self.publishUsage()
            }
        }
    }

    /// Stores what each account brought in this round.
    ///
    /// A rule for all three disk sources: a failed read does not erase a good
    /// number from the screen. The common case here is not even corruption --
    /// it is the native app not installed, or a config dir without a login --
    /// and in that case the snapshot stays empty forever, at no cost.
    private func apply(_ scanned: [(account: Account, snapshot: ClaudeConfig.Snapshot)],
                       files: [String: Usage],
                       history: PlanHistory.Series) {
        known = scanned.map(\.account)

        // An account that disappeared (config dir deleted, logged out) takes
        // what was stored for it along: without that the panel would hold an
        // orphan number, from an account that no longer exists, forever.
        let ids = Set(known.map(\.id))
        sources = sources.filter { ids.contains($0.key) }

        for (account, snapshot) in scanned {
            var s = sources[account.id] ?? Sources()
            if case .success(let u) = snapshot.usage { s.cache = u }
            if let u = historyUsage(for: account, in: history), u.at != nil { s.history = u }
            s.file = files[account.id] ?? Usage()
            sources[account.id] = s
        }
    }

    /// The native app series that belongs to this account.
    ///
    /// With no known org the account inherits no series. The exception is the
    /// default account with an old-format file, without an org stamp: there is
    /// no other account to confuse it with. Going without source 2 costs
    /// freshness -- taking the wrong account's series would cost the truth.
    private func historyUsage(for account: Account, in series: PlanHistory.Series) -> Usage? {
        if let org = account.org, let u = series.byOrg[org] { return u }
        if account.isDefault, series.byOrg.isEmpty { return series.legacy }
        return nil
    }

    private func readSessions(_ accounts: [Account]) -> [Session] {
        var loaded: [Session] = []
        let fm = FileManager.default

        for account in accounts {
            let files = (try? fm.contentsOfDirectory(at: account.sessionsDir,
                                                     includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                else { continue }

                // hook.py writes updated_at; statusline.py writes seen_at. Use the
                // larger one: a live session that renders the statusline but has
                // not hit Stop in 6h has an old updated_at and would be dropped
                // without this.
                let updatedAt = (obj["updated_at"] as? Double) ?? 0
                let seenAt = (obj["seen_at"] as? Double) ?? 0
                let stamp = max(updatedAt, seenAt)
                guard stamp > 0 else { continue }
                let updated = Date(timeIntervalSince1970: stamp)
                guard Date().timeIntervalSince(updated) < K.staleAfter else { continue }

                let id = obj["session_id"] as? String ?? file.lastPathComponent
                loaded.append(Session(
                    id: id,
                    project: obj["project"] as? String ?? "—",
                    state: SessionState(rawValue: obj["state"] as? String ?? "idle") ?? .idle,
                    label: obj["label"] as? String ?? "",
                    model: obj["model"] as? String ?? "",
                    contextPct: obj["context_pct"] as? Int,
                    updatedAt: updated,
                    // The transcript is only looked up in this account's
                    // projects/: that is where it is, and it limits the search
                    // to one tree instead of all of them.
                    title: titles.title(for: id, in: account.projectsDir),
                    cwd: obj["cwd"] as? String ?? "",
                    accountID: account.id,
                    accountTag: account.tag,
                    configDir: account.configDir
                ))
            }
        }
        loaded.sort { ($0.state.priority, $1.updatedAt) < ($1.state.priority, $0.updatedAt) }
        return loaded
    }

    private func readUsageFile(_ account: Account) -> Usage {
        var u = Usage()
        guard let data = try? Data(contentsOf: account.usageFile),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return u }

        u.source = .statusline
        u.at = Parse.date(obj["updated_at"])
        if let p = Parse.pct(obj["five_hour_pct"]) {
            u.fiveHour = Limit(pct: p,
                               resetsAt: Parse.date(obj["five_hour_resets_at"]),
                               severity: .fromPct(p))
        }
        if let p = Parse.pct(obj["seven_day_pct"]) {
            u.sevenDay = Limit(pct: p,
                               resetsAt: Parse.date(obj["seven_day_resets_at"]),
                               severity: .fromPct(p))
        }
        return u
    }

    /// Resolves each account's usage and publishes the list the panel draws.
    private func publishUsage() {
        accounts = known.map {
            AccountUsage(account: $0, usage: Store.merge(sources[$0.id] ?? Sources()))
        }
    }

    /// Picks the freshest of **one account's** four sources. Comparing by stamp,
    /// not by fixed priority, is what keeps the panel from ever going
    /// backwards: in the first second the disk cache wins, and as soon as the
    /// API answers it takes over.
    ///
    /// Then comes the patch: the source that usually wins on freshness -- the
    /// native app's history -- only has percentages. Publishing it raw would
    /// zero the reset countdown and erase the extra credits on every tick. So
    /// the winner owns the *usage number*, and the fields it cannot carry are
    /// inherited from the most recent snapshot that has them.
    private static func merge(_ s: Sources) -> Usage {
        let candidates = [s.cache, s.history, s.file].filter { $0.at != nil }
        guard var best = candidates.max(by: { ($0.at ?? .distantPast) < ($1.at ?? .distantPast) })
        else { return Usage() }

        let byFreshness = candidates.sorted {
            ($0.at ?? .distantPast) > ($1.at ?? .distantPast)
        }

        // resets_at is a schedule, not a measurement: inheriting it invents no
        // usage, it only keeps alive a date the winning source does not carry.
        //
        // But an expired date is not a schedule, it is debris -- and inheriting
        // one marks the winner as `rolledOver`, which erases the percentage from
        // the menu bar. That is how the robot ended up alone in the bar with
        // nothing going on: an idle machine, the statusline not rewriting
        // `usage.json` since Claude Code's last use, and the native app's
        // history -- fresh, with a good number -- wearing a `resets_at` from two
        // days ago. Prefer the freshest source *that still has a future date*;
        // if none does, publish without a countdown, which is the truth: known
        // usage, unknown schedule.
        //
        // An estimate (PlanHistory.inferReset) counts as absence here: if
        // someone has the real date, it wins. The inferred one only stays when
        // it is all there is.
        let now = Date()
        let exact = { (pick: (Usage) -> Limit?) -> Date? in
            byFreshness.compactMap { u -> Date? in
                guard let l = pick(u), !l.resetsAtIsEstimate else { return nil }
                return l.resetsAt
            }.first { $0 > now }
        }
        if best.fiveHour != nil, best.fiveHour?.resetsAt == nil || best.fiveHour?.resetsAtIsEstimate == true {
            if let d = exact({ $0.fiveHour }) {
                best.fiveHour?.resetsAt = d
                best.fiveHour?.resetsAtIsEstimate = false
            }
        }
        if best.sevenDay != nil, best.sevenDay?.resetsAt == nil || best.sevenDay?.resetsAtIsEstimate == true {
            if let d = exact({ $0.sevenDay }) {
                best.sevenDay?.resetsAt = d
                best.sevenDay?.resetsAtIsEstimate = false
            }
        }

        // Extra credits are only inherited when the winner's format does not
        // even have the field. If it *could* send it and did not, the silence
        // is the answer -- that is how extra_usage vanished when the monthly
        // cap was hit, and fishing the old value back would make the panel lie
        // about available credit.
        if best.extra == nil, !best.source.carriesExtra {
            best.extra = byFreshness.first(where: { $0.source.carriesExtra })?.extra
        }

        return best
    }

    // MARK: Usage via Claude Code (`claude -p /usage`)

    /// Is that account's schedule already resolved? Either there is a future
    /// countdown, or there is no running window to date.
    ///
    /// It serves a single condition -- silencing the poller -- and exists
    /// because silencing on the *number's* freshness ignored that the
    /// *schedule* could be missing.
    ///
    /// It continues f25ab6f: there, when no source had a valid date, the panel
    /// started publishing without a countdown instead of wearing an expired
    /// schedule, and PlanHistory.inferReset covered most of those cases by
    /// inferring the window. When even that fails, only the API has the date
    /// -- and it was silent.
    ///
    /// Measured on Sep 12, on an account that only lives in the VS Code
    /// extension: the statusline never runs (usage.json 40 days old), cache 56h
    /// old, history 6 min fresh without `resets_at`, and inferReset nil due to
    /// a 115 min gap in the series (native app closed). All four sources had a
    /// number and none had a schedule; the bar showed "100%" with no clock
    /// until someone opened the panel, because opening was the only path that
    /// already bypassed the savings (panelDidOpen forces).
    ///
    /// It does not become polling: whoever has no date only returns to the
    /// normal 300s pace with jitter, and the 429 backoff still sits above this.
    ///
    /// Zero usage counts as resolved, and that half also cost a measurement:
    /// at 0% the 5h window has not even started -- it anchors on the first use
    /// -- so there is no date to fetch, and the bar without a clock there is
    /// the truth. Without this clause, an idle machine (which sits at 0% for
    /// hours, all night) would go back to polling every 300s forever chasing a
    /// field nobody has. Seen while testing this very fix: the window rolled
    /// over in the middle of it and the API started being queried every
    /// cycle, with nothing to gain.
    private func countdownSettled(_ accountID: String) -> Bool {
        guard let five = accounts.first(where: { $0.id == accountID })?.usage.fiveHour
        else { return false }
        if five.pct == 0 { return true }
        guard let reset = five.resetsAt else { return false }
        return reset > Date()
    }

    /// `force` is the click: opening the panel or pressing Refresh bypasses the
    /// schedule and the savings below, but never a 429 (the caller decides
    /// that) nor a query already in flight.
    private func maybeFetchUsage(force: Bool = false) {
        guard !fetching, force || Date() >= nextAPIFetch else { return }

        // Savings, per account: if some passive source (native app history,
        // cache written by a session, statusline) is fresh AND the schedule is
        // resolved, running the CLI would improve no number -- it would only
        // raise the chance of a 429. Without a schedule there is still
        // something to fetch (see countdownSettled).
        let now = Date()
        let targets = known.filter { account in
            if force { return true }
            let s = sources[account.id]
            let freshest = [s?.history.at, s?.cache.at, s?.file.at].compactMap { $0 }.max()
            if let at = freshest, now.timeIntervalSince(at) < K.passiveFresh,
               countdownSettled(account.id) {
                return false
            }
            return true
        }
        guard !targets.isEmpty else {
            scheduleNextFetch(K.apiInterval)
            return
        }

        fetching = true
        cliQueue.async { [weak self] in
            // One account at a time: each run is a Claude Code process, and two
            // in parallel would only double the chance of a 429 on the same
            // endpoint.
            var results: [(String, ClaudeCLI.Result)] = []
            for account in targets {
                results.append((account.id, ClaudeCLI.refreshUsage(for: account)))
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.fetching = false
                var limited = false
                for (id, result) in results {
                    switch result {
                    case .ok:            self.usageStatus[id] = .ok
                    case .notFound:      self.usageStatus[id] = .cliNotFound
                    case .signedOut:     self.usageStatus[id] = .signedOut
                    case .failed(let w): self.usageStatus[id] = .failed(w)
                    case .rateLimited:   limited = true
                    }
                }
                if limited {
                    // A 429 here lasts tens of minutes and sends no
                    // Retry-After. A timid backoff only prolongs the punishment.
                    self.backoff = min(max(self.backoff * 2, K.apiBackoffFloor),
                                       K.apiBackoffCeiling)
                    self.scheduleNextFetch(self.backoff)
                    for (id, result) in results {
                        if case .rateLimited = result {
                            self.usageStatus[id] = .rateLimited(until: self.nextAPIFetch)
                        }
                    }
                } else {
                    self.backoff = K.apiInterval
                    self.scheduleNextFetch(K.apiInterval)
                }
                // The new number is in each account's .claude.json: reread.
                self.reload()
            }
        }
    }

    /// Jitter so we do not sync with Claude Code's own polling.
    private func scheduleNextFetch(_ interval: TimeInterval) {
        nextAPIFetch = Date().addingTimeInterval(interval + Double.random(in: -20...20))
    }

    private var rateLimited: Bool { usageStatus.values.contains { $0.isRateLimited } }

    /// "Refresh" button: an explicit request, so it queries even with a fresh
    /// source. Resets the backoff because whoever pressed it wants to retry.
    func refreshNow() {
        nextAPIFetch = .distantPast
        lastPanelFetch = Date()
        backoff = K.apiInterval
        reload()
        scanCost()
        maybeFetchUsage(force: true)
    }

    /// Called every time the panel opens.
    ///
    /// The moment you look is the only one worth spending a query on. Clicks
    /// are human paced, so this is not polling -- but the floor exists because
    /// opening and closing the panel three times in a row must not become three.
    ///
    /// A running 429 is respected: during the punishment the panel makes do
    /// with disk, which is exactly what the other sources exist for.
    func panelDidOpen() {
        reload()
        if rateLimited { return }
        guard Date().timeIntervalSince(lastPanelFetch) >= K.panelRefreshFloor else { return }
        lastPanelFetch = Date()
        nextAPIFetch = .distantPast
        maybeFetchUsage(force: true)
    }
}

// MARK: - Cost and tokens (local transcripts)

/// Anthropic list prices, in dollars per million tokens.
///
/// The four cache prices derive from the input price by fixed multipliers, so
/// only the base is written here -- a table with five columns per model would
/// drift without anyone noticing which cell went stale.
private enum Pricing {

    /// Cache write: 1.25x (5min TTL) and 2x (1h). Read: 0.1x.
    static let write5mMultiplier = 1.25
    static let write1hMultiplier = 2.0
    static let readMultiplier = 0.10

    static func base(for model: String) -> (input: Double, output: Double)? {
        let m = model.lowercased()
        if m.contains("fable") || m.contains("mythos") { return (10, 50) }
        if m.contains("opus") {
            // Opus 4.1 and earlier cost three times the current Opus.
            if m.contains("opus-4-1") || m.contains("opus-4-0") || m.contains("opus-3") {
                return (15, 75)
            }
            return (5, 25)
        }
        if m.contains("sonnet") {
            // Sonnet 5 is at launch pricing until 2026-08-31.
            if m.contains("sonnet-5"), Date() < Pricing.sonnet5IntroEnds { return (2, 10) }
            return (3, 15)
        }
        if m.contains("haiku") { return (1, 5) }
        return nil   // unknown model -> counts tokens, does not invent cost
    }

    private static let sonnet5IntroEnds = Date(timeIntervalSince1970: 1_788_134_400) // 2026-09-01

    static func cost(model: String, _ b: Bucket) -> Double? {
        guard let p = base(for: model) else { return nil }
        let dollars = b.input * p.input
            + b.write5m * p.input * write5mMultiplier
            + b.write1h * p.input * write1hMultiplier
            + b.read * p.input * readMultiplier
            + b.output * p.output
        return dollars / 1_000_000
    }
}

enum Money {
    /// In the menu bar every point of width counts, and an item that changes
    /// size pushes its neighbors -- so the format shrinks as the value grows.
    static func short(_ v: Double) -> String {
        if v <= 0 { return "$0" }
        if v < 10 { return String(format: "$%.2f", v) }
        if v < 1000 { return String(format: "$%.0f", v) }
        return String(format: "$%.1fk", v / 1000)
    }
    static func full(_ v: Double) -> String { String(format: "$%.2f", v) }
}

enum Tokens {
    static func short(_ v: Double) -> String {
        if v >= 1_000_000_000 { return String(format: "%.1fB", v / 1e9) }
        if v >= 1_000_000 { return String(format: "%.1fM", v / 1e6) }
        if v >= 1_000 { return String(format: "%.0fk", v / 1e3) }
        return String(format: "%.0f", v)
    }
}

/// Tokens of any slice (a day, a project, a model). Double instead of Int
/// because it adds millions of tokens and turns into fractional dollars --
/// converting at the end would lose a decimal place per sum.
struct Bucket {
    var input = 0.0
    var output = 0.0
    var write5m = 0.0
    var write1h = 0.0
    var read = 0.0
    var cost = 0.0

    var tokens: Double { input + output + write5m + write1h + read }

    static func += (lhs: inout Bucket, rhs: Bucket) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.write5m += rhs.write5m
        lhs.write1h += rhs.write1h
        lhs.read += rhs.read
        lhs.cost += rhs.cost
    }
}

/// Everything keyed by day. Any window (today, 7d, 30d) is a sum of days, and
/// project/model are nested inside the day for the same reason: without that,
/// a "cost per project over the last 7 days" would require reprocessing the
/// transcripts.
struct CostStats {
    var days: [String: Bucket] = [:]
    var projects: [String: [String: Bucket]] = [:]
    var models: [String: [String: Bucket]] = [:]
    /// The same per-day keying as the other two, with the account **id** as the
    /// key -- not the letter, which the machine's owner can rewrite at any time;
    /// the totals would be orphaned under the old key. Without this dimension
    /// the same project open in both accounts -- the common case for someone
    /// with two -- would add up to a single number with no owner.
    var accounts: [String: [String: Bucket]] = [:]

    /// Project and model per account (day -> account -> name). It is what lets
    /// the panel show the cost of the selected account only, or without the
    /// hidden ones, without losing the breakdown.
    var accountProjects: [String: [String: [String: Bucket]]] = [:]
    var accountModels: [String: [String: [String: Bucket]]] = [:]

    /// Models with no price in the table. The panel warns instead of showing a
    /// total that pretends to be complete.
    var unpriced: Set<String> = []
    var scanned = false
}

/// A slice ready for the screen.
struct CostReport {
    var total = Bucket()
    var byProject: [(name: String, bucket: Bucket)] = []
    var byModel: [(name: String, bucket: Bucket)] = []
    var byAccount: [(id: String, name: String, bucket: Bucket)] = []
    var daily: [Double] = []        // cost per day, oldest to newest
    var dailyTokens: [Double] = []  // tokens per day, oldest to newest
    var dailyDates: [Date] = []     // local calendar day, oldest to newest
    var partial = false
}

extension CostStats {
    /// `days` = 1 returns today only. `accountLabels` translates id -> letter
    /// when the slice is built; an id without a translation is left out,
    /// because an account that disappeared cannot be named on screen.
    func report(days windowDays: Int, accountLabels: [String: String] = [:],
                only: Set<String>? = nil) -> CostReport {
        let entries = CostStats.dayEntries(back: windowDays)
        var r = CostReport()
        var projects: [String: Bucket] = [:]
        var models: [String: Bucket] = [:]
        var accounts: [String: Bucket] = [:]

        for (key, date) in entries {
            r.dailyDates.append(date)
            guard let only = only else {
                let day = days[key] ?? Bucket()
                r.total += day
                r.daily.append(day.cost)
                r.dailyTokens.append(day.tokens)
                for (name, b) in self.projects[key] ?? [:] { projects[name, default: Bucket()] += b }
                for (name, b) in self.models[key] ?? [:] { models[name, default: Bucket()] += b }
                for (name, b) in self.accounts[key] ?? [:] { accounts[name, default: Bucket()] += b }
                continue
            }
            var day = Bucket()
            for (id, b) in self.accounts[key] ?? [:] where only.contains(id) {
                day += b
                accounts[id, default: Bucket()] += b
            }
            r.total += day
            r.daily.append(day.cost)
            r.dailyTokens.append(day.tokens)
            for (id, byName) in accountProjects[key] ?? [:] where only.contains(id) {
                for (name, b) in byName { projects[name, default: Bucket()] += b }
            }
            for (id, byName) in accountModels[key] ?? [:] where only.contains(id) {
                for (name, b) in byName { models[name, default: Bucket()] += b }
            }
        }

        r.byProject = projects.map { (name: $0.key, bucket: $0.value) }
            .sorted { $0.bucket.cost > $1.bucket.cost }
        r.byModel = models.map { (name: $0.key, bucket: $0.value) }
            .sorted { $0.bucket.cost > $1.bucket.cost }
        // By letter, not by cost: the account order is stable in the panel, and
        // a two-row list that reorders itself reads as data changing when all
        // that changed was the sum.
        r.byAccount = accounts.compactMap { id, bucket in
            accountLabels[id].map { (id: id, name: $0, bucket: bucket) }
        }.sorted { $0.name < $1.name }
        r.partial = !unpriced.isEmpty && models.keys.contains { unpriced.contains($0) }
        return r
    }

    /// Day keys and dates in chronological order, ending today.
    static func dayEntries(back count: Int) -> [(key: String, date: Date)] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return (0..<count).reversed().compactMap { offset in
            cal.date(byAdding: .day, value: -offset, to: today).map { (dayKey($0), $0) }
        }
    }

    /// Day keys in chronological order, ending today.
    static func dayKeys(back count: Int) -> [String] {
        dayEntries(back: count).map(\.key)
    }

    static func dayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// Reads the Claude Code transcripts (`~/.claude/projects/**/*.jsonl`).
///
/// Zero network and zero credentials: every assistant message already carries
/// the full `usage` and the project's `cwd`. It is the same source the well
/// known usage monitors use.
///
/// The files only grow at the end, so reading is by offset: the first pass
/// scans everything, the next ones read only the new bytes. Without that it
/// would be 300MB reparsed on every tick.
private enum Transcripts {

    struct Entry {
        let key: String       // message id + requestId, for deduplication
        let day: String
        let project: String
        let model: String
        /// Id of the account that owns the transcript. Comes from the config dir
        /// the file was read from -- the record itself does not say whose it is.
        let account: String
        let bucket: Bucket
    }

    struct Chunk {
        var entries: [Entry] = []
        var offset: UInt64 = 0
    }

    private static let blockSize = 512 * 1024
    private static let usageMarker = Data("\"usage\"".utf8)

    /// Reads from `offset` to the end, in blocks. Returns the new offset, which
    /// points at the end of the last *complete* line -- a half line means
    /// Claude Code is writing right now, and consuming it would lose the record.
    ///
    /// In blocks, not all at once, because the first scan goes through hundreds
    /// of MB: loading whole files left 200MB resident in an app that only shows
    /// a robot in the bar.
    ///
    /// And with `read(2)` instead of `FileHandle.read(upToCount:)`. Not purism
    /// -- measured on the same 317MB of transcripts: FileHandle peaked at 329MB
    /// and 1.81s; POSIX did 8.7MB and 0.11s. FileHandle holds on to everything
    /// it read.
    static func read(_ url: URL, from offset: UInt64, account: String) -> Chunk? {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        guard lseek(descriptor, off_t(offset), SEEK_SET) >= 0 else { return nil }

        var chunk = Chunk(entries: [], offset: offset)
        var block = [UInt8](repeating: 0, count: blockSize)
        var carry = Data()   // leftover from the previous block: a line cut in half

        while true {
            let count = block.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, blockSize)
            }
            if count <= 0 { break }

            var buffer = carry
            buffer.append(contentsOf: block[0..<count])
            carry = Data()

            // JSONSerialization returns autoreleased Foundation objects.
            // Without a pool per block they stay alive until the end of the
            // whole scan -- measured: 110MB peak versus 39MB.
            autoreleasepool {
                var start = buffer.startIndex
                while let newline = buffer[start...].firstIndex(of: 0x0A) {
                    let line = buffer[start..<newline]
                    chunk.offset += UInt64(line.count + 1)
                    if let entry = parse(line, account: account) { chunk.entries.append(entry) }
                    start = buffer.index(after: newline)
                }
                carry = Data(buffer[start...])
            }
            // `carry` (set inside the pool) is what was left without a \n: it
            // may be a line cut by the block or a write in progress -- only the
            // next block tells which.
        }

        // `carry` is left out on purpose: it is the incomplete line, and
        // `offset` did not move past it.
        return chunk
    }

    private static func parse(_ line: Data, account: String) -> Entry? {
        // Byte filter before JSON: the vast majority of lines are user input
        // with no usage at all.
        guard line.range(of: usageMarker) != nil,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let model = message["model"] as? String,
              // "<synthetic>" is a message made up by the CLI itself: no cost.
              model != "<synthetic>",
              let stamp = obj["timestamp"] as? String,
              let date = Parse.date(stamp)
        else { return nil }

        func num(_ key: String, _ dict: [String: Any]) -> Double {
            (dict[key] as? NSNumber)?.doubleValue ?? 0
        }

        var b = Bucket()
        b.input = num("input_tokens", usage)
        b.output = num("output_tokens", usage)
        b.read = num("cache_read_input_tokens", usage)

        // The cache write TTL changes the price by 60%. When the breakdown
        // exists we use it; otherwise everything falls into 5min, the API default.
        if let detail = usage["cache_creation"] as? [String: Any] {
            b.write5m = num("ephemeral_5m_input_tokens", detail)
            b.write1h = num("ephemeral_1h_input_tokens", detail)
        } else {
            b.write5m = num("cache_creation_input_tokens", usage)
        }

        b.cost = Pricing.cost(model: model, b) ?? 0

        let cwd = obj["cwd"] as? String ?? ""
        let project = cwd.isEmpty ? "—" : URL(fileURLWithPath: cwd).lastPathComponent
        let id = message["id"] as? String ?? obj["uuid"] as? String ?? UUID().uuidString
        let request = obj["requestId"] as? String ?? ""

        return Entry(key: "\(id)|\(request)", day: CostStats.dayKey(date),
                     project: project, model: model, account: account, bucket: b)
    }
}

extension Transcripts {

    /// A session's transcript is `<uuid>.jsonl` inside the project folder.
    /// Searching by name instead of rebuilding the path from `cwd` is on
    /// purpose: the folder encoding is lossy ("My Café App" becomes
    /// "-Users-...-My-Caf--App") and cannot be undone. The UUID is unique.
    ///
    /// The search stays in the session account's `projects/`: that is where the
    /// file is, and scanning the other accounts' trees would be looking where
    /// it cannot be.
    static func transcript(sessionID: String, in root: URL) -> URL? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root,
                                                     includingPropertiesForKeys: nil) else { return nil }
        for dir in dirs {
            let candidate = dir.appendingPathComponent("\(sessionID).jsonl")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static let userMarker = Data("\"type\":\"user\"".utf8)
    private static let aiTitleMarker = Data("\"type\":\"ai-title\"".utf8)

    /// Cap for the head scan. The first message is usually in the first KB, but
    /// a conversation that starts with a pasted screenshot pushes it past a fat
    /// base64 -- 4MB covers that without scanning a 30MB transcript.
    private static let titleScanCap = 4 * 1024 * 1024

    /// Tail window. Claude Code rewrites the `ai-title` line almost every turn,
    /// so any recent piece of the file has one.
    private static let tailWindow = 256 * 1024

    /// The conversation title, in order of precedence:
    ///
    ///  1. The most recent `ai-title` -- the same text the editor tab shows.
    ///     Read from the **tail**, not the head: the title is regenerated as the
    ///     conversation goes on, and the two versions diverge. Seen in a real
    ///     transcript: at the start "Fix product approval...", at the end "Fix
    ///     product rejection...". The one at the end is what the tab shows.
    ///  2. The `ai-title` from the start, if the tail has none.
    ///  3. The user's first message, for transcripts with no title at all.
    static func conversationTitle(sessionID: String, in root: URL) -> String? {
        guard let url = transcript(sessionID: sessionID, in: root) else { return nil }
        if let recent = tailAITitle(url) { return recent }
        return headTitle(url)
    }

    /// Reads only the end of the file. Constant cost, regardless of size.
    private static func tailAITitle(_ url: URL) -> String? {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }

        let size = lseek(descriptor, 0, SEEK_END)
        guard size > 0 else { return nil }
        let from = max(0, size - off_t(tailWindow))
        guard lseek(descriptor, from, SEEK_SET) >= 0 else { return nil }

        var data = Data()
        var block = [UInt8](repeating: 0, count: blockSize)
        while true {
            let count = block.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, blockSize)
            }
            if count <= 0 { break }
            data.append(contentsOf: block[0..<count])
        }

        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        // If the read started mid-file, the first "line" is the tail of a
        // previous line -- invalid JSON, but dropping it is more honest than
        // letting the parser swallow the error.
        if from > 0, !lines.isEmpty { lines.removeFirst() }

        for line in lines.reversed() {
            if let title = aiTitle(line) { return title }
        }
        return nil
    }

    /// Head scan: takes the first `ai-title` and, failing that, the user's
    /// first message. It keeps going until it finds an AI title because that
    /// is worth more than the message, and comes after it in the file.
    private static func headTitle(_ url: URL) -> String? {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }

        var block = [UInt8](repeating: 0, count: blockSize)
        var carry = Data()
        var consumed = 0
        var firstUser: String?

        while consumed < titleScanCap {
            let count = block.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, blockSize)
            }
            if count <= 0 { break }
            consumed += count

            var ai: String?
            autoreleasepool {
                var buffer = carry
                buffer.append(contentsOf: block[0..<count])
                var start = buffer.startIndex
                while let newline = buffer[start...].firstIndex(of: 0x0A) {
                    let line = buffer[start..<newline]
                    if ai == nil { ai = aiTitle(line) }
                    if firstUser == nil { firstUser = userText(line) }
                    start = buffer.index(after: newline)
                }
                carry = Data(buffer[start...])
            }
            if let ai = ai { return ai }
        }
        return firstUser
    }

    private static func aiTitle(_ line: Data) -> String? {
        guard line.range(of: aiTitleMarker) != nil,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "ai-title"
        else { return nil }
        return nonEmpty(obj["aiTitle"] as? String ?? "")
    }

    private static func userText(_ line: Data) -> String? {
        guard line.range(of: userMarker) != nil,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "user",
              // Sidechain is a subagent turn: not what you typed.
              (obj["isSidechain"] as? Bool) != true,
              let message = obj["message"] as? [String: Any]
        else { return nil }

        if let text = message["content"] as? String { return nonEmpty(text) }
        guard let blocks = message["content"] as? [[String: Any]] else { return nil }
        for block in blocks where block["type"] as? String == "text" {
            if let text = nonEmpty(block["text"] as? String ?? "") { return text }
        }
        // A conversation that starts with only an image or attachment: no text to title.
        return nil
    }

    private static let entrypointMarker = Data("\"entrypoint\":".utf8)

    /// Where the session was opened from: `claude-vscode`, `claude-desktop`, `cli`.
    ///
    /// Claude Code stamps this on every user message. It is the only data that
    /// separates two sessions of the *same* project open on different
    /// surfaces: in the process tree they are twins -- same cwd, same binary
    /// name -- and matching by cwd would focus the other one's window.
    ///
    /// Head scan, with the same cap as the title: the stamp is on the first
    /// message, and does not change for the rest of the conversation.
    static func entrypoint(sessionID: String, in root: URL) -> String? {
        guard let url = transcript(sessionID: sessionID, in: root) else { return nil }
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }

        var block = [UInt8](repeating: 0, count: blockSize)
        var carry = Data()
        var consumed = 0

        while consumed < titleScanCap {
            let count = block.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, blockSize)
            }
            if count <= 0 { break }
            consumed += count

            var found: String?
            autoreleasepool {
                var buffer = carry
                buffer.append(contentsOf: block[0..<count])
                var start = buffer.startIndex
                while let newline = buffer[start...].firstIndex(of: 0x0A) {
                    let line = buffer[start..<newline]
                    if found == nil, line.range(of: entrypointMarker) != nil,
                       let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        found = nonEmpty(obj["entrypoint"] as? String ?? "")
                    }
                    start = buffer.index(after: newline)
                }
                carry = Data(buffer[start...])
            }
            if let found { return found }
        }
        return nil
    }

    private static func nonEmpty(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The conversation title -- the same text the editor tab shows.
///
/// It comes from the transcript's `ai-title` line, which Claude Code rewrites
/// as the conversation goes on. Present in 262 of 284 transcripts measured;
/// the 22 without it fall back to the user's first message.
final class SessionTitles {
    private struct Cached {
        var title: String?
        var checkedAt: Date
    }
    private var cache: [String: Cached] = [:]

    /// The title is not fixed: it is regenerated as the conversation changes
    /// subject, so the cache expires instead of freezing the first one it saw.
    private let refresh: TimeInterval = 60
    /// Shorter for sessions without a title yet: a brand new session has no
    /// transcript on disk, and without retrying it would show the folder forever.
    private let retry: TimeInterval = 20

    func title(for sessionID: String, in root: URL) -> String? {
        if let cached = cache[sessionID] {
            let window = cached.title == nil ? retry : refresh
            if Date().timeIntervalSince(cached.checkedAt) < window { return cached.title }
        }
        let title = Transcripts.conversationTitle(sessionID: sessionID, in: root)
            .map { SessionTitles.condense($0) }
        cache[sessionID] = Cached(title: title, checkedAt: Date())
        return title
    }

    /// A single line, cut at a word boundary. The raw text comes with line
    /// breaks and whole paragraphs; dropping that in the list would eat the panel.
    static func condense(_ raw: String, limit: Int = 72) -> String {
        let flat = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard flat.count > limit else { return flat }
        let cut = flat.prefix(limit)
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > limit / 2 {
            return cut[cut.startIndex..<space] + "…"
        }
        return cut + "…"
    }
}

/// Brings the window hosting the session to the front.
///
/// The whole chain starts from that session's Claude Code process: its parent
/// is the extension host, one per editor *window* -- and the port that host
/// listens on names the `<port>.lock` that says which folder the window has
/// open. Opening that folder with the editor makes it focus that window,
/// without creating any.
///
/// Asking for any other path would be worse than asking for nothing: the
/// editor only reuses a window when the path is *exactly* its root, and when
/// it does not match it opens a new window, unrelated to the session. So,
/// without a confirmed root, the app only activates the editor.
///
/// A session open in the native Claude app stops at the first step of that
/// chain: it has no extension host, writes no lock, and the app does not open
/// folders. We can tell which app hosts it -- and the click brings it to the
/// front --, but not which window. Going further would need the Accessibility
/// API, whose permission is tied to the code signature: with this app signed
/// ad hoc, it would drop on every rebuild.
enum Reveal {

    /// The `entrypoint` the transcript stamps when the session was born in the native app.
    private static let desktopEntrypoint = "claude-desktop"

    /// Finding the window costs ~200 ms of `ps` and `lsof`. Measured: on the
    /// main thread that is a visible stutter in the panel, so the search leaves
    /// the main queue and only the result comes back to it.
    static func session(_ session: Session) {
        DispatchQueue.global(qos: .userInitiated).async {
            let table = processTable()
            // Which side to search. Without this, a native app session would
            // match by cwd the editor process that has the same folder open --
            // and the click would focus the wrong window, of another session.
            let desktop = Transcripts.entrypoint(sessionID: session.id,
                                                 in: session.configDir.appendingPathComponent("projects"))
                == desktopEntrypoint
            let process = hostProcess(for: session, desktop: desktop, table)
            // The app comes from *that* session's process. With VS Code and
            // Cursor open at the same time, the first one in the list would be
            // another session's -- and opening the root in the wrong app opens
            // a new window there.
            let host = process.flatMap { editorBundle(hosting: $0.host, table) }
                ?? anyHost(table, desktop: desktop)
            // A native app session has no per-folder window: no lock describes
            // it, and sending a folder to the Claude app focuses nothing.
            // Without a root, the click only brings the app to the front --
            // as far as one can go without the Accessibility API.
            let root = (host == nil || desktop)
                ? nil : windowRoot(for: session, process, table)
            DispatchQueue.main.async { focus(session, host: host, root: root) }
        }
    }

    private static func focus(_ session: Session, host: URL?, root: URL?) {
        guard let host else {
            // A terminal session, or the app is closed: no window to focus.
            // Revealing the folder is honest; opening an editor at random is not.
            guard !session.cwd.isEmpty,
                  FileManager.default.fileExists(atPath: session.cwd) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.cwd)])
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        guard let root else {
            // Session already ended, a folder no window has open, or the native
            // app: fall back to the last used window instead of risking a new one.
            NSWorkspace.shared.openApplication(at: host, configuration: config,
                                               completionHandler: nil)
            return
        }
        NSWorkspace.shared.open([root], withApplicationAt: host,
                                configuration: config, completionHandler: nil)
    }

    /// A Claude Code process and whoever hosts it.
    private struct Proc {
        let pid: Int
        /// The parent: the window's extension host, or the helper the Claude app
        /// launches the binary with. Either way it is the path to the bundle.
        let host: Int
        let command: String
        /// A native Claude app session, not an editor one. Changes what can be
        /// focused: the app does not open folders, so there is no window to
        /// target -- only the app.
        let desktop: Bool
    }

    /// One `ps` pass, shared by everything else.
    private struct Table {
        /// pid -> command line. Only to climb from the host up to the `.app` bundle.
        var commands: [Int: String] = [:]
        /// The Claude Code processes, with each one's host.
        var sessions: [Proc] = []
    }

    private static func processTable() -> Table {
        var table = Table()
        guard let listing = run("/bin/ps", ["-Ao", "pid=,ppid=,command="]) else { return table }
        for line in listing.split(separator: "\n") {
            let fields = line.trimmingCharacters(in: .whitespaces)
                .split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int(fields[0]), let ppid = Int(fields[1]) else { continue }
            let command = String(fields[2])
            table.commands[pid] = command
            if command.contains("/extensions/anthropic.claude-code") {
                table.sessions.append(Proc(pid: pid, host: ppid, command: command, desktop: false))
            } else if command.contains("/claude-code/"),
                      command.contains("/claude.app/Contents/MacOS/claude") {
                // The Claude app does not embed Claude Code: it keeps the binary
                // in ~/Library/Application Support/Claude/claude-code/<version>/
                // and launches it through a helper inside its own bundle -- which
                // is why the editor marker never matched these sessions.
                table.sessions.append(Proc(pid: pid, host: ppid, command: command, desktop: true))
            }
        }
        // That helper repeats the binary's whole command line as an argument,
        // so it matches the same marker and joins the list as if it were a
        // session. Whoever is the parent of another listed process is a
        // wrapper: the child is the session.
        let wrappers = Set(table.sessions.filter(\.desktop).map(\.host))
        table.sessions.removeAll { $0.desktop && wrappers.contains($0.pid) }
        return table
    }

    /// Climbs from the extension host up to the `.app` bundle that contains it.
    ///
    /// No table of editor names: the process path already says which app it
    /// is, so VS Code, Cursor, Windsurf or any fork work without the app
    /// having to know them.
    private static func editorBundle(hosting host: Int, _ table: Table) -> URL? {
        guard let command = table.commands[host],
              let marker = command.range(of: ".app/Contents/") else { return nil }
        // First occurrence: in ".../Visual Studio Code.app/Contents/
        // Frameworks/Code Helper (Plugin).app/..." this gives the outer bundle.
        let bundle = String(command[command.startIndex..<marker.lowerBound]) + ".app"
        guard FileManager.default.fileExists(atPath: bundle) else { return nil }
        return URL(fileURLWithPath: bundle)
    }

    /// Any app on the same side with Claude Code running. Only for when the
    /// session has no process anymore: then there is nothing to focus, and the
    /// click becomes "bring the app to the front". Always on the same side:
    /// falling back to the editor because the native app session ended would
    /// switch windows without warning.
    private static func anyHost(_ table: Table, desktop: Bool) -> URL? {
        table.sessions.lazy.filter { $0.desktop == desktop }
            .compactMap { editorBundle(hosting: $0.host, table) }.first
    }

    /// The folder that session's window has open -- or nil, if it cannot be
    /// asserted. Nil is a legitimate result: better to activate the editor
    /// than guess a path and get a new window.
    private static func windowRoot(for session: Session,
                                   _ process: Proc?,
                                   _ table: Table) -> URL? {
        if let host = process?.host, let port = listeningPort(of: host),
           let folders = folders(inLock: lock(port: port, in: session.configDir)), !folders.isEmpty {
            // Here the window is already right: any of its roots focuses it.
            // The one containing the cwd is preferred; with none (multi-root),
            // the first, which is the root the editor names the window after.
            let root = containing(session.cwd, in: folders) ?? folders[0]
            return URL(fileURLWithPath: root)
        }
        // A host without a live port: happens when the window reloads the
        // extension and the old lock ages before the new one comes up. Falling
        // back to the roots of *all* windows still respects the rule that
        // matters -- only a known window root is opened, never a loose path.
        // Without containing the cwd, though, there is nothing to infer: here
        // the first root would be another project's window, so nil is the
        // answer.
        guard let root = containing(session.cwd, in: openWindowRoots(in: session.configDir))
        else { return nil }
        return URL(fileURLWithPath: root)
    }

    /// The root that contains that `cwd`, if any. A tie between nested ones
    /// goes to the most specific, so a nested workspace does not become the
    /// wrong root.
    private static func containing(_ cwd: String, in folders: [String]) -> String? {
        guard !cwd.isEmpty else { return nil }
        let cwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        var best: (folder: String, depth: Int)?
        for folder in folders {
            let root = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
            // A *component* prefix: "/a/b" covers "/a/b/c", never "/a/bc".
            guard cwd == root || cwd.hasPrefix(root + "/") else { continue }
            if best == nil || root.count > best!.depth { best = (folder, root.count) }
        }
        return best?.folder
    }

    /// Roots of all windows with Claude Code **of that account**, read from the
    /// locks on disk.
    private static func openWindowRoots(in configDir: URL) -> [String] {
        let dir = configDir.appendingPathComponent("ide")
        let locks = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return locks.filter { $0.pathExtension == "lock" }
            .flatMap { folders(inLock: $0) ?? [] }
    }

    /// Finds that session's Claude Code process.
    ///
    /// `--resume=<id>` is exact, but only exists for a resumed conversation; a
    /// new conversation does not carry the id anywhere in the command line.
    /// Then the criterion is the process's `cwd`, which matches the session
    /// with the window even when the cwd is not its root -- exactly the case
    /// the path matching got wrong.
    ///
    /// The search is already restricted to one side (editor or native app):
    /// the cwd alone does not tell apart two surfaces with the same project
    /// open, and the native app's binary does not even carry `--resume`.
    private static func hostProcess(for session: Session, desktop: Bool, _ table: Table) -> Proc? {
        let candidates = table.sessions.filter { $0.desktop == desktop }
        if let exact = candidates.first(where: { $0.command.contains("--resume=" + session.id) }) {
            return exact
        }
        guard !session.cwd.isEmpty, !candidates.isEmpty else { return nil }
        let target = URL(fileURLWithPath: session.cwd).resolvingSymlinksInPath().path
        let cwds = workingDirectories(of: candidates.map { $0.pid })
        return candidates.first { cwds[$0.pid] == target }
    }

    /// The `cwd` of each pid, in a single call. `-F` is `lsof`'s stable format:
    /// one line per field, prefixed by the field letter (`p` pid, `n` name).
    private static func workingDirectories(of pids: [Int]) -> [Int: String] {
        let list = pids.map(String.init).joined(separator: ",")
        guard let out = run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-Fn", "-p", list]) else { return [:] }
        var result: [Int: String] = [:]
        var current: Int?
        for line in out.split(separator: "\n") {
            if line.hasPrefix("p") { current = Int(line.dropFirst()) }
            else if line.hasPrefix("n"), let pid = current {
                result[pid] = URL(fileURLWithPath: String(line.dropFirst()))
                    .resolvingSymlinksInPath().path
            }
        }
        return result
    }

    /// The TCP port the extension host listens on. It is the name of that window's lock.
    private static func listeningPort(of pid: Int) -> String? {
        guard let out = run("/usr/sbin/lsof",
                            ["-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN", "-nP", "-Fn"]) else { return nil }
        for line in out.split(separator: "\n") where line.hasPrefix("n") {
            if let colon = line.lastIndex(of: ":") {
                let port = line[line.index(after: colon)...]
                if !port.isEmpty, Int(port) != nil { return String(port) }
            }
        }
        return nil
    }

    /// `<config dir>/ide/<port>.lock` -- the session account's, not the
    /// default's. Each Claude Code account writes its locks inside its own
    /// config dir; looking in the wrong place would find nothing, or would find
    /// the window of another account's session.
    private static func lock(port: String, in configDir: URL) -> URL {
        configDir.appendingPathComponent("ide/\(port).lock")
    }

    /// Reads `~/.claude/ide/<port>.lock`, which the Claude Code integration
    /// writes with the window's `workspaceFolders`. A file already on disk;
    /// only that field is read -- nothing here opens the connection the lock
    /// announces nor touches the `authToken` it carries.
    private static func folders(inLock lock: URL) -> [String]? {
        guard let data = try? Data(contentsOf: lock),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let folders = obj["workspaceFolders"] as? [String] else { return nil }
        return folders
    }

    private static func run(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Accumulates the transcripts. Lives on the Store's IO queue; nothing here touches main.
private final class CostScanner {
    private var cursors: [String: UInt64] = [:]
    private var seen = Set<String>()
    private(set) var stats = CostStats()

    /// Ignores files untouched for more than 35 days: the largest window the
    /// panel shows is 30, and without this cutoff the first pass would scan
    /// the machine's whole history.
    private let horizon: TimeInterval = 60 * 60 * 24 * 35

    /// Scans each account's `projects/`. `true` if something changed -- only
    /// then is it worth republishing to the UI.
    ///
    /// The cursors are keyed by absolute path, so two accounts never compete
    /// for the same one: adding a new account is additive, and the incremental
    /// read of the existing ones continues where it stopped.
    @discardableResult
    func scan(roots: [(id: String, url: URL)]) -> Bool {
        let fm = FileManager.default
        var changed = false
        let cutoff = Date().addingTimeInterval(-horizon)

        for root in roots {
            guard let walker = fm.enumerator(at: root.url,
                                             includingPropertiesForKeys: [.contentModificationDateKey,
                                                                          .fileSizeKey],
                                             options: [.skipsHiddenFiles]) else { continue }

            for case let url as URL in walker where url.pathExtension == "jsonl" {
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                guard let modified = values?.contentModificationDate, modified > cutoff else { continue }
                let size = UInt64(values?.fileSize ?? 0)
                let path = url.path
                var offset = cursors[path] ?? 0

                // The file shrank: it was rewritten, not appended. Start over.
                if size < offset { offset = 0 }
                guard size > offset else { continue }

                guard let chunk = Transcripts.read(url, from: offset, account: root.id) else { continue }
                cursors[path] = chunk.offset
                for entry in chunk.entries where seen.insert(entry.key).inserted {
                    stats.days[entry.day, default: Bucket()] += entry.bucket
                    stats.projects[entry.day, default: [:]][entry.project, default: Bucket()] += entry.bucket
                    stats.models[entry.day, default: [:]][entry.model, default: Bucket()] += entry.bucket
                    stats.accounts[entry.day, default: [:]][entry.account, default: Bucket()] += entry.bucket
                    stats.accountProjects[entry.day, default: [:]][entry.account, default: [:]][entry.project, default: Bucket()] += entry.bucket
                    stats.accountModels[entry.day, default: [:]][entry.account, default: [:]][entry.model, default: Bucket()] += entry.bucket
                    if Pricing.base(for: entry.model) == nil { stats.unpriced.insert(entry.model) }
                    changed = true
                }
            }
        }

        if !stats.scanned {
            stats.scanned = true
            changed = true
        }
        return changed
    }
}

// MARK: - Preferences

/// Display mode of the menu bar item.
enum BarMode: String, CaseIterable, Identifiable {
    case iconOnly, percent, resetTimer, percentAndReset, costToday

    var id: String { rawValue }

    var label: String {
        switch self {
        case .iconOnly:        return "Robot only"
        case .percent:         return "5h session usage"
        case .resetTimer:      return "Time until reset"
        case .percentAndReset: return "Usage + reset timer"
        case .costToday:       return "Today's cost"
        }
    }
}

/// How the menu bar signals a high limit.
///
/// The problem is that the background there is the wallpaper, not a
/// controlled surface: colored text depends on luck with whatever is behind
/// it. `.badge` solves it by bringing its own background -- it is the only one
/// that guarantees contrast over any wallpaper, and that is why it is the
/// default.
enum BarEmphasis: String, CaseIterable, Identifiable {
    case badge, tint, plain

    var id: String { rawValue }

    var label: String {
        switch self {
        case .badge: return "Highlight: badge"
        case .tint:  return "Highlight: colored number"
        case .plain: return "Highlight: none"
        }
    }
}

/// The only thing this provider writes to disk, and not in `~/.claude`:
/// UserDefaults (in AIStatus, the io.github.mbcfranco.aistatus.claude suite).
/// Display preferences must survive a relaunch; nothing else is persisted, and
/// none of these keys touch usage data or credentials.
final class Settings: ObservableObject {
    static let shared = Settings()
    #if EMBEDDED
    // Inside the unified app (AIStatus) each provider keeps its preferences in
    // its own domain, without colliding with the others.
    private let store = UserDefaults(suiteName: "io.github.mbcfranco.aistatus.claude") ?? .standard
    #else
    private let store = UserDefaults.standard
    #endif

    @Published var barMode: BarMode {
        didSet { store.set(barMode.rawValue, forKey: "barMode") }
    }
    /// Which account the menu bar shows: the active session's, both stacked, or
    /// a pinned one. Stored as a String because the "pinned" value is an
    /// account id -- which only exists at runtime and does not fit an enum.
    @Published var barAccount: String {
        didSet { store.set(barAccount, forKey: "barAccount") }
    }

    /// How a high limit shows in the menu bar. See BarEmphasis.
    @Published var barEmphasis: BarEmphasis {
        didSet { store.set(barEmphasis.rawValue, forKey: "barEmphasis") }
    }

    /// Letter and name the machine's owner gave each account, by id.
    ///
    /// "P" and "E" are only the positional default (primary, extra) -- they
    /// suit someone with one personal account and one work account and nobody
    /// else. Someone with two client accounts, or three, needs to write their
    /// own legend.
    @Published var accountTags: [String: String] {
        didSet { store.set(accountTags, forKey: "accountTags") }
    }
    @Published var accountNames: [String: String] {
        didSet { store.set(accountNames, forKey: "accountNames") }
    }

    /// Inline rename (same as the Gemini provider): the name only. Empty goes back to the e-mail.
    func setName(_ name: String, for id: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { accountNames.removeValue(forKey: id) } else { accountNames[id] = name }
    }

    /// The account the panel shows (id). Nil = "All". It is saved: it survives
    /// closing the panel and restarting the app.
    @Published var selectedAccount: String? {
        didSet { store.set(selectedAccount, forKey: "selectedAccount") }
    }

    /// Hidden accounts (ids). They disappear from the panel, bar, sessions and cost.
    @Published var hiddenAccounts: Set<String> {
        didSet { store.set(Array(hiddenAccounts).sorted(), forKey: "hiddenAccounts") }
    }

    func isHidden(_ id: String) -> Bool { hiddenAccounts.contains(id) }

    /// Hiding the selected account itself takes the panel back to "All".
    func setHidden(_ hidden: Bool, for id: String) {
        if hidden {
            hiddenAccounts.insert(id)
            if selectedAccount == id { selectedAccount = nil }
        } else {
            hiddenAccounts.remove(id)
        }
    }

    @Published var costWindow: Int {
        didSet { store.set(costWindow, forKey: "costWindow") }
    }
    @Published var listHeight: Double {
        didSet { store.set(listHeight, forKey: "listHeight") }
    }
    /// On by default, but it can be turned off: moving the icon costs ~2.6% CPU
    /// while Claude works, and on a laptop that is battery. Whoever prefers a
    /// still bar should not have to edit code.
    @Published var animateIcon: Bool {
        didSet { store.set(animateIcon, forKey: "animateIcon") }
    }

    /// Follows the account of the session the robot is describing. The default:
    /// with two accounts, the one you are using right now is almost always the
    /// one you want to see.
    static let barAccountActive = "active"
    /// Both accounts, one above the other, in a smaller font.
    static let barAccountBoth = "both"

    static let minListHeight: Double = 70
    static let maxListHeight: Double = 420

    private init() {
        // The fallback also covers the migration: whoever had "percentAndCount"
        // saved -- the old default -- lands on `.percent`, which is what that
        // mode became when the count left the bar.
        barMode = BarMode(rawValue: store.string(forKey: "barMode") ?? "") ?? .percent
        barAccount = store.string(forKey: "barAccount") ?? Settings.barAccountActive
        barEmphasis = BarEmphasis(rawValue: store.string(forKey: "barEmphasis") ?? "") ?? .badge
        accountTags = store.dictionary(forKey: "accountTags") as? [String: String] ?? [:]
        accountNames = store.dictionary(forKey: "accountNames") as? [String: String] ?? [:]
        selectedAccount = store.string(forKey: "selectedAccount")
        hiddenAccounts = Set(store.stringArray(forKey: "hiddenAccounts") ?? [])
        costWindow = store.object(forKey: "costWindow") as? Int ?? 7
        let saved = store.object(forKey: "listHeight") as? Double ?? 130
        listHeight = min(max(saved, Settings.minListHeight), Settings.maxListHeight)
        animateIcon = store.object(forKey: "animateIcon") as? Bool ?? true
    }
}

// MARK: - Menu bar icon

/// Icon redraw cadence. It lives outside the Store on purpose: the panel does
/// not need to re-render ten times a second just because the robot is moving.
final class Pulse: ObservableObject {
    /// Seconds since the animation started. All motion derives from this, not
    /// from a frame counter -- so a late tick shifts the phase instead of
    /// stuttering the motion.
    @Published private(set) var phase: Double = 0

    private var timer: Timer?
    private var startedAt = Date()
    private var interval: TimeInterval = 0

    /// 2fps, not the 10 the animation would ask for.
    ///
    /// It is not savings by estimate: measured on this machine, each frame per
    /// second of the item costs ~1% **continuous** CPU, and the bottleneck is
    /// the menu bar itself, not SwiftUI -- a raw NSStatusItem at 10fps gave
    /// 7.6% versus 10.9% for MenuBarExtra, so switching architecture would buy
    /// nothing. At 10fps that would be 10% CPU for the hours Claude works.
    ///
    /// At 2fps the motion has to be discrete (see drawRobot): a sine wave
    /// sampled that slowly reads as a tremor, a four-pose cycle reads as
    /// intent.
    func sync(with state: SessionState) {
        var wanted: TimeInterval = 0
        if Settings.shared.animateIcon {
            switch state {
            case .working, .waiting: wanted = 0.5
            case .done, .idle: wanted = 0
            }
        }
        // Compare the interval, not the state: that way turning the animation
        // off in the preferences also stops the timer, without a separate path.
        guard wanted != interval else { return }
        interval = wanted

        timer?.invalidate()
        timer = nil
        guard interval > 0 else {
            if phase != 0 { phase = 0 }
            return
        }

        startedAt = Date()
        phase = 0
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.phase = Date().timeIntervalSince(self.startedAt)
        }
        // .common for the same reason as the Store's timer: in .default mode
        // the animation would freeze while the panel is open.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    deinit { timer?.invalidate() }
}

/// What shows in the menu bar is an NSImage drawn here, not a SwiftUI `HStack`.
///
/// The reason is alignment. The `MenuBarExtra` label is laid out by SwiftUI
/// with its own font metrics: the symbol and the text get different line
/// heights and the whole thing sits a few points off its neighbors' axis,
/// which are NSImages centered by AppKit. Handing over a ready NSImage of fixed
/// height (18pt, the menu bar item standard), AppKit does the centering again
/// -- the same math everyone does.
enum MenuIcon {
    /// Item height. 18pt is the standard: it fits the classic 22pt menu bar and
    /// the 24pt of notched screens without being clipped or rescaled.
    static let height: CGFloat = 18
    private static let robotWidth: CGFloat = 14
    private static let gap: CGFloat = 4.5
    /// Breathing room between the text and the badge edge.
    private static let badgePadding: CGFloat = 3.5

    /// Monospaced digits so the percentage does not change width on every
    /// percentage point -- the whole item would jitter in the menu bar.
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    /// Font of the two lines in "both" mode. 12pt does not fit twice in 18pt of
    /// height -- two such lines need 24pt and would be clipped by the bar.
    /// 8.5pt semibold fits with 1pt to spare and stays readable: the weight
    /// makes up for the size, the same trick native indicators use when they
    /// stack two pieces of information (battery with percentage, for example).
    private static let stackedFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold)

    static func image(state: SessionState, lines: [BarLine], phase: Double) -> NSImage {
        let face = lines.count > 1 ? stackedFont : font
        let labels = lines.map {
            NSAttributedString(string: $0.text,
                               attributes: [.font: face, .foregroundColor: $0.color])
        }
        // The badge grows sideways; the item width has to account for that, or
        // the background would be cut at the NSImage edge.
        let hasBadge = lines.contains { $0.badge != nil }
        let textWidth = labels.map { ceil($0.size().width) }.max() ?? 0
        let boxWidth = textWidth > 0 ? textWidth + (hasBadge ? badgePadding * 2 : 0) : 0
        let width = robotWidth + (boxWidth > 0 ? gap + boxWidth : 0)

        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            drawRobot(state: state, phase: phase)
            // The height is split into as many bands as there are lines, and
            // each is centered within its band -- by cap height, not line
            // height: that is what lines "54%" up with the neighbors' text in
            // the bar, since ascender and descender carry slack that does not
            // show.
            let band = height / CGFloat(max(labels.count, 1))
            for (index, label) in labels.enumerated() {
                // Top to bottom: the first account is the first line.
                let bottom = height - band * CGFloat(index + 1)
                let baseline = bottom + (band - face.capHeight) / 2
                var x = robotWidth + gap
                if hasBadge { x += badgePadding }

                if let badge = lines[index].badge {
                    // Badge height: the cap height plus some room, never
                    // touching the band edge -- two stacked badges need a hairline
                    // between them so they do not read as a single block.
                    let boxH = min(band - 1, face.capHeight + 5)
                    let boxW = ceil(label.size().width) + badgePadding * 2
                    let box = NSRect(x: x - badgePadding, y: bottom + (band - boxH) / 2,
                                     width: boxW, height: boxH)
                    badge.setFill()
                    NSBezierPath(roundedRect: box, xRadius: 2.5, yRadius: 2.5).fill()
                }
                label.draw(at: NSPoint(x: x, y: baseline + face.descender))
            }
            return true
        }
        // The handler runs on every draw, not once: `NSColor.labelColor` is
        // resolved against the menu bar's appearance at that moment. Without
        // this, switching light/dark would leave black text on a black bar
        // until the next tick.
        image.cacheMode = .never
        return image
    }

    /// The Claude Code mascot: an almost square body, two stubs on the sides,
    /// `>` `<` eyes and the leg slits at the base. The proportions below are
    /// fractions of the body, taken from the original art -- which is why the
    /// magic numbers always come multiplied by `bodyW`/`bodyH` instead of loose.
    ///
    /// Eyes and slits are cut out (`.clear`), not drawn on top. At 18pt a
    /// half-point stroke becomes a smudge; a hole in a solid stays readable.
    private static func drawRobot(state: SessionState, phase: Double) {
        let tint = state.barTint
        let bodyW: CGFloat = 10.6
        let bodyH: CGFloat = 11.2
        let nub = bodyW * 0.126            // how far each side stub sticks out
        let cx = robotWidth / 2

        // Four poses instead of a sine wave: at 2fps (see Pulse) a sampled
        // curve reads as a tremor. A 2s cycle -- down, back, up, back.
        let frame = state == .working ? Int((phase * 2).rounded(.down)) % 4 : 0
        let bob: CGFloat = [0, -0.6, 0, 0.6][frame]
        let body = NSRect(x: cx - bodyW / 2, y: (height - bodyH) / 2 + bob,
                          width: bodyW, height: bodyH)

        tint.setFill()
        NSBezierPath(roundedRect: body, xRadius: 1.1, yRadius: 1.1).fill()

        let nubH = bodyH * 0.26
        let nubY = body.maxY - bodyH * 0.197 - nubH
        for x in [body.minX - nub + 0.2, body.maxX - 0.2] {
            NSBezierPath(roundedRect: NSRect(x: x, y: nubY, width: nub, height: nubH),
                         xRadius: 0.4, yRadius: 0.4).fill()
        }

        // Cutouts. compositingOperation .clear only works because the
        // NSImage context is a bitmap with a transparent background.
        guard let ctx = NSGraphicsContext.current else { return }
        let previous = ctx.compositingOperation
        ctx.compositingOperation = .clear
        defer { ctx.compositingOperation = previous }
        NSColor.black.setFill()   // color is irrelevant with .clear; only the shape counts
        NSColor.black.setStroke()

        // Leg slits: two deep ones at the ends and a shallow notch in the middle.
        for (fx, fw, fh) in [(0.090, 0.130, 0.280), (0.780, 0.130, 0.280),
                             (0.350, 0.300, 0.206)] {
            NSBezierPath(rect: NSRect(x: body.minX + bodyW * fx, y: body.minY,
                                      width: bodyW * fw, height: bodyH * fh)).fill()
        }

        // Eyes. While working the chevron's opening opens and closes -- the
        // mascot squinting while it thinks. While waiting they close fully
        // every half second: it is the only state that wants your attention,
        // and a blink reads as a warning without needing one more color.
        let blinking = state == .waiting
            && phase.truncatingRemainder(dividingBy: 1.0) >= 0.5
        // Squints and opens on the same four-pose cycle as the bob.
        let aperture: CGFloat = state == .working ? [1.0, 0.70, 0.42, 0.70][frame] : 1.0

        let eyeW = bodyW * 0.17
        let eyeH = bodyH * 0.21
        let eyeTop = body.maxY - bodyH * 0.21
        for side in [CGFloat(-1), 1] {
            // side -1 is the left eye: both ends sit on the outer edge and the
            // vertex points inward -- the mascot's ">", not a "<".
            let back = side < 0 ? body.minX + bodyW * 0.15 : body.maxX - bodyW * 0.15
            let path = NSBezierPath()
            path.lineWidth = 0.85
            path.lineJoinStyle = .miter
            if blinking {
                path.move(to: NSPoint(x: back, y: eyeTop - eyeH / 2))
                path.line(to: NSPoint(x: back - side * eyeW, y: eyeTop - eyeH / 2))
            } else {
                let tip = back - side * eyeW * aperture
                path.move(to: NSPoint(x: back, y: eyeTop))
                path.line(to: NSPoint(x: tip, y: eyeTop - eyeH / 2))
                path.line(to: NSPoint(x: back, y: eyeTop - eyeH))
            }
            path.stroke()
        }
    }
}

// MARK: - UI

// The same hover components as the Gemini provider, so both behave the same:
// any new clickable element uses one of these.

/// Pointing hand for link-like targets (rows, links). A regular button keeps
/// the arrow, as in the rest of macOS.
func setPointer(_ inside: Bool) {
    (inside ? NSCursor.pointingHand : NSCursor.arrow).set()
}

/// Soft background on hover, an icon that goes from gray to the primary color,
/// darkens when pressed; optional pointing hand and chevron.
struct HoverButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 5
    var dimsAtRest = true
    var pointer = false
    var chevron = false

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, style: self)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let style: HoverButtonStyle
        @State private var hovering = false

        var body: some View {
            let fill = configuration.isPressed ? 0.16 : (hovering ? 0.09 : 0)
            configuration.label
                .foregroundStyle(style.dimsAtRest && !hovering ? Color.secondary : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(fill))
                )
                .overlay(alignment: .trailing) {
                    if style.chevron && hovering {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .transition(.opacity)
                    }
                }
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Rectangle())
                .onHover { inside in
                    hovering = inside
                    if style.pointer { setPointer(inside) }
                }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }
}

/// Hover background for controls that cannot be restyled (native menus).
struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 5
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.09 : 0))
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = 5) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
}

extension Usage {
    /// Origin + age of the data. A frozen number must never pass for live --
    /// that is what separates a trustworthy panel from a misleading one.
    var sourceNote: String {
        guard let at = at else { return source.label }
        let secs = Int(Date().timeIntervalSince(at))
        let age = secs < 60 ? "now" : (secs < 3600 ? "\(secs / 60)m ago" : "\(secs / 3600)h ago")
        return "\(source.label) · \(age)"
    }
}

/// The account letter ("P", "E"). It goes in a small outlined box, not as
/// loose text: in the session row it shares space with model and context, and
/// without a frame the "E" would read as one more piece of that text.
struct AccountBadge: View {
    let tag: String

    var body: some View {
        Text(tag)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.45))
            )
    }
}

/// Usage limits, following the Gemini provider's pattern: with one account in
/// scope, its bars with the name on top (pencil on hover, inline rename); in
/// "All", one compact row per account, which opens the account on click.
struct QuotaCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @Binding var renamingID: String?
    @Binding var nameDraft: String
    @State private var headerHover = false
    @FocusState private var nameFocused: Bool

    private func startRename(_ account: Account) {
        nameDraft = settings.accountNames[account.id] ?? ""
        renamingID = account.id
    }

    private func commitRename(_ account: Account) {
        settings.setName(nameDraft, for: account.id)
        renamingID = nil
        // The name is part of the account scan: reread now, not on the next tick.
        store.reload()
    }

    var body: some View {
        Card {
            if store.visibleAccounts.isEmpty {
                CardTitle(text: "Usage limits")
                Text("No Claude Code account found.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if let entry = store.selectedEntry {
                single(entry)
            } else {
                allAccounts
            }

            if store.hiddenAccountCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                    Text(store.hiddenAccountCount == 1 ? "1 hidden account"
                                                       : "\(store.hiddenAccountCount) hidden accounts")
                    Button("Show") { settings.hiddenAccounts = [] }
                        .buttonStyle(.link)
                        .onHover { setPointer($0) }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func single(_ entry: AccountUsage) -> some View {
        let account = entry.account
        // A fixed-height row: renaming swaps the name for a field in the same
        // place (Enter saves, Esc cancels), and the window never changes size.
        // The e-mail only goes in the tooltip.
        HStack(spacing: 5) {
            if renamingID == account.id {
                TextField(account.email, text: $nameDraft)
                    .textFieldStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .focused($nameFocused)
                    .onSubmit { commitRename(account) }
                    .onExitCommand { renamingID = nil }
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.7))
                    )
                    .onAppear { DispatchQueue.main.async { nameFocused = true } }
                Button { commitRename(account) } label: {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help("Save")
                Button { renamingID = nil } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help("Cancel")
            } else {
                if store.multiAccount { AccountBadge(tag: account.tag) }
                Text(account.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(account.email)
                    .onTapGesture(count: 2) { startRename(account) }
                // Always in the layout (nothing jumps), visible only when hovering the row.
                Button { startRename(account) } label: {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help("Rename")
                .opacity(headerHover ? 1 : 0)
                .allowsHitTesting(headerHover)
                Spacer(minLength: 4)
            }
        }
        .frame(height: 20)
        .contentShape(Rectangle())
        .onHover { headerHover = $0 }
        .animation(.easeOut(duration: 0.12), value: headerHover)

        LimitBar(title: "5-hour session", limit: entry.usage.fiveHour,
                 dimmed: entry.usage.isStale)
        LimitBar(title: "Weekly (7d)", limit: entry.usage.sevenDay,
                 dimmed: entry.usage.isStale)
        if let extra = entry.usage.extra { ExtraUsageRow(extra: extra) }
        if let note = store.statusNote(for: entry.id) {
            Text(note).font(.caption2).foregroundStyle(.secondary)
        }
        if entry.usage.source == .none {
            Text("No limit data yet — open a Claude Code session.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// "All": one row per visible account; clicking opens the account.
    private var allAccounts: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardTitle(text: "Usage limits", trailing: "\(store.visibleAccounts.count)")
            ForEach(store.visibleAccounts) { entry in
                Button {
                    settings.selectedAccount = entry.id
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(store.hasSession(entry.id) ? Color.green
                                                                 : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            AccountBadge(tag: entry.account.tag)
                            Text(entry.account.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(entry.usage.sourceNote)
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 14) {
                            compactMetric("5h", entry.usage.fiveHour)
                            compactMetric("7d", entry.usage.sevenDay)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.03))
                    )
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: 6, dimsAtRest: false,
                                              pointer: true, chevron: true))
                .help(entry.account.email)
            }
        }
    }

    private func compactMetric(_ label: String, _ limit: Limit?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(.tertiary)
            if let l = limit, !l.rolledOver {
                Text("\(Int(l.pct.rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(l.severity.color)
            } else {
                Text("—").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct LimitBar: View {
    let title: String
    let limit: Limit?
    let dimmed: Bool

    private var color: Color {
        guard let l = limit, !l.rolledOver else { return .secondary }
        return l.severity.color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let l = limit, !l.rolledOver {
                    Text("\(Int(l.pct.rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(color)
                } else {
                    Text("—").font(.caption).foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(color)
                        .frame(width: geo.size.width * fill)
                }
            }
            .frame(height: 5)

            if let l = limit {
                if l.rolledOver {
                    Text("window reset").font(.caption2).foregroundStyle(.secondary)
                } else if l.pct == 0, l.resetsAt == nil {
                    // The third state, which used to have no caption at all:
                    // the window has not started. Silence here looked like
                    // missing data.
                    Text("window starts on next use")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let r = l.resetsAt {
                    // The "~" is not decoration: the inferred date is off by
                    // minutes, and a to-the-second countdown without it would
                    // promise precision that does not exist.
                    Text(l.resetsAtIsEstimate ? "resets ~\(r, style: .relative)"
                                              : "resets \(r, style: .relative)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .opacity(dimmed ? 0.55 : 1)
    }

    private var fill: CGFloat {
        guard let l = limit, !l.rolledOver else { return 0 }
        return min(max(l.pct / 100, 0), 1)
    }
}

struct ExtraUsageRow: View {
    let extra: ExtraUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Extra credits").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(extra.pct.rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(extra.severity.color)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(extra.severity.color)
                        .frame(width: geo.size.width * min(max(extra.pct / 100, 0), 1))
                }
            }
            .frame(height: 5)
            Text(extra.capReached
                 ? "cap reached — \(money(extra.limit))"
                 : "\(money(extra.used)) of \(money(extra.limit))")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func money(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = extra.currency
        return f.string(from: NSNumber(value: v)) ?? String(format: "%.2f", v)
    }
}

/// A flat surface with a one-point border, no shadow or material. In a 340pt
/// popover, shadows stacked on three cards become noise; the border separates
/// the blocks without competing with the content.
struct Card<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09))
            )
    }
}

struct CardTitle: View {
    let text: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing = trailing {
                Text(trailing).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// Cost per day as bars, not a line. With seven points a line suggests a
/// continuity the data does not have: each day is a closed measurement, not a
/// sample of a curve.
struct Sparkline: View {
    let values: [Double]
    @Binding var hoveredIndex: Int?

    private func barColor(for index: Int) -> Color {
        if let hovered = hoveredIndex {
            if index == hovered { return Color.accentColor }
            return index == values.count - 1
                ? Color.accentColor.opacity(0.38)
                : Color.secondary.opacity(0.24)
        }
        return index == values.count - 1 ? Color.accentColor : Color.secondary.opacity(0.4)
    }

    var body: some View {
        GeometryReader { geo in
            let peak = max(values.max() ?? 0, 0.000_001)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(values.indices, id: \.self) { i in
                    ZStack(alignment: .bottom) {
                        Color.clear
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(barColor(for: i))
                            // 1pt floor: a day with zero cost still has to
                            // take its column, or the time axis lies.
                            .frame(height: max(geo.size.height * CGFloat(values[i] / peak), 1))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            hoveredIndex = i
                        } else if hoveredIndex == i {
                            hoveredIndex = nil
                        }
                    }
                }
            }
            .frame(height: geo.size.height, alignment: .bottom)
        }
        .frame(height: 26)
        .animation(.easeOut(duration: 0.1), value: hoveredIndex)
    }
}

struct BreakdownRow: View {
    let name: String
    let bucket: Bucket
    let share: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(Tokens.short(bucket.tokens))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(Money.full(bucket.cost))
                .font(.caption.monospacedDigit())
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.vertical, 1)
        .background(alignment: .leading) {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.accentColor.opacity(0.13))
                    .frame(width: geo.size.width * CGFloat(min(max(share, 0), 1)))
            }
        }
    }
}

struct CostCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @State private var hoveredBar: Int?

    private static let shortDayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f
    }()

    private func hoveredSummary(for report: CostReport) -> String? {
        guard let i = hoveredBar,
              i >= 0,
              i < report.daily.count,
              i < report.dailyTokens.count,
              i < report.dailyDates.count else {
            return nil
        }
        let date = report.dailyDates[i]
        let day = Calendar.current.isDateInToday(date) ? "Today" : Self.shortDayFmt.string(from: date)
        let cost = Money.full(report.daily[i])
        let toks = Tokens.short(report.dailyTokens[i])
        return "\(day) · \(cost) · \(toks)"
    }

    var body: some View {
        let report = store.panelCostReport(days: settings.costWindow)

        Card {
            HStack {
                Text("Cost & tokens").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $settings.costWindow) {
                    Text("Today").tag(1)
                    Text("7d").tag(7)
                    Text("30d").tag(30)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 132)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Money.full(report.total.cost))
                    .font(.title3.monospacedDigit().weight(.semibold))
                Text("· \(Tokens.short(report.total.tokens)) tokens")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let detail = hoveredSummary(for: report) {
                    Text(detail)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.primary.opacity(0.08))
                        )
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.1), value: hoveredBar)

            if report.daily.count > 1 {
                Sparkline(values: report.daily, hoveredIndex: $hoveredBar)
            }

            // Before project and model: with two accounts, "whose spend was
            // this" is the first question, and the same project can show up in
            // both.
            if store.showsAllAccounts, report.byAccount.count > 1 {
                breakdown("By account", report.byAccount.map { (name: $0.name, bucket: $0.bucket) },
                          total: report.total.cost)
            }
            breakdown("By project", report.byProject, total: report.total.cost)
            breakdown("By model", report.byModel, total: report.total.cost)

            if !store.cost.scanned {
                Text("scanning transcripts…").font(.caption2).foregroundStyle(.secondary)
            } else if report.total.tokens == 0 {
                Text("No usage recorded in this window.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if report.partial {
                Text("Model without list price — cost is underestimated.")
                    .font(.caption2).foregroundStyle(.orange)
            }
        }
        .onChange(of: settings.costWindow) { _ in hoveredBar = nil }
    }

    /// Five rows at most. A list of twenty projects in a popover is not a
    /// breakdown, it is a place where you find nothing.
    @ViewBuilder
    private func breakdown(_ title: String,
                           _ rows: [(name: String, bucket: Bucket)],
                           total: Double) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.tertiary)
                ForEach(rows.prefix(5), id: \.name) { row in
                    BreakdownRow(name: row.name, bucket: row.bucket,
                                 share: total > 0 ? row.bucket.cost / total : 0)
                }
                if rows.count > 5 {
                    Text("+ \(rows.count - 5) more")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

struct SessionRow: View {
    let session: Session
    /// On only when there is more than one account -- see Store.multiAccount.
    let showAccount: Bool
    @State private var hovering = false

    private var canOpen: Bool { !session.cwd.isEmpty }

    var body: some View {
        Button {
            Reveal.session(session)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: session.state.symbol)
                    .foregroundStyle(session.state.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.headline)
                        .font(.callout.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if showAccount { AccountBadge(tag: session.accountTag) }
                        // The folder only shows when there is a title: without
                        // one the title already is the folder, and the row would
                        // repeat itself.
                        if session.title != nil {
                            Text(session.project)
                        }
                        if !session.model.isEmpty { Text(session.model) }
                        if let context = session.contextPct { Text("ctx \(context)%") }
                        if !session.label.isEmpty { Text(session.label) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                if hovering && canOpen {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Without this the click only lands on the text, not the whole row.
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hovering && canOpen ? Color.primary.opacity(0.07) : .clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canOpen)
        .onHover { inside in
            hovering = inside
            if canOpen { setPointer(inside) }
        }
        .help(canOpen ? "Reveal session — \(session.cwd)" : "")
    }
}

struct SessionsCard: View {
    @ObservedObject var store: Store
    var compact: Bool = false
    @ObservedObject private var settings = Settings.shared

    /// Height at the start of the drag. Without it, each frame of the gesture
    /// would add the accumulated translation again and the list would shoot to
    /// the ceiling.
    @State private var dragOrigin: Double?

    var body: some View {
        Card {
            CardTitle(text: "Sessions",
                      trailing: store.panelSessions.isEmpty ? nil : "\(store.panelSessions.count)")
            if store.panelSessions.isEmpty {
                Text("No active sessions").font(.caption).foregroundStyle(.secondary)
            } else if compact {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.panelSessions) {
                        SessionRow(session: $0, showAccount: store.showsAllAccounts)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(store.panelSessions) {
                            SessionRow(session: $0, showAccount: store.showsAllAccounts)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: settings.listHeight)
                grip
            }
        }
    }

    private var grip: some View {
        ZStack {
            Color.clear
            Capsule().fill(Color.secondary.opacity(0.4))
                .frame(width: 30, height: 4)
        }
        .frame(height: 13)
        // The visible handle is 4pt tall; the drag area is 13. A 4pt target is
        // pixel hunting.
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let origin = dragOrigin ?? settings.listHeight
                    dragOrigin = origin
                    settings.listHeight = min(max(origin + value.translation.height,
                                                  Settings.minListHeight),
                                              Settings.maxListHeight)
                }
                .onEnded { _ in dragOrigin = nil }
        )
        .onHover { inside in
            if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
        }
    }
}

/// Account selector, first item of the footer (the Gemini provider's
/// pattern): "All" first, then the visible accounts, and "Manage accounts" at
/// the end (rename, hide, show). The pill shows only the chosen scope and its
/// dot.
struct AccountSelectorBar: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @Binding var renamingID: String?
    @Binding var nameDraft: String
    @State private var pillHover = false

    /// Truncated so a long nickname or e-mail never pushes the footer onto two lines.
    private var selectedTitle: String {
        guard let entry = store.selectedEntry else { return "All" }
        let name = entry.account.name
        return name.count > 13 ? String(name.prefix(12)) + "…" : name
    }

    var body: some View {
        if !store.accounts.isEmpty {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.hasSession(store.selectedEntry?.id) ? Color.green
                                                                     : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Menu {
                    Button { settings.selectedAccount = nil } label: {
                        if settings.selectedAccount == nil {
                            Label("All", systemImage: "checkmark")
                        } else {
                            Text("All")
                        }
                    }
                    if !store.visibleAccounts.isEmpty { Divider() }
                    ForEach(store.visibleAccounts) { entry in
                        Button { settings.selectedAccount = entry.id } label: {
                            if settings.selectedAccount == entry.id {
                                Label(entry.account.name, systemImage: "checkmark")
                            } else {
                                Text(entry.account.name)
                            }
                        }
                    }
                    Divider()
                    Menu("Manage accounts") {
                        ForEach(store.accounts) { entry in
                            let hidden = settings.isHidden(entry.id)
                            Menu(hidden ? "\(entry.account.name) (hidden)" : entry.account.name) {
                                Text(entry.account.email)
                                Divider()
                                Button("Rename") {
                                    // Renaming happens inline, on the account card.
                                    settings.selectedAccount = entry.id
                                    nameDraft = settings.accountNames[entry.id] ?? ""
                                    renamingID = entry.id
                                }
                                .disabled(hidden)
                                Button(hidden ? "Show" : "Hide") {
                                    settings.setHidden(!hidden, for: entry.id)
                                }
                            }
                        }
                    }
                } label: {
                    Text(selectedTitle)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.leading, 8)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(pillHover ? 0.13 : 0.06)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(pillHover ? 0.22 : 0.12)))
            .onHover { pillHover = $0 }
            .animation(.easeOut(duration: 0.12), value: pillHover)
            .help(store.selectedEntry?.account.email ?? "All accounts")
        }
    }
}

public struct PanelView: View {
    @ObservedObject var store: Store
    private let width: CGFloat
    private let fillHeight: Bool

    public init(store: Store, width: CGFloat = 306, fillHeight: Bool = false) {
        self.store = store
        self.width = width
        self.fillHeight = fillHeight
    }
    @ObservedObject private var settings = Settings.shared

    @State private var renamingID: String?
    @State private var nameDraft = ""
    @State private var refreshSpin: Double = 0

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(nsImage: MenuIcon.image(state: store.headline, lines: [],
                                              phase: store.pulse.phase))
                    .renderingMode(.original)
                Text("Claude Code").font(.headline)
                Spacer()
                // Refresh sits right next to the age of the data it refreshes.
                Button {
                    withAnimation(.easeInOut(duration: 0.6)) { refreshSpin += 360 }
                    store.refreshNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .rotationEffect(.degrees(refreshSpin))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help("Refresh")
                // In "All" each row carries its own origin and age.
                if let entry = store.selectedEntry {
                    Text(entry.usage.sourceNote).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(height: 20)

            if fillHeight {
                ScrollView(.vertical) {
                    cards
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                cards
            }

            footer
        }
        .padding(12)
        .frame(width: width)
        .frame(maxHeight: fillHeight ? .infinity : nil, alignment: .top)
        // With .menuBarExtraStyle(.window) the content only exists while the
        // panel is open, so onAppear literally means "the user opened it".
        .onAppear { store.panelDidOpen() }
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 8) {
            QuotaCard(store: store, renamingID: $renamingID, nameDraft: $nameDraft)
            CostCard(store: store)
            SessionsCard(store: store, compact: fillHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Footer, left to right: account scope │ Menu bar … ⏻.
    /// Refresh sits at the top, next to the data's age.
    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 10) {
                AccountSelectorBar(store: store, renamingID: $renamingID, nameDraft: $nameDraft)
                if !store.accounts.isEmpty {
                    Divider().frame(height: 12)
                }
                menuBarModeMenu
                Spacer(minLength: 6)
                // Icon only (tooltip "Quit AIStatus"): with text, next to an
                // account name, the label turned into "…".
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "power")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help("Quit AIStatus")
                .fixedSize()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.system(size: 11))
            .lineLimit(1)
        }
    }

    private var menuBarModeMenu: some View {
        Menu {
            Section("Display") {
                ForEach(BarMode.allCases) { mode in
                    Button { settings.barMode = mode } label: {
                        // The check on the item itself: a Picker inside a Menu
                        // becomes a submenu and hides the current mode behind one
                        // more click.
                        if mode == settings.barMode {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
            }
            Divider()
            Section("High limit highlight") {
                ForEach(BarEmphasis.allCases) { option in
                    Button { settings.barEmphasis = option } label: {
                        if option == settings.barEmphasis {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
            }
            // Only shows when there is something to choose: with one account,
            // a "which account" submenu would be a question with no alternative.
            if store.multiAccount {
                Divider()
                Section("Bar account") {
                    accountChoice(Settings.barAccountActive, "Active session")
                    accountChoice(Settings.barAccountBoth, "All (one line each)")
                    ForEach(store.visibleAccounts) { entry in
                        accountChoice(entry.id, "\(entry.account.tag) — \(entry.account.name)")
                    }
                }
            }
            Divider()
            Button {
                settings.animateIcon.toggle()
                // Applies right away instead of waiting for the next 5s tick.
                store.pulse.sync(with: store.headline)
            } label: {
                if settings.animateIcon {
                    Label("Animate the robot", systemImage: "checkmark")
                } else {
                    Text("Animate the robot")
                }
            }
        } label: {
            Text("Menu bar")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .hoverHighlight()
    }

    @ViewBuilder
    private func accountChoice(_ value: String, _ label: String) -> some View {
        Button { settings.barAccount = value } label: {
            if settings.barAccount == value {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }
}

#if !EMBEDDED
@main
struct ClaudeStandaloneApp: App {
    @StateObject private var store = Store()

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            // The timer starts in Store's init(), not here: with
            // .menuBarExtraStyle(.window) the MenuBarExtra content is only
            // instantiated when the panel first opens, and the app would stay
            // frozen in its launch state.
            MenuBarLabel(store: store, pulse: store.pulse)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif

struct MenuBarLabel: View {
    @ObservedObject var store: Store
    @ObservedObject var pulse: Pulse
    /// Observed here too: changing the mode in the panel must redraw the bar
    /// right away, not on the next 5s tick.
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        // .original: without it SwiftUI treats the image as a template and
        // throws away the state colors.
        Image(nsImage: MenuIcon.image(state: store.headline,
                                      lines: store.menuLines,
                                      phase: pulse.phase))
            .renderingMode(.original)
    }
}
