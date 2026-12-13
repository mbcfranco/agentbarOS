// HubEmbedding.swift
//
// Only compiled into the unified AIStatus app (`-D EMBEDDED`): the small,
// stable summary the app uses to place this provider on the bar and pick the
// panel tab, plus the provider's own bar image. Same API as the other providers.

#if EMBEDDED
import AppKit
import Combine
import Foundation

public struct HubSnapshot {
    /// Some session is waiting for the user.
    public let waiting: Bool
    /// Some session is working right now.
    public let working: Bool
    /// Newest update among the sessions shown.
    public let lastActivity: Date?
    /// Grok Build plan quota is independent of the hub's five-hour ranking.
    public let fiveHourPct: Double?
    /// No five-hour quota reading is available.
    public let stale: Bool
}

extension Store {
    public var hubSnapshot: HubSnapshot {
        HubSnapshot(
            waiting: headline == .waiting,
            working: headline == .working,
            lastActivity: sessions.map(\.updatedAt).max(),
            fiveHourPct: nil,
            stale: true
        )
    }

    /// The image this provider puts in the menu bar.
    public func hubBarImage() -> NSImage {
        MenuIcon.image(state: headline, text: menuBarText, tint: menuBarTint, phase: pulse.phase)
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
