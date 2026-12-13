// Priority.swift
//
// Which providers the menu bar shows and which tab the panel opens on. Plain Swift with no provider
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
    /// 5h usage at or above this is shown red in the tabs.
    static let critical: Double = 85

    /// The most relevant provider (used for the tab the panel opens on), in
    /// this order:
    ///
    /// 1. a session waiting for you (approval, question): you must act;
    /// 2. the provider you pinned in the panel;
    /// 3. among the providers in use (working, or activity in the last 30 min):
    ///    the one with the least limit left (highest 5h %);
    /// 4. nothing in use: the one with the least limit left overall;
    /// 5. Claude.
    ///
    /// "In use" is never ranked by how recent the activity is: each provider's
    /// hooks write at a different rate (Gemini on every tool and thought,
    /// Claude on each prompt), so the most recent one would always be the
    /// chattiest hook, not the tool that matters.
    static func pick(_ states: [Provider: Snapshot], pinned: Provider?,
                     now: Date = Date()) -> Provider {
        let all = Provider.allCases.compactMap { p in states[p].map { (p, $0) } }
        func inUse(_ s: Snapshot) -> Bool {
            if s.working { return true }
            guard let at = s.lastActivity else { return false }
            return now.timeIntervalSince(at) < inUseWindow
        }
        /// Highest 5h usage; a fresh reading beats a stale one; ties keep the
        /// fixed order Claude, Gemini, Codex (so the item never flickers).
        func leastLeft(_ list: [(Provider, Snapshot)]) -> Provider? {
            guard !list.isEmpty else { return nil }
            func key(_ s: Snapshot) -> (Int, Double) {
                (s.fiveHourPct == nil ? 0 : (s.stale ? 1 : 2), s.fiveHourPct ?? -1)
            }
            var best = list[0]
            for item in list.dropFirst() where key(item.1) > key(best.1) { best = item }
            return best.0
        }

        if let p = all.filter({ $0.1.waiting })
            .max(by: { ($0.1.lastActivity ?? .distantPast) < ($1.1.lastActivity ?? .distantPast) })?.0 {
            return p
        }
        if let p = pinned { return p }
        if let p = leastLeft(all.filter { inUse($0.1) }) { return p }
        if let p = leastLeft(all.filter { $0.1.fiveHourPct != nil }) { return p }
        return .claude
    }
}

// MARK: - Bar slots

/// The menu bar shows the providers the user pinned, side by side: up to all
/// three (the default). They never switch on their own; an unpinned one is a
/// click away in the panel.
enum BarSlots {
    static let capacity = 3
    static let defaults: [Provider] = [.claude, .gemini, .codex]

    /// Saved choice -> slots, oldest choice first. Bad or empty -> defaults.
    static func load(_ raw: [String]?) -> [Provider] {
        var out: [Provider] = []
        for r in raw ?? [] {
            if let p = Provider(rawValue: r), !out.contains(p) { out.append(p) }
        }
        if out.isEmpty { return defaults }
        return Array(out.suffix(capacity))
    }

    /// Pin / unpin a provider on the bar. Past the capacity the oldest choice
    /// leaves; the last one can't be removed (the item would vanish).
    static func toggle(_ p: Provider, in slots: [Provider]) -> [Provider] {
        if slots.contains(p) {
            return slots.count > 1 ? slots.filter { $0 != p } : slots
        }
        return Array((slots + [p]).suffix(capacity))
    }

    /// Left-to-right order on the bar: always Claude, Gemini, Codex, so a
    /// provider never changes place.
    static func display(_ slots: [Provider]) -> [Provider] {
        Provider.allCases.filter(slots.contains)
    }

    /// A provider that is NOT on the bar has a session waiting for you: the
    /// bar shows a small orange dot (it never swaps providers on its own).
    static func hiddenWaiting(_ states: [Provider: Snapshot], slots: [Provider]) -> Bool {
        Provider.allCases.contains { !slots.contains($0) && states[$0]?.waiting == true }
    }

    /// Tab the panel opens on: a waiting provider (even one off the bar), else
    /// the bar provider with the least limit left (Priority.pick on the bar).
    static func initialTab(_ states: [Provider: Snapshot], slots: [Provider],
                           now: Date = Date()) -> Provider {
        if states.values.contains(where: { $0.waiting }) {
            return Priority.pick(states, pinned: nil, now: now)
        }
        let onBar = states.filter { slots.contains($0.key) }
        return onBar.isEmpty ? (slots.first ?? .claude) : Priority.pick(onBar, pinned: nil, now: now)
    }
}
