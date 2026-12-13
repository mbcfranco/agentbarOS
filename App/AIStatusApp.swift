// AIStatusApp.swift
//
// One menu bar item for the AI coding tools you use: Claude Code, Gemini
// (Antigravity), Codex and Cursor, in any combination, including just one.
//
// Each provider is compiled here as a module (ClaudeCore, GeminiCore, ...):
// its Store keeps doing everything it does in the standalone app, and its
// PanelView is shown as-is. This file decides WHICH enabled providers the
// menu bar item shows (the pinned ones) and hosts the panel. A provider that
// is not enabled has no Store at all (see ProviderFactory).

import AppKit
import Combine
import SwiftUI

// MARK: - Hub

final class Hub: ObservableObject {
    static let shared = Hub()

    static let onboardingDoneKey = "onboardingDone"

    private let defaults = UserDefaults.standard

    /// Enabled providers, in bar order. Only these have a runtime.
    @Published private(set) var enabled: [ProviderID]

    /// The enabled providers pinned to the menu bar, oldest choice first.
    @Published private(set) var slots: [ProviderID] {
        didSet {
            // An empty bar (nothing enabled) keeps the last real choice saved,
            // so enabling tools again restores it.
            if !slots.isEmpty { defaults.set(slots.map(\.rawValue), forKey: BarSlots.defaultsKey) }
        }
    }

    /// Live providers. Created when enabled, released when disabled.
    private(set) var runtimes: [ProviderID: ProviderRuntime] = [:]
    private var changes: AnyCancellable?

    var onboardingDone: Bool {
        get { defaults.bool(forKey: Self.onboardingDoneKey) }
        set { defaults.set(newValue, forKey: Self.onboardingDoneKey); objectWillChange.send() }
    }

    init() {
        // Before any Store exists: a Store may write to its suite, which would
        // make the migration think the user already has AIStatus settings.
        PrefsMigration.run(SystemPrefsDomains())
        let en = EnabledProviders.load(defaults.stringArray(forKey: EnabledProviders.defaultsKey))
            .filter(ProviderFactory.isLinked)
        enabled = en
        slots = BarSlots.load(defaults.stringArray(forKey: BarSlots.defaultsKey), enabled: en)
        syncRuntimes()
    }

    // MARK: Enabled set

    func isEnabled(_ p: ProviderID) -> Bool { enabled.contains(p) }

    func setEnabled(_ p: ProviderID, _ on: Bool) {
        setEnabled(EnabledProviders.set(p, enabled: on, in: enabled))
    }

    func setEnabled(_ ids: [ProviderID]) {
        let new = ProviderID.ordered(ids).filter(ProviderFactory.isLinked)
        guard new != enabled else { return }
        let old = enabled
        // From nothing enabled: restore the saved pins (or pin everything);
        // otherwise newly enabled providers are pinned, disabled ones leave.
        let newSlots = old.isEmpty
            ? BarSlots.load(defaults.stringArray(forKey: BarSlots.defaultsKey), enabled: new)
            : BarSlots.reconcile(slots, from: old, to: new)
        enabled = new
        defaults.set(EnabledProviders.encode(new), forKey: EnabledProviders.defaultsKey)
        slots = newSlots
        syncRuntimes()
    }

    /// Onboarding's last step: tools and pins chosen together.
    func finishOnboarding(enabled ids: [ProviderID], pins: [ProviderID]) {
        setEnabled(ids)
        let p = pins.filter(enabled.contains)
        if !p.isEmpty { slots = p }
        onboardingDone = true
    }

    /// Creates runtimes for enabled providers and drops the others, then
    /// listens to the live ones only.
    private func syncRuntimes() {
        for id in Array(runtimes.keys) where !enabled.contains(id) {
            runtimes[id] = nil
        }
        for id in enabled where runtimes[id] == nil {
            runtimes[id] = ProviderFactory.make(id)
        }
        // Every provider change (data, settings, icon animation frame) redraws
        // the item. objectWillChange is the contract SwiftUI already expects.
        changes = Publishers.MergeMany(runtimes.values.map(\.changes))
            .sink { [weak self] in self?.objectWillChange.send() }
        objectWillChange.send()
    }

    // MARK: Bar

    var snapshots: [ProviderID: Snapshot] { runtimes.mapValues(\.snapshot) }

    func isOnBar(_ p: ProviderID) -> Bool { slots.contains(p) }
    func toggleOnBar(_ p: ProviderID) {
        guard enabled.contains(p) else { return }
        slots = BarSlots.toggle(p, in: slots)
    }

    /// The bar providers' own images side by side, plus a small orange dot
    /// when an enabled provider off the bar has a session waiting for you.
    /// nil when nothing is enabled (the label then shows a neutral glyph).
    func barImage() -> NSImage? {
        let images = BarSlots.display(slots).compactMap { runtimes[$0]?.barImage() }
        guard !images.isEmpty else { return nil }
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

    /// Neutral glyph for the bar when no provider is enabled.
    static let emptyGlyph: NSImage = {
        let names = ["gauge.with.dots.needle.33percent", "gauge", "circle.dashed"]
        for n in names {
            if let img = NSImage(systemSymbolName: n, accessibilityDescription: "AIStatus") {
                img.isTemplate = true
                return img
            }
        }
        return NSImage(size: NSSize(width: 16, height: 16))
    }()
}

// MARK: - Menu bar item

struct HubLabel: View {
    @ObservedObject var hub: Hub

    var body: some View {
        // One composed image: a MenuBarExtra label renders a single image
        // reliably. .original keeps each provider's own colours.
        if let img = hub.barImage() {
            Image(nsImage: img).renderingMode(.original)
        } else {
            Image(nsImage: Hub.emptyGlyph)
        }
    }
}

// MARK: - Panel

struct HubPanel: View {
    static let width: CGFloat = 306 * 1.10

    @ObservedObject var hub: Hub
    /// Tab shown; set when the panel opens, then by clicking a tab.
    @State private var current: ProviderID = .claude

    var body: some View {
        Group {
            switch PanelMode.decide(enabled: hub.enabled) {
            case .empty:
                EmptyPanel()
            case .single(let p):
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        SettingsButton()
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    hub.runtimes[p]?.panel()
                }
            case .tabs(let ids):
                let shown = ids.contains(current) ? current : ids[0]
                VStack(spacing: 0) {
                    tabs(ids, shown: shown)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                    hub.runtimes[shown]?.panel()
                }
            }
        }
        .frame(width: Self.width)
        .onAppear { current = BarSlots.initialTab(hub.snapshots, slots: hub.slots) }
    }

    private func tabs(_ ids: [ProviderID], shown: ProviderID) -> some View {
        HStack(spacing: 4) {
            ProviderTabs(ids: ids, snapshots: hub.snapshots, selected: shown, pinned: hub.slots) { provider in
                current = provider
            }
            Spacer(minLength: 4)
            BarToggle(onBar: hub.isOnBar(shown), title: shown.displayName,
                      replaces: hub.isOnBar(shown) ? nil
                          : (hub.slots.count >= BarSlots.capacity ? hub.slots.first?.displayName : nil),
                      isLast: hub.isOnBar(shown) && hub.slots.count == 1) {
                hub.toggleOnBar(shown)
            }
            SettingsButton()
        }
    }
}

struct ProviderTabs: View {
    let ids: [ProviderID]
    let snapshots: [ProviderID: Snapshot]
    let selected: ProviderID
    let pinned: [ProviderID]
    let select: (ProviderID) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(stacked: false).fixedSize(horizontal: true, vertical: false)
            row(stacked: true)
        }
    }

    private func row(stacked: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(ids) { provider in
                TabButton(provider: provider, snapshot: snapshots[provider] ?? Snapshot(),
                          selected: provider == selected, onBar: pinned.contains(provider),
                          stacked: stacked) {
                    select(provider)
                }
            }
        }
    }
}

/// Nothing enabled yet: one way forward.
struct EmptyPanel: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: Hub.emptyGlyph)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .foregroundStyle(.secondary)
            Text("No tools enabled")
                .font(.headline)
            Text("Choose the AI coding tools AIStatus shows in the menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Set up AIStatus…") { AppWindows.shared.showOnboarding() }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            HStack {
                Button("Settings…") { AppWindows.shared.showSettings() }
                Spacer()
                Button("Quit AIStatus") { NSApplication.shared.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .padding(.top, 4)
        }
        .padding(16)
    }
}

/// Small gear that opens AIStatus Settings.
struct SettingsButton: View {
    @State private var hovering = false

    var body: some View {
        Button { AppWindows.shared.showSettings() } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.09 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("AIStatus Settings")
    }
}

/// One tab: name and usage, with an orange dot when a session waits for you.
struct TabButton: View {
    let provider: ProviderID
    let snapshot: Snapshot
    let selected: Bool
    let onBar: Bool
    let stacked: Bool
    let action: () -> Void
    @State private var hovering = false

    private var pctText: String {
        guard let p = snapshot.tabQuotaPct else { return "—" }
        return "\(Int(p.rounded()))%"
    }

    private var pctColor: Color {
        guard let p = snapshot.tabQuotaPct, !snapshot.stale else { return .secondary }
        if p >= Priority.critical { return .red }
        if p >= 60 { return .orange }
        return .secondary
    }

    private var name: some View {
        Text(provider.displayName)
            .font(.caption.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var percentage: some View {
        Text(pctText)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(pctColor)
            .fixedSize()
            .accessibilityLabel(snapshot.planQuotaTitle.map { "\($0) \(pctText)" } ?? pctText)
    }

    @ViewBuilder private var waitingDot: some View {
        if snapshot.waiting {
            Circle().fill(Color.orange).frame(width: 6, height: 6)
                .accessibilityLabel("Waiting for you")
        }
    }

    @ViewBuilder private var label: some View {
        if stacked {
            VStack(spacing: 2) {
                name
                HStack(spacing: 3) {
                    waitingDot
                    percentage
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 4) {
                waitingDot
                name
                percentage
            }
        }
    }

    var body: some View {
        Button(action: action) {
            label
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
        .help(onBar ? "\(provider.displayName): on the menu bar" : "\(provider.displayName): not on the menu bar")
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
        if isLast { return "\(title) is on the menu bar (at least one must stay)" }
        if onBar { return "Remove \(title) from the menu bar" }
        if let r = replaces { return "Pin \(title) to the menu bar in place of \(r)" }
        return "Pin \(title) to the menu bar"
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

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Hub.shared.onboardingDone {
            AppWindows.shared.showOnboarding()
        }
    }
}

@main
struct AIStatusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var hub = Hub.shared

    var body: some Scene {
        MenuBarExtra {
            HubPanel(hub: hub)
        } label: {
            HubLabel(hub: hub)
        }
        .menuBarExtraStyle(.window)
    }
}
