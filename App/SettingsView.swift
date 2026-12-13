// SettingsView.swift
//
// AIStatus Settings (the gear in the panel):
//   Tools     enable / disable each provider; set up or remove its hooks via
//             setup.py, always showing the plan and asking to confirm first
//   Menu bar  which enabled providers are pinned
//   About     version, project page, privacy, credits

import AppKit
import Combine
import SwiftUI

enum AppInfo {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    static let projectURL = URL(string: "https://github.com/mbcfranco/ai-status")!
    static let claudeStatusURL = URL(string: "https://github.com/rafahsilvestre/ClaudeStatus")!
}

struct SettingsView: View {
    @ObservedObject var hub: Hub
    @StateObject private var model = SettingsModel()

    var body: some View {
        TabView {
            ToolsTab(hub: hub, model: model)
                .tabItem { Label("Tools", systemImage: "wrench.and.screwdriver") }
            MenuBarTab(hub: hub)
                .tabItem { Label("Menu bar", systemImage: "menubar.rectangle") }
            AboutTab()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .padding(12)
        .frame(width: 560, height: 520)
        .task { await model.load() }
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    let setups = ProviderSetup.all()

    func load() async {
        await withTaskGroup(of: Void.self) { group in
            for s in setups.values {
                group.addTask {
                    await s.loadDetect()
                    await s.loadStatus()
                }
            }
        }
    }
}

// MARK: - Tools

private struct ToolsTab: View {
    @ObservedObject var hub: Hub
    let model: SettingsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Enabled tools appear in the panel and can be pinned to the menu bar. A disabled tool costs nothing: AIStatus stops reading it. Setting up hooks changes the tool's own settings files; you always see the plan first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(ProviderID.allCases) { id in
                    ToolSettingsRow(hub: hub, setup: model.setups[id]!)
                }
                HStack {
                    Spacer()
                    Button("Run the setup assistant again…") { AppWindows.shared.showOnboarding() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            .padding(8)
        }
    }
}

private struct ToolSettingsRow: View {
    @ObservedObject var hub: Hub
    @ObservedObject var setup: ProviderSetup
    /// Confirmation shown inline: install (with the plan) or uninstall.
    @State private var pending: SetupCommand?

    var body: some View {
        SetupCard {
            HStack(alignment: .firstTextBaseline) {
                Toggle(isOn: Binding(get: { hub.isEnabled(setup.id) },
                                     set: { hub.setEnabled(setup.id, $0) })) {
                    Text(setup.id.displayName).font(.body.weight(.medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!setup.linked)
                Spacer()
                if setup.busy != nil { ProgressView().controlSize(.small) }
                Button("Set up…") { ask(.install) }
                    .disabled(!setup.available || setup.busy != nil || pending != nil)
                Button("Remove hooks…") { ask(.uninstall) }
                    .disabled(!setup.available || setup.busy != nil || pending != nil)
            }
            Text(setup.detectText)
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2).truncationMode(.middle)
            if !setup.statusText.isEmpty {
                Text(setup.statusText).font(.caption).foregroundStyle(.secondary)
            }
            if let p = pending {
                Divider()
                confirmation(p)
            } else if let a = setup.lastAction {
                Divider()
                ActionResultView(action: a)
            }
        }
    }

    private func ask(_ command: SetupCommand) {
        pending = command
        Task { await setup.loadStatusAndPlan() }
    }

    @ViewBuilder private func confirmation(_ command: SetupCommand) -> some View {
        if command == .install {
            PlanDetailsView(setup: setup)
            HStack {
                Spacer()
                Button("Cancel") { pending = nil }
                Button("Set up") {
                    pending = nil
                    Task { await setup.apply(.install) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(setup.plan == nil || setup.plannedChanges.isEmpty)
            }
        } else {
            uninstallPlan
            HStack {
                Spacer()
                Button("Cancel") { pending = nil }
                Button("Remove hooks") {
                    pending = nil
                    Task { await setup.apply(.uninstall) }
                }
                .disabled(setup.status == nil || setup.ourItems.isEmpty)
            }
        }
    }

    @ViewBuilder private var uninstallPlan: some View {
        if setup.status == nil {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Reading the current setup…").font(.caption).foregroundStyle(.secondary)
            }
        } else if let s = setup.status, !s.ok {
            ErrorText(message: s.error ?? "Could not read the setup state.")
        } else if setup.ourItems.isEmpty {
            Text("AIStatus has nothing installed for \(setup.id.displayName).")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Remove hooks will remove only what AIStatus added")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            StatusItemsView(items: setup.ourItems)
            if !setup.foreignItems.isEmpty {
                Text("Your own entries stay untouched:")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                StatusItemsView(items: setup.foreignItems)
            }
            Text("Each file is backed up before it is changed.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Menu bar

private struct MenuBarTab: View {
    @ObservedObject var hub: Hub

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if hub.enabled.isEmpty {
                Text("No tools enabled. Turn one on in Tools first.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Pinned tools are shown side by side in the menu bar, always in the order Claude, Gemini, Codex, Cursor. An unpinned tool with a session waiting for you adds a small orange dot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SetupCard {
                    ForEach(hub.enabled) { id in
                        let pinned = hub.isOnBar(id)
                        Toggle(isOn: Binding(get: { pinned }, set: { _ in hub.toggleOnBar(id) })) {
                            Text(id.displayName)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(pinned && hub.slots.count == 1)
                    }
                }
                if hub.enabled.count > 1 {
                    Text("At least one tool stays on the menu bar.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - About

private struct AboutTab: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("AIStatus").font(.title2.weight(.semibold))
                    Text("Version \(AppInfo.version)").font(.caption).foregroundStyle(.secondary)
                }
                Text("The status of your AI coding tools (Claude Code, Gemini, Codex and Cursor) in one menu bar item.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Link("github.com/mbcfranco/ai-status", destination: AppInfo.projectURL)
                    .font(.callout)

                SetupCard {
                    Text("Privacy").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text("AIStatus makes no network requests, reads no tokens and never touches the Keychain. Everything it shows comes from each tool's own local files and CLI, on this Mac.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SetupCard {
                    Text("Credits").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text("The Claude provider is based on ClaudeStatus by Rafael Silvestre (MIT License).")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Link("github.com/rafahsilvestre/ClaudeStatus", destination: AppInfo.claudeStatusURL)
                        .font(.caption)
                }
                Text("Open source under the MIT License.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
