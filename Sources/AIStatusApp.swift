// AIStatusApp.swift
//
// One menu bar item for Claude Code, Gemini (Antigravity) and Codex.
//
// Each provider is its own project (claude-status, gemini-status, codex-status)
// compiled here as a module: its Store keeps doing everything it does in the
// standalone app (reading disk, asking its CLI for usage, scanning transcripts),
// and its PanelView is shown as-is inside a tab. This file only decides WHICH
// provider owns the single menu bar item, and hosts the tabs.

import AppKit
import ClaudeCore
import CodexCore
import Combine
import GeminiCore
import SwiftUI

// MARK: - Hub

final class Hub: ObservableObject {
    let claude = ClaudeCore.Store()
    let gemini = GeminiCore.Store()
    let codex = CodexCore.Store()

    /// Provider pinned to the menu bar from the panel. Only a waiting session
    /// takes the item away from it.
    @Published var pinned: Provider? {
        didSet { UserDefaults.standard.set(pinned?.rawValue, forKey: "pinned") }
    }

    /// While the panel is open the item never switches provider: the panel is
    /// anchored to the item, and a width change would slide the window sideways.
    private(set) var frozen: Provider?

    private var bag = Set<AnyCancellable>()

    init() {
        pinned = UserDefaults.standard.string(forKey: "pinned").flatMap(Provider.init)
        // Every provider change (data, settings, icon animation frame) redraws
        // the item. objectWillChange is the contract SwiftUI already expects.
        Publishers.MergeMany(claude.hubChanges, gemini.hubChanges, codex.hubChanges)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)
    }

    var snapshots: [Provider: Snapshot] {
        let c = claude.hubSnapshot, g = gemini.hubSnapshot, x = codex.hubSnapshot
        return [
            .claude: Snapshot(waiting: c.waiting, working: c.working, lastActivity: c.lastActivity,
                              fiveHourPct: c.fiveHourPct, stale: c.stale),
            .gemini: Snapshot(waiting: g.waiting, working: g.working, lastActivity: g.lastActivity,
                              fiveHourPct: g.fiveHourPct, stale: g.stale),
            .codex: Snapshot(waiting: x.waiting, working: x.working, lastActivity: x.lastActivity,
                             fiveHourPct: x.fiveHourPct, stale: x.stale),
        ]
    }

    var barProvider: Provider {
        if let f = frozen { return f }
        return Priority.pick(snapshots, pinned: pinned)
    }

    func image(for provider: Provider) -> NSImage {
        switch provider {
        case .claude: return claude.hubBarImage()
        case .gemini: return gemini.hubBarImage()
        case .codex:  return codex.hubBarImage()
        }
    }

    func panelOpened() { frozen = Priority.pick(snapshots, pinned: pinned) }
    func panelClosed() { frozen = nil; objectWillChange.send() }

    func togglePin(_ provider: Provider) {
        pinned = (pinned == provider) ? nil : provider
    }
}

// MARK: - Menu bar item

struct HubLabel: View {
    @ObservedObject var hub: Hub

    var body: some View {
        // .original: keep each provider's own colours (waiting orange, done
        // green, critical red).
        Image(nsImage: hub.image(for: hub.barProvider))
            .renderingMode(.original)
    }
}

// MARK: - Panel

struct HubPanel: View {
    @ObservedObject var hub: Hub
    /// Tab the user clicked in this opening; nil = the provider on the bar.
    @State private var chosen: Provider?

    private var current: Provider { chosen ?? hub.barProvider }

    var body: some View {
        VStack(spacing: 0) {
            tabs
                .padding(.horizontal, 12)
                .padding(.top, 10)
            switch current {
            case .claude: ClaudeCore.PanelView(store: hub.claude)
            case .gemini: GeminiCore.PanelView(store: hub.gemini)
            case .codex:  CodexCore.PanelView(store: hub.codex)
            }
        }
        .frame(width: 306)
        .onAppear { hub.panelOpened() }
        .onDisappear {
            chosen = nil
            hub.panelClosed()
        }
    }

    private var tabs: some View {
        let snaps = hub.snapshots
        return HStack(spacing: 4) {
            ForEach(Provider.allCases) { p in
                TabButton(provider: p, snapshot: snaps[p] ?? Snapshot(),
                          selected: p == current, onBar: p == hub.barProvider) {
                    chosen = p
                }
            }
            Spacer(minLength: 4)
            PinButton(pinned: hub.pinned == current, title: current.title) {
                hub.togglePin(current)
            }
        }
    }
}

/// One tab: name + 5h %, an orange dot when a session waits for you.
struct TabButton: View {
    let provider: Provider
    let snapshot: Snapshot
    let selected: Bool
    let onBar: Bool
    let action: () -> Void
    @State private var hovering = false

    private var pctText: String {
        guard let p = snapshot.fiveHourPct else { return "—" }
        return "\(Int(p.rounded()))%"
    }

    private var pctColor: Color {
        guard let p = snapshot.fiveHourPct, !snapshot.stale else { return .secondary }
        if p >= Priority.critical { return .red }
        if p >= 60 { return .orange }
        return .secondary
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if snapshot.waiting {
                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                }
                Text(provider.title)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Text(pctText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(pctColor)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(selected ? 0.10 : (hovering ? 0.06 : 0)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(selected ? 0.14 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(onBar ? "\(provider.title) — na barra agora" : provider.title)
    }
}

/// Pin the selected provider to the menu bar (a waiting session still wins).
struct PinButton: View {
    let pinned: Bool
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(pinned || hovering ? Color.primary : Color.secondary)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.09 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(pinned ? "Desafixar \(title) da barra"
                     : "Fixar \(title) na barra (sessão esperando você ainda aparece)")
    }
}

// MARK: - App

@main
struct AIStatusApp: App {
    @StateObject private var hub = Hub()

    var body: some Scene {
        MenuBarExtra {
            HubPanel(hub: hub)
        } label: {
            HubLabel(hub: hub)
        }
        .menuBarExtraStyle(.window)
    }
}
