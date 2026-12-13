// SettingsView.swift
//
// AIStatus Settings (the gear in the panel):
//   Tools     enable / disable each provider; set up or remove its hooks via
//             setup.py, always showing the plan and asking to confirm first
//   Menu bar  which enabled providers are pinned
//   About     version, project page, privacy

import AppKit
import Combine
import SwiftUI

enum AppInfo {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    static let projectURL = URL(string: "https://github.com/mbcfranco/ai-status")!
}

/// Settings tabs, each hosted on its own in the toolbar-style Settings
/// window (see AppWindows.showSettings), the same layout as native apps.
enum SettingsTab: String, CaseIterable {
    case tools, menuBar, about

    var title: String {
        switch self {
        case .tools:   return "Tools"
        case .menuBar: return "Menu Bar"
        case .about:   return "About"
        }
    }

    var symbol: String {
        switch self {
        case .tools:   return "wrench.and.screwdriver"
        case .menuBar: return "menubar.rectangle"
        case .about:   return "info.circle"
        }
    }

    var size: CGSize {
        switch self {
        case .tools:   return CGSize(width: 580, height: 560)
        case .menuBar: return CGSize(width: 580, height: 330)
        case .about:   return CGSize(width: 580, height: 400)
        }
    }

    @MainActor @ViewBuilder func view(hub: Hub, model: SettingsModel) -> some View {
        switch self {
        case .tools:   ToolsTab(hub: hub, model: model)
        case .menuBar: MenuBarTab(hub: hub)
        case .about:   AboutTab()
        }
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

struct ToolsTab: View {
    @ObservedObject var hub: Hub
    let model: SettingsModel

    var body: some View {
        Form {
            Section {
                ForEach(ProviderID.allCases) { id in
                    ToolSettingsRow(hub: hub, setup: model.setups[id]!)
                }
            } footer: {
                Text("Enabled tools appear in the panel and can be pinned to the menu bar. A disabled tool costs nothing: AIStatus stops reading it. Setting up hooks changes the tool's own settings files; you always see the plan first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                HStack {
                    Text("Setup assistant")
                    Spacer()
                    Button("Open…") { AppWindows.shared.showOnboarding() }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.load() }
    }
}

private struct ToolSettingsRow: View {
    @ObservedObject var hub: Hub
    @ObservedObject var setup: ProviderSetup
    /// Confirmation shown inline: install (with the plan) or uninstall.
    @State private var pending: SetupCommand?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(setup.id.displayName)
                    Text(setup.detectText)
                        .font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle)
                    if !setup.statusText.isEmpty {
                        Text(setup.statusText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if setup.busy != nil { ProgressView().controlSize(.small) }
                Menu("Hooks") {
                    Button("Set Up…") { ask(.install) }
                        .disabled(!setup.available || setup.busy != nil || pending != nil)
                    Button("Remove…") { ask(.uninstall) }
                        .disabled(!setup.available || setup.busy != nil || pending != nil)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!setup.available)
                Toggle("", isOn: Binding(get: { hub.isEnabled(setup.id) },
                                         set: { hub.setEnabled(setup.id, $0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!setup.linked)
            }
            if let p = pending {
                Divider()
                confirmation(p)
            } else if let a = setup.lastAction {
                Divider()
                ActionResultView(action: a)
            }
        }
        .padding(.vertical, 2)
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
                Button("Set Up") {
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
                Button("Remove Hooks") {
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

struct MenuBarTab: View {
    @ObservedObject var hub: Hub

    var body: some View {
        Form {
            if hub.enabled.isEmpty {
                Section {
                    Text("No tools enabled. Turn one on in Tools first.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(hub.enabled) { id in
                        let pinned = hub.isOnBar(id)
                        Toggle(id.displayName, isOn: Binding(get: { pinned },
                                                             set: { _ in hub.toggleOnBar(id) }))
                            .toggleStyle(.switch)
                            .disabled(pinned && hub.slots.count == 1)
                    }
                } header: {
                    Text("Show in the menu bar")
                } footer: {
                    Text("Pinned tools sit side by side, always in the order Claude, Gemini, Codex, Cursor. An unpinned tool with a session waiting for you adds a small orange dot. At least one tool stays on the menu bar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - About

struct AboutTab: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
            Text("AIStatus").font(.title2.weight(.semibold))
            Text("Version \(AppInfo.version)").font(.callout).foregroundStyle(.secondary)
            Text("The status of your AI coding tools (Claude Code, Gemini, Codex and Cursor) in one menu bar item.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            Link("github.com/mbcfranco/ai-status", destination: AppInfo.projectURL)
            GroupBox {
                Label {
                    Text("AIStatus makes no network requests, reads no tokens and never touches the Keychain. Everything it shows comes from each tool's own local files and CLI, on this Mac.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock.shield").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .padding(.top, 6)
            Spacer(minLength: 0)
            Text("Open source under the MIT License.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
