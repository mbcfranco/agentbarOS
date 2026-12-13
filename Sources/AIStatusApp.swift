// AIStatusApp.swift
//
// One menu bar item for Claude Code, Gemini (Antigravity) and Codex.
//
// Each provider is its own project (claude-status, gemini-status, codex-status)
// compiled here as a module: its Store keeps doing everything it does in the
// standalone app (reading disk, asking its CLI for usage, scanning transcripts),
// and its PanelView is shown as-is inside a tab. This file only decides WHICH
// providers the single menu bar item shows (the pinned ones), and hosts the tabs.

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

    /// The providers pinned to the menu bar (up to three), oldest choice first.
    @Published private(set) var slots: [Provider] {
        didSet { UserDefaults.standard.set(slots.map(\.rawValue), forKey: "barSlots") }
    }

    private var bag = Set<AnyCancellable>()

    init() {
        slots = BarSlots.load(UserDefaults.standard.stringArray(forKey: "barSlots"))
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

    func isOnBar(_ p: Provider) -> Bool { slots.contains(p) }
    func toggleOnBar(_ p: Provider) { slots = BarSlots.toggle(p, in: slots) }

    func image(for provider: Provider) -> NSImage {
        switch provider {
        case .claude: return claude.hubBarImage()
        case .gemini: return gemini.hubBarImage()
        case .codex:  return codex.hubBarImage()
        }
    }

    /// The bar providers' own images side by side, plus a small orange dot
    /// when the provider off the bar has a session waiting for you.
    func barImage() -> NSImage {
        let images = BarSlots.display(slots).map(image(for:))
        let dot = BarSlots.hiddenWaiting(snapshots, slots: slots)
        let gap: CGFloat = 8, dotSize: CGFloat = 5
        let height = images.map(\.size.height).max() ?? 18
        var width = images.map(\.size.width).reduce(0, +) + gap * CGFloat(max(0, images.count - 1))
        if dot { width += 4 + dotSize }
        let out = NSImage(size: NSSize(width: ceil(width), height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for img in images {
                img.draw(in: NSRect(x: x, y: (height - img.size.height) / 2,
                                    width: img.size.width, height: img.size.height))
                x += img.size.width + gap
            }
            if dot {
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: NSRect(x: x - gap + 4, y: (height - dotSize) / 2,
                                            width: dotSize, height: dotSize)).fill()
            }
            return true
        }
        out.isTemplate = false
        return out
    }
}

// MARK: - Menu bar item

struct HubLabel: View {
    @ObservedObject var hub: Hub

    var body: some View {
        // One composed image: a MenuBarExtra label renders a single image
        // reliably. .original keeps each provider's own colours.
        Image(nsImage: hub.barImage())
            .renderingMode(.original)
    }
}

// MARK: - Panel

struct HubPanel: View {
    @ObservedObject var hub: Hub
    /// Tab shown; set when the panel opens, then by clicking a tab.
    @State private var current: Provider = .claude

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
        .onAppear { current = BarSlots.initialTab(hub.snapshots, slots: hub.slots) }
    }

    private var tabs: some View {
        let snaps = hub.snapshots
        return HStack(spacing: 4) {
            ForEach(Provider.allCases) { p in
                TabButton(provider: p, snapshot: snaps[p] ?? Snapshot(),
                          selected: p == current, onBar: hub.isOnBar(p)) {
                    current = p
                }
            }
            Spacer(minLength: 4)
            BarToggle(onBar: hub.isOnBar(current), title: current.title,
                      replaces: hub.isOnBar(current) ? nil
                          : (hub.slots.count >= BarSlots.capacity ? hub.slots.first?.title : nil),
                      isLast: hub.isOnBar(current) && hub.slots.count == 1) {
                hub.toggleOnBar(current)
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
        .help(onBar ? "\(provider.title) — na barra" : "\(provider.title) — fora da barra")
    }
}

/// Pin / unpin the selected provider on the menu bar.
struct BarToggle: View {
    let onBar: Bool
    let title: String
    /// Provider that leaves the bar if this one is added (bar already full).
    let replaces: String?
    /// The only provider left on the bar: it can't be removed.
    let isLast: Bool
    let action: () -> Void
    @State private var hovering = false

    private var help: String {
        if isLast { return "\(title) está na barra (precisa ficar pelo menos um)" }
        if onBar { return "Tirar \(title) da barra" }
        if let r = replaces { return "Fixar \(title) na barra no lugar de \(r)" }
        return "Fixar \(title) na barra"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: onBar ? "pin.fill" : "pin")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(onBar || hovering ? Color.primary : Color.secondary)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(hovering && !isLast ? 0.09 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLast)
        .onHover { hovering = $0 }
        .help(help)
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
