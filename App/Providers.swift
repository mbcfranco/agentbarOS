// Providers.swift
//
// The provider registry: which tools agentbarOS knows (ProviderID), which ones
// the user enabled, and the runtime wrapper the app holds for each enabled
// one. No provider module is imported here (that happens only in
// ProviderFactory.swift), so the rules below compile alone in the unit tests.

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Provider ids

/// Every tool agentbarOS can show. The case order is the fixed bar order:
/// Claude, Gemini, Codex, Cursor.
enum ProviderID: String, CaseIterable, Identifiable, Codable {
    case claude, gemini, codex, cursor

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .codex:  return "Codex"
        case .cursor: return "Cursor"
        }
    }

    /// Folder under Providers/ (in the repo and in the app bundle).
    var folderName: String { displayName }

    /// The provider's own preferences suite.
    var defaultsSuite: String { "io.github.mbcfranco.aistatus.\(rawValue)" }

    /// Sorts any collection of ids into the fixed bar order, dropping duplicates.
    static func ordered<S: Sequence>(_ ids: S) -> [ProviderID] where S.Element == ProviderID {
        let set = Set(ids)
        return allCases.filter(set.contains)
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
    var planQuotaPct: Double?
    var planQuotaTitle: String?

    var tabQuotaPct: Double? { planQuotaPct ?? fiveHourPct }
}

// MARK: - Enabled providers

/// The set of providers the user turned on, persisted in the app's defaults
/// under `enabledProviders`. Nothing is enabled until onboarding (or Settings)
/// says so.
enum EnabledProviders {
    static let defaultsKey = "enabledProviders"

    /// Saved value -> enabled ids in bar order; junk and duplicates dropped.
    static func load(_ raw: [String]?) -> [ProviderID] {
        ProviderID.ordered((raw ?? []).compactMap(ProviderID.init(rawValue:)))
    }

    static func encode(_ ids: [ProviderID]) -> [String] {
        ProviderID.ordered(ids).map(\.rawValue)
    }

    /// Turn one provider on or off, keeping the fixed order.
    static func set(_ p: ProviderID, enabled on: Bool, in ids: [ProviderID]) -> [ProviderID] {
        on ? ProviderID.ordered(ids + [p]) : ids.filter { $0 != p }
    }
}

// MARK: - Panel mode

/// How the panel is laid out for a given set of enabled providers.
enum PanelMode: Equatable {
    /// Nothing enabled: the bar shows a neutral glyph and the panel offers setup.
    case empty
    /// One provider: no tab row, the panel is that provider's own.
    case single(ProviderID)
    /// Two or more: one tab per provider, in bar order.
    case tabs([ProviderID])

    static func decide(enabled: [ProviderID]) -> PanelMode {
        let ids = ProviderID.ordered(enabled)
        switch ids.count {
        case 0:  return .empty
        case 1:  return .single(ids[0])
        default: return .tabs(ids)
        }
    }
}

// MARK: - Runtime

/// A live, enabled provider: its module's Store behind closures, so the app
/// can hold Claude, Gemini, Codex and Cursor the same way. Releasing the
/// runtime releases the Store (and with it its timers, CLI calls and file
/// watching), which is how a disabled provider costs nothing.
final class ProviderRuntime {
    let id: ProviderID
    /// Keeps the module's Store alive exactly as long as this runtime.
    private let store: AnyObject
    private let snapshotFn: () -> Snapshot
    private let barImageFn: () -> NSImage
    private let panelFn: () -> AnyView
    /// Fires on any change of the provider, icon animation frames included.
    let changes: AnyPublisher<Void, Never>

    init(id: ProviderID, store: AnyObject,
         snapshot: @escaping () -> Snapshot,
         barImage: @escaping () -> NSImage,
         panel: @escaping () -> AnyView,
         changes: AnyPublisher<Void, Never>) {
        self.id = id
        self.store = store
        self.snapshotFn = snapshot
        self.barImageFn = barImage
        self.panelFn = panel
        self.changes = changes
    }

    var snapshot: Snapshot { snapshotFn() }
    func barImage() -> NSImage { barImageFn() }
    func panel() -> AnyView { panelFn() }
}
