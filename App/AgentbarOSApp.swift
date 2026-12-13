// AgentbarOSApp.swift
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
        // make the migration think the user already has agentbarOS settings.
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
            if let img = NSImage(systemSymbolName: n, accessibilityDescription: "agentbarOS") {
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
    static let height: CGFloat = 620

    @ObservedObject var hub: Hub
    @State private var current: ProviderID = .claude

    var body: some View {
        Group {
            switch PanelMode.decide(enabled: hub.enabled) {
            case .empty:
                EmptyPanel()
                    .frame(width: Self.width)
            case .single(let p):
                VStack(spacing: 0) {
                    HStack(spacing: 2) {
                        Spacer(minLength: 0)
                        SettingsButton()
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    hub.runtimes[p]?.panel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(width: Self.width, height: Self.height, alignment: .top)
            case .tabs(let ids):
                let shown = ids.contains(current) ? current : ids[0]
                VStack(spacing: 0) {
                    tabs(ids, shown: shown)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                    hub.runtimes[shown]?.panel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(width: Self.width, height: Self.height, alignment: .top)
            }
        }
        // The same frosted material as native menus and Control Center: the
        // window behind is blurred instead of showing through the numbers.
        .background(VisualEffectBackground(material: .menu))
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

/// NSVisualEffectView behind the panel. SwiftUI's materials blend within the
/// window; `.behindWindow` blurs what is under it, as system menus do.
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
    }
}

struct ProviderTabs: View {
    let ids: [ProviderID]
    let snapshots: [ProviderID: Snapshot]
    let selected: ProviderID
    let pinned: [ProviderID]
    let select: (ProviderID) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ids) { provider in
                TabButton(provider: provider, snapshot: snapshots[provider] ?? Snapshot(),
                          selected: provider == selected, onBar: pinned.contains(provider)) {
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
                .frame(width: 28, height: 28)
                .foregroundStyle(.secondary)
            Text("No tools enabled")
                .font(.headline)
            Text("Choose the AI coding tools agentbarOS shows in the menu bar.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Set Up agentbarOS…") { AppWindows.shared.showOnboarding() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, 4)
            Divider().padding(.vertical, 4)
            HStack {
                Button("Settings…") { AppWindows.shared.showSettings() }
                Spacer()
                Button("Quit agentbarOS") { NSApplication.shared.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(16)
        .background(VisualEffectBackground(material: .menu))
    }
}

/// Icon button in the style of native popover toolbars: borderless, with
/// the system's hover and pressed states.
struct PanelIconButton: View {
    let systemImage: String
    let help: String
    var disabled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .disabled(disabled)
        .help(help)
    }
}

struct SettingsButton: View {
    var body: some View {
        PanelIconButton(systemImage: "gearshape", help: "agentbarOS Settings") {
            AppWindows.shared.showSettings()
        }
    }
}

struct TabButton: View {
    let provider: ProviderID
    let snapshot: Snapshot
    let selected: Bool
    let onBar: Bool
    let action: () -> Void
    @State private var hovering = false

    private var name: some View {
        Text(provider.displayName)
            .font(.caption.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var waitingDot: some View {
        if snapshot.waiting {
            Circle().fill(Color.orange).frame(width: 6, height: 6)
                .accessibilityLabel("Waiting for you")
        }
    }

    private var label: some View {
        HStack(spacing: 4) {
            waitingDot
            name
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

    private var help: String {
        if isLast { return "\(title) is on the menu bar (at least one must stay)" }
        if onBar { return "Remove \(title) from the menu bar" }
        if let r = replaces { return "Pin \(title) to the menu bar in place of \(r)" }
        return "Pin \(title) to the menu bar"
    }

    var body: some View {
        PanelIconButton(systemImage: onBar ? "pin.fill" : "pin", help: help,
                        disabled: isLast, action: action)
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
struct AgentbarOSApp: App {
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
