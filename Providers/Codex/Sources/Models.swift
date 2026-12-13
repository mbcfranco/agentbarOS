// Models.swift
//
// Core data models for multi-account OpenAI Codex quota, sessions, and parsing.

import AppKit
import Foundation
import SwiftUI

enum Surface: String, Codable, CaseIterable, Hashable {
    case cli
    case ide
    case app

    var badge: String {
        switch self {
        case .cli: return "CLI"
        case .ide: return "IDE"
        case .app: return "App"
        }
    }

    static func fromCodexSource(_ raw: String?) -> Surface {
        let s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.contains("vscode") || s.contains("cursor") || s.contains("windsurf") || s.contains("ide") || s.contains("jetbrains") {
            return .ide
        }
        if s.contains("desktop") || s == "app" || s.contains("macos") {
            return .app
        }
        return .cli
    }
}

enum SessionState: String {
    case waiting, working, done, idle

    /// Lower number = higher priority on the menu bar.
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

    static func fromUsedPct(_ pct: Double) -> Severity {
        if pct >= 85 { return .critical }
        if pct >= 60 { return .warning }
        return .normal
    }
}

struct Limit: Equatable {
    var usedPct: Double
    var resetsAt: Date?
    var updatedAt: Date?
    var windowDurationMins: Int?

    var severity: Severity { Severity.fromUsedPct(usedPct) }

    var rolledOver: Bool {
        guard let r = resetsAt else { return false }
        return r <= Date()
    }

    var effectiveUsedPct: Double {
        rolledOver ? 0 : usedPct
    }

    /// The window has not started yet: no usage and no reset time.
    var notStarted: Bool {
        usedPct == 0 && resetsAt == nil
    }

    func countdownSettled(now: Date = Date()) -> Bool {
        if usedPct == 0 { return true }
        guard let r = resetsAt else { return false }
        return r > now
    }
}

struct QuotaPair: Equatable {
    var fiveHour: Limit?
    var weekly: Limit?

    var hasData: Bool { fiveHour != nil || weekly != nil }

    var maxActiveUsedPct: Double {
        let a = fiveHour?.effectiveUsedPct ?? 0
        let b = weekly?.effectiveUsedPct ?? 0
        return max(a, b)
    }
}

struct ExtraQuotaBucket: Equatable, Identifiable {
    var id: String
    var name: String
    var pair: QuotaPair
}

struct CreditsInfo: Equatable {
    var hasCredits: Bool
    var unlimited: Bool
    var balance: String?

    var shouldDisplay: Bool {
        if unlimited { return true }
        if hasCredits { return true }
        if let b = balance?.trimmingCharacters(in: .whitespacesAndNewlines),
           !b.isEmpty, b != "0", b != "0.0", b != "0.00" {
            return true
        }
        return false
    }
}

struct QuotaGroups: Equatable {
    var codex = QuotaPair()
    var extras: [ExtraQuotaBucket] = []
    var credits: CreditsInfo?
    var resetCreditsAvailable: Int = 0

    var hasData: Bool {
        codex.hasData || extras.contains { $0.pair.hasData }
    }

    func countdownsSettled(now: Date = Date()) -> Bool {
        var limits: [Limit?] = [codex.fiveHour, codex.weekly]
        for extra in extras {
            limits.append(extra.pair.fiveHour)
            limits.append(extra.pair.weekly)
        }
        return limits.compactMap { $0 }.allSatisfy { $0.countdownSettled(now: now) }
    }
}

enum DataSource: String {
    case codexRPC
    case rolloutLog
    case stateDB
    case savedSnapshot
    case none

    var label: String {
        switch self {
        case .codexRPC:      return L10n.sourceCodexRPC
        case .rolloutLog:    return L10n.sourceRollout
        case .stateDB:       return L10n.sourceStateDB
        case .savedSnapshot: return L10n.sourceSaved
        case .none:          return L10n.sourceNone
        }
    }
}

struct AccountQuotaSnapshot {
    var email: String
    var accountId: String?
    var planTier: String = ""
    var workspaceName: String = ""
    var groups = QuotaGroups()
    var source: DataSource = .none
    var at: Date?
    var surface: Surface?
}

struct AccountState: Identifiable {
    var id: String { email }
    var email: String
    var accountId: String?
    var planTier: String = ""
    var workspaceName: String = ""
    var groups = QuotaGroups()
    var source: DataSource = .none
    var at: Date?
    var activeSurfaces: Set<Surface> = []

    var isSignedInNow: Bool { !activeSurfaces.isEmpty }

    var isStale: Bool {
        guard let at = at else { return true }
        return Date().timeIntervalSince(at) > K.dataStale
    }

    func displayName(aliases: [String: String]) -> String {
        if let custom = aliases[email]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return K.defaultShortTag(for: email)
    }

    func primaryLimit(groupPolicy: BarGroupPolicy, window: QuotaWindowKind) -> Limit? {
        switch groupPolicy {
        case .codex:
            let pair = groups.codex.hasData ? groups.codex : (groups.extras.first?.pair ?? QuotaPair())
            return window == .fiveHour ? pair.fiveHour : pair.weekly
        case .highest:
            var candidates: [Limit] = []
            if let l = (window == .fiveHour ? groups.codex.fiveHour : groups.codex.weekly) {
                candidates.append(l)
            }
            for ex in groups.extras {
                if let l = (window == .fiveHour ? ex.pair.fiveHour : ex.pair.weekly) {
                    candidates.append(l)
                }
            }
            return candidates.max { $0.effectiveUsedPct < $1.effectiveUsedPct }
        }
    }
}

enum QuotaWindowKind {
    case fiveHour
    case weekly
}

struct Session: Identifiable {
    let id: String
    let project: String
    let state: SessionState
    let label: String
    let model: String
    let contextPct: Int?
    let updatedAt: Date
    var title: String?
    let cwd: String
    let surface: Surface
    let account: String?
    let transcriptPath: String?

    var headline: String {
        if let t = title, !t.isEmpty { return t }
        return project.isEmpty ? id : project
    }
}

enum CLIStatus {
    case ok
    case binaryNotFound
    case signedOut
    case backedOff(until: Date)
    case failed(String)

    var note: String? {
        switch self {
        case .ok, .signedOut: return nil
        case .binaryNotFound: return L10n.cliNotFoundNote
        case .backedOff(let until):
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60)))
            return L10n.cliBackoffNote(mins)
        case .failed(let msg): return L10n.cliFailedNote(msg)
        }
    }
}

enum BarMode: String, CaseIterable, Identifiable {
    case iconOnly
    case fiveHour
    case weekly
    case reset
    case usageAndReset
    case todayCost

    var id: String { rawValue }

    var label: String {
        switch self {
        case .iconOnly:      return L10n.modeIconOnly
        case .fiveHour:      return L10n.modeFiveHour
        case .weekly:        return L10n.modeWeekly
        case .reset:         return L10n.modeReset
        case .usageAndReset: return L10n.modeUsageAndReset
        case .todayCost:     return L10n.modeTodayCost
        }
    }
}

enum BarAccountPolicy: String, CaseIterable, Identifiable {
    case selectedOrActive
    case highestUsage

    var id: String { rawValue }

    var label: String {
        switch self {
        case .selectedOrActive: return L10n.accountPolicySelected
        case .highestUsage:     return L10n.accountPolicyHighest
        }
    }
}

enum BarGroupPolicy: String, CaseIterable, Identifiable {
    case codex
    case highest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .codex:   return L10n.groupPolicyCodex
        case .highest: return L10n.groupPolicyHighest
        }
    }
}

enum Parse {
    static func date(_ any: Any?) -> Date? {
        if let n = any as? Double, n.isFinite, n > 0 {
            // Treat timestamps >= 1e12 as milliseconds.
            return Date(timeIntervalSince1970: n >= 1_000_000_000_000 ? n / 1000.0 : n)
        }
        if let n = any as? Int, n > 0 {
            let d = Double(n)
            return Date(timeIntervalSince1970: d >= 1_000_000_000_000 ? d / 1000.0 : d)
        }
        guard var s = any as? String, !s.isEmpty else { return nil }

        // Strip sub-second digits so ISO8601DateFormatter accepts 6/9-digit fractions cleanly.
        if let dot = s.firstIndex(of: ".") {
            let tail = s[s.index(after: dot)...]
            if let tz = tail.firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
                s.removeSubrange(dot..<tz)
            } else {
                s.removeSubrange(dot..<s.endIndex)
            }
        }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        if let d = fmt.date(from: s) { return d }
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.date(from: s)
    }

    static func pct(_ any: Any?) -> Double? {
        if let n = any as? Double, n.isFinite { return min(max(n, 0), 100) }
        if let n = any as? Int { return min(max(Double(n), 0), 100) }
        return nil
    }

    static func formatPlanTier(_ raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        switch raw.lowercased() {
        case "free":       return "Free"
        case "go":         return "Go"
        case "plus":       return "Plus"
        case "pro":        return "Pro"
        case "prolite":    return "Pro Lite"
        case "promax":     return "Pro Max"
        case "team":       return "Team"
        case "business":   return "Business"
        case "enterprise": return "Enterprise"
        case "edu":        return "Edu"
        case "edu_plus":   return "Edu Plus"
        case "edu_pro":    return "Edu Pro"
        case "apikey":     return "API Key"
        case "unknown":    return ""
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func formatLimitName(id: String, name: String?) -> String {
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        let cleaned = id.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Codex" : cleaned.capitalized
    }
}
