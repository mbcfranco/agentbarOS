// ProviderFactory.swift
//
// The only place that creates a provider module's Store. Each case wraps the
// module's Store, HubSnapshot, bar image, change publisher and PanelView in a
// ProviderRuntime. Called only for enabled providers.

import AppKit
import ClaudeCore
import CodexCore
import Combine
import GeminiCore
import SwiftUI
#if canImport(CursorCore)
import CursorCore
#endif

enum ProviderFactory {
    /// The provider's module is compiled into this build.
    static func isLinked(_ id: ProviderID) -> Bool {
        switch id {
        case .claude, .gemini, .codex:
            return true
        case .cursor:
            #if canImport(CursorCore)
            return true
            #else
            return false
            #endif
        }
    }

    /// A fresh runtime (and Store) for an enabled provider; nil when its
    /// module is not part of this build.
    static func make(_ id: ProviderID) -> ProviderRuntime? {
        switch id {
        case .claude:
            let s = ClaudeCore.Store()
            return ProviderRuntime(
                id: id, store: s,
                snapshot: { let h = s.hubSnapshot
                    return Snapshot(waiting: h.waiting, working: h.working, lastActivity: h.lastActivity,
                                    fiveHourPct: h.fiveHourPct, stale: h.stale) },
                barImage: { s.hubBarImage() },
                panel: { AnyView(ClaudeCore.PanelView(store: s, width: HubPanel.width, fillHeight: true)) },
                changes: s.hubChanges)
        case .gemini:
            let s = GeminiCore.Store()
            return ProviderRuntime(
                id: id, store: s,
                snapshot: { let h = s.hubSnapshot
                    return Snapshot(waiting: h.waiting, working: h.working, lastActivity: h.lastActivity,
                                    fiveHourPct: h.fiveHourPct, stale: h.stale) },
                barImage: { s.hubBarImage() },
                panel: { AnyView(GeminiCore.PanelView(store: s, width: HubPanel.width, fillHeight: true)) },
                changes: s.hubChanges)
        case .codex:
            let s = CodexCore.Store()
            return ProviderRuntime(
                id: id, store: s,
                snapshot: { let h = s.hubSnapshot
                    return Snapshot(waiting: h.waiting, working: h.working, lastActivity: h.lastActivity,
                                    fiveHourPct: h.fiveHourPct, stale: h.stale) },
                barImage: { s.hubBarImage() },
                panel: { AnyView(CodexCore.PanelView(store: s, width: HubPanel.width, fillHeight: true)) },
                changes: s.hubChanges)
        case .cursor:
            // ---- Cursor registration spot ------------------------------------
            // Picked up automatically once build.sh compiles Providers/Cursor
            // as module CursorCore and links it (-lCursorCore). Until then
            // Cursor shows as "not included in this build".
            #if canImport(CursorCore)
            let s = CursorCore.Store()
            return ProviderRuntime(
                id: id, store: s,
                snapshot: { let h = s.hubSnapshot
                    return Snapshot(waiting: h.waiting, working: h.working, lastActivity: h.lastActivity,
                                    fiveHourPct: nil, stale: h.planQuotaPct == nil,
                                    planQuotaPct: h.planQuotaPct, planQuotaTitle: h.planQuotaTitle) },
                barImage: { s.hubBarImage() },
                panel: { AnyView(CursorCore.PanelView(store: s, width: HubPanel.width, fillHeight: true)) },
                changes: s.hubChanges)
            #else
            return nil // registered when CursorCore is linked
            #endif
        }
    }
}
