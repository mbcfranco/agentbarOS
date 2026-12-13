// Onboarding.swift
//
// First run (until `onboardingDone`): three steps in one window.
//
//   1. Tools     which AI tools are on this Mac (setup.py detect); the found
//                ones are preselected.
//   2. Setup     for each selected tool: its current state and the exact plan
//                (files and what changes) BEFORE anything is written; set up
//                one, all, or skip.
//   3. Menu bar  which enabled tools are pinned to the bar.

import Combine
import SwiftUI

@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case tools, setup, menuBar

        var title: String {
            switch self {
            case .tools:   return "Tools"
            case .setup:   return "Setup"
            case .menuBar: return "Menu bar"
            }
        }
    }

    let hub: Hub
    let setups: [ProviderID: ProviderSetup]

    @Published var step: Step = .tools
    @Published var selected: Set<ProviderID> = []
    @Published var pins: [ProviderID] = []
    @Published private(set) var detecting = true
    @Published private(set) var settingUpAll = false
    private var bag = Set<AnyCancellable>()

    init(hub: Hub) {
        self.hub = hub
        self.setups = ProviderSetup.all()
        self.selected = Set(hub.enabled)
        // The footer depends on every provider's state (e.g. all configured).
        for s in setups.values {
            s.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
    }

    var selectedOrdered: [ProviderID] { ProviderID.ordered(selected) }

    func setup(_ id: ProviderID) -> ProviderSetup { setups[id]! }

    func start() async {
        await withTaskGroup(of: Void.self) { group in
            for s in setups.values { group.addTask { await s.loadDetect() } }
        }
        // Preselect what was found (on top of anything already enabled).
        for (id, s) in setups where s.linked && s.found { selected.insert(id) }
        detecting = false
    }

    func toggle(_ id: ProviderID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func goToSetup() {
        step = .setup
        for id in selectedOrdered {
            let s = setup(id)
            Task { await s.loadStatusAndPlan() }
        }
    }

    /// Every selected tool with a setup script is configured.
    var allConfigured: Bool {
        selectedOrdered.allSatisfy { !setup($0).available || setup($0).configured }
    }

    func setUpAll() async {
        settingUpAll = true
        for id in selectedOrdered {
            let s = setup(id)
            if s.available && !s.plannedChanges.isEmpty { await s.apply(.install) }
        }
        settingUpAll = false
    }

    func goToMenuBar() {
        let saved = UserDefaults.standard.stringArray(forKey: BarSlots.defaultsKey)
        let current = hub.enabled.isEmpty ? BarSlots.load(saved, enabled: selectedOrdered)
            : BarSlots.reconcile(hub.slots, from: hub.enabled, to: selectedOrdered)
        pins = current
        step = .menuBar
    }

    func togglePin(_ id: ProviderID) { pins = BarSlots.toggle(id, in: pins) }

    func finish() {
        hub.finishOnboarding(enabled: selectedOrdered, pins: pins)
        AppWindows.shared.closeOnboarding()
    }
}

struct OnboardingView: View {
    @StateObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 8)
            Form {
                switch model.step {
                case .tools:   ToolsStep(model: model)
                case .setup:   SetupStep(model: model)
                case .menuBar: MenuBarStep(model: model)
                }
            }
            .formStyle(.grouped)
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .frame(width: 600, height: 560)
        .task { await model.start() }
    }

    private var subtitle: String {
        switch model.step {
        case .tools:
            return "Which AI coding tools do you use? agentbarOS shows only the ones you pick; the others cost nothing."
        case .setup:
            return "agentbarOS reads each tool's sessions through small hooks in the tool's own settings. Here is exactly what would change. Nothing is written until you click Set Up."
        case .menuBar:
            return "Pick the tools shown in the menu bar. The others stay one click away in the panel, and a small orange dot tells you when one of them is waiting for you."
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Welcome to agentbarOS").font(.title2.weight(.semibold))
                    Spacer()
                    Text("Step \(model.step.rawValue + 1) of \(OnboardingModel.Step.allCases.count): \(model.step.title)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            switch model.step {
            case .tools:
                Spacer()
                Button("Continue") { model.goToSetup() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selected.isEmpty || model.detecting)
            case .setup:
                if !model.allConfigured {
                    Button("Skip for Now") { model.goToMenuBar() }
                }
                Spacer()
                Button("Go Back") { model.step = .tools }
                if !model.allConfigured {
                    Button("Set Up All") { Task { await model.setUpAll() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.settingUpAll)
                } else {
                    Button("Continue") { model.goToMenuBar() }
                        .keyboardShortcut(.defaultAction)
                }
            case .menuBar:
                Spacer()
                Button("Go Back") { model.step = .setup }
                Button("Finish") { model.finish() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.pins.isEmpty)
            }
        }
        .controlSize(.large)
    }
}

// MARK: - Step 1: Tools

private struct ToolsStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Section {
            ForEach(ProviderID.allCases) { id in
                ToolRow(model: model, setup: model.setup(id))
            }
        } footer: {
            if model.detecting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Looking for the tools on this Mac…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ToolRow: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var setup: ProviderSetup

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(setup.id.displayName)
                Text(setup.detectText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let note = setup.detect?.note, !note.isEmpty {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(get: { model.selected.contains(setup.id) },
                                     set: { _ in model.toggle(setup.id) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!setup.linked)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Step 2: Setup

private struct SetupStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        ForEach(model.selectedOrdered) { id in
            Section {
                SetupRow(setup: model.setup(id), disabled: model.settingUpAll)
            }
        }
    }
}

private struct SetupRow: View {
    @ObservedObject var setup: ProviderSetup
    let disabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(setup.id.displayName).font(.headline)
                Text(setup.statusText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if setup.busy == .install {
                    ProgressView().controlSize(.small)
                }
                Button("Set Up") { Task { await setup.apply(.install) } }
                    .disabled(disabled || setup.busy != nil || !setup.available
                              || setup.plannedChanges.isEmpty)
            }
            PlanDetailsView(setup: setup)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Step 3: Menu bar

private struct MenuBarStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Section {
            ForEach(model.selectedOrdered) { id in
                let pinned = model.pins.contains(id)
                Toggle(id.displayName, isOn: Binding(get: { pinned }, set: { _ in model.togglePin(id) }))
                    .toggleStyle(.switch)
                    .disabled(pinned && model.pins.count == 1)
            }
        } header: {
            Text("Show in the menu bar")
        } footer: {
            Text("You can change tools and pins any time from the gear in the agentbarOS panel.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
