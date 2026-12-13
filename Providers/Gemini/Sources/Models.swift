// Models.swift
//
// Core data models for multi-account Antigravity quota, sessions, and parsing.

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

    var severity: Severity { Severity.fromUsedPct(usedPct) }

    var rolledOver: Bool {
        guard let r = resetsAt else { return false }
        return r <= Date()
    }

    var effectiveUsedPct: Double {
        rolledOver ? 0 : usedPct
    }

    /// The window has not started yet: no usage and no reset time. The window
    /// anchors on first use, so there is no date to show (or to fetch) until
    /// then. Seen in real data: the Claude & GPT 5h window at 0% with no
    /// `resets_at`. Without a label, "0%" with no timer reads like a bug.
    var notStarted: Bool {
        usedPct == 0 && resetsAt == nil
    }

    /// Nothing left to fetch for this limit's countdown: either the window has
    /// not started (0%, no date exists), or the reset time is in the future.
    /// Usage above zero with a missing or expired reset time is NOT settled.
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

struct QuotaGroups: Equatable {
    var gemini = QuotaPair()
    var thirdParty = QuotaPair()

    var hasData: Bool { gemini.hasData || thirdParty.hasData }

    /// Every known limit has its countdown settled (see `Limit.countdownSettled`).
    func countdownsSettled(now: Date = Date()) -> Bool {
        [gemini.fiveHour, gemini.weekly, thirdParty.fiveHour, thirdParty.weekly]
            .compactMap { $0 }
            .allSatisfy { $0.countdownSettled(now: now) }
    }
}

enum DataSource: String {
    case agyCLI
    case statusline
    case ideState
    case appState
    case savedSnapshot
    case none

    var label: String {
        switch self {
        case .agyCLI:        return L10n.sourceCLI
        case .statusline:    return L10n.sourceStatusline
        case .ideState:      return L10n.sourceIDE
        case .appState:      return L10n.sourceApp
        case .savedSnapshot: return L10n.sourceSaved
        case .none:          return L10n.sourceNone
        }
    }
}

struct AccountQuotaSnapshot {
    var email: String
    var planTier: String = ""
    var groups = QuotaGroups()
    var source: DataSource = .none
    var at: Date?
    var surface: Surface?
}

struct AccountState: Identifiable {
    var id: String { email }
    var email: String
    var planTier: String = ""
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
        let pair: QuotaPair
        switch groupPolicy {
        case .gemini:
            pair = groups.gemini.hasData ? groups.gemini : groups.thirdParty
        case .thirdParty:
            pair = groups.thirdParty.hasData ? groups.thirdParty : groups.gemini
        case .highest:
            let gVal = window == .fiveHour
                ? (groups.gemini.fiveHour?.effectiveUsedPct ?? -1)
                : (groups.gemini.weekly?.effectiveUsedPct ?? -1)
            let tpVal = window == .fiveHour
                ? (groups.thirdParty.fiveHour?.effectiveUsedPct ?? -1)
                : (groups.thirdParty.weekly?.effectiveUsedPct ?? -1)
            pair = tpVal > gVal ? groups.thirdParty : groups.gemini
        }
        return window == .fiveHour ? pair.fiveHour : pair.weekly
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
    case gemini
    case thirdParty
    case highest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .gemini:     return L10n.groupPolicyGemini
        case .thirdParty: return L10n.groupPolicyThirdParty
        case .highest:    return L10n.groupPolicyHighest
        }
    }
}

enum Parse {
    static func date(_ any: Any?) -> Date? {
        if let n = any as? Double, n > 0 { return Date(timeIntervalSince1970: n) }
        if let n = any as? Int, n > 0 { return Date(timeIntervalSince1970: Double(n)) }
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

    static func usedPctFromRemaining(_ any: Any?) -> Double? {
        guard let rf = any as? Double, rf.isFinite else { return nil }
        let clamped = min(max(rf, 0), 1)
        return (1.0 - clamped) * 100.0
    }
}
