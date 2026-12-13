// HubEmbedding.swift
//
// Only compiled when this project is built as a module of the unified agentbarOS
// app (`-D EMBEDDED`). The standalone app never sees this file's symbols.
//
// agentbarOS shows ONE menu bar item for Claude, Gemini and Codex. To pick which
// provider owns the item it needs a small, stable summary of each one, and the
// provider's own bar image (so every provider keeps drawing itself exactly as
// its standalone app does).

#if EMBEDDED
import AppKit
import Combine
import Foundation

public struct HubSnapshot {
    /// Some visible session is waiting for the user (approval, question).
    public let waiting: Bool
    /// Some visible session is working right now.
    public let working: Bool
    /// Newest update among visible sessions.
    public let lastActivity: Date?
    /// Used % of the 5h window the bar describes; nil when unknown or rolled over.
    public let fiveHourPct: Double?
    /// The quota reading is old.
    public let stale: Bool
}

extension Store {
    public var hubSnapshot: HubSnapshot {
        let s = Settings.shared
        let account = menuBarAccount
        let limit = account?.primaryLimit(groupPolicy: s.barGroupPolicy, window: .fiveHour)
        let pct: Double? = (limit?.rolledOver == false) ? limit?.usedPct : nil
        return HubSnapshot(
            waiting: headline == .waiting,
            working: headline == .working,
            lastActivity: visibleSessions.map(\.updatedAt).max(),
            fiveHourPct: pct,
            stale: account?.isStale ?? true
        )
    }

    /// The same image the standalone app puts in the menu bar.
    public func hubBarImage() -> NSImage {
        MenuIcon.image(state: headline, text: menuText, tint: menuBarTint,
                       phase: pulse.phase, minWidth: 0)
    }

    /// Fires on any change that can alter the snapshot or the image, including
    /// each animation frame of the icon.
    public var hubChanges: AnyPublisher<Void, Never> {
        objectWillChange.map { _ in () }
            .merge(with: pulse.objectWillChange.map { _ in () })
            .eraseToAnyPublisher()
    }
}
#endif
