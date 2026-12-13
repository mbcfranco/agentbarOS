// Priority.swift
//
// Which provider owns the single menu bar item. Plain Swift with no provider
// module imports, so tests/test_priority.swift can compile it alone.

import Foundation

// MARK: - Providers

enum Provider: String, CaseIterable, Identifiable {
    case claude, gemini, codex

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .codex:  return "Codex"
        }
    }
}

/// What the priority rule needs from each provider (copied out of each
/// module's own HubSnapshot type, so the rule is plain and testable).
struct Snapshot: Equatable {
    var waiting = false
    var working = false
    var lastActivity: Date?
    var fiveHourPct: Double?
    var stale = true
}

// MARK: - Priority rule

enum Priority {
    /// A session updated this recently counts as "in use".
    static let inUseWindow: TimeInterval = 30 * 60
    /// 5h usage at or above this is critical (same threshold as the providers).
    static let critical: Double = 85

    /// Which provider owns the menu bar item, in this order:
    ///
    /// 1. a session waiting for you (approval, question): you must act;
    /// 2. the provider you pinned in the panel;
    /// 3. a provider in use that is close to its limit (5h >= 85%);
    /// 4. the provider you are using now (working first, then most recent);
    /// 5. nothing in use: the one with the least limit left (highest 5h %);
    /// 6. Claude.
    static func pick(_ states: [Provider: Snapshot], pinned: Provider?,
                     now: Date = Date()) -> Provider {
        let all = Provider.allCases.compactMap { p in states[p].map { (p, $0) } }
        func recent(_ s: Snapshot) -> Bool {
            guard let at = s.lastActivity else { return false }
            return now.timeIntervalSince(at) < inUseWindow
        }
        func newest(_ list: [(Provider, Snapshot)]) -> Provider? {
            list.max { ($0.1.lastActivity ?? .distantPast) < ($1.1.lastActivity ?? .distantPast) }?.0
        }
        func highest(_ list: [(Provider, Snapshot)]) -> Provider? {
            list.max { ($0.1.fiveHourPct ?? -1) < ($1.1.fiveHourPct ?? -1) }?.0
        }

        if let p = newest(all.filter { $0.1.waiting }) { return p }
        if let p = pinned { return p }
        if let p = highest(all.filter {
            recent($0.1) && !$0.1.stale && ($0.1.fiveHourPct ?? 0) >= critical
        }) { return p }
        if let p = newest(all.filter { $0.1.working }) { return p }
        if let p = newest(all.filter { recent($0.1) }) { return p }
        if let p = highest(all.filter { $0.1.fiveHourPct != nil && !$0.1.stale }) { return p }
        if let p = highest(all.filter { $0.1.fiveHourPct != nil }) { return p }
        return .claude
    }
}
