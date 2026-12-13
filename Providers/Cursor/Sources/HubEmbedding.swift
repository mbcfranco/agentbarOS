// HubEmbedding.swift
//
// Only compiled into the unified agentbarOS app (`-D EMBEDDED`): the small,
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
    /// The current Grok Build plan quota, displayed on the Cursor tab.
    public let planQuotaPct: Double?
    public let planQuotaTitle: String?
}

extension Store {
    public var hubSnapshot: HubSnapshot {
        HubSnapshot(
            waiting: headline == .waiting,
            working: headline == .working,
            lastActivity: sessions.map(\.updatedAt).max(),
            planQuotaPct: grokQuota.reading?.usedPercent,
            planQuotaTitle: grokQuota.reading?.title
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
