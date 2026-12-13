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
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch model.step {
                    case .tools:   ToolsStep(model: model)
                    case .setup:   SetupStep(model: model)
                    case .menuBar: MenuBarStep(model: model)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: 540, height: 520)
        .task { await model.start() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Welcome to AIStatus").font(.title2.weight(.semibold))
            HStack(spacing: 6) {
                ForEach(OnboardingModel.Step.allCases, id: \.self) { s in
                    Text("\(s.rawValue + 1). \(s.title)")
                        .font(.caption.weight(s == model.step ? .semibold : .regular))
                        .foregroundStyle(s == model.step ? Color.primary : Color.secondary)
                    if s != .menuBar {
                        Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                    }
                }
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
                Button("Back") { model.step = .tools }
                Spacer()
                if !model.allConfigured {
                    Button("Skip for now") { model.goToMenuBar() }
                    Button("Set up all") { Task { await model.setUpAll() } }
                        .disabled(model.settingUpAll)
                } else {
                    Button("Continue") { model.goToMenuBar() }
                        .keyboardShortcut(.defaultAction)
                }
            case .menuBar:
                Button("Back") { model.step = .setup }
                Spacer()
                Button("Finish") { model.finish() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.pins.isEmpty)
            }
        }
    }
}

// MARK: - Step 1: Tools

private struct ToolsStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Text("Which AI coding tools do you use? AIStatus shows only the ones you pick; the others cost nothing.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        ForEach(ProviderID.allCases) { id in
            ToolRow(model: model, setup: model.setup(id))
        }
        if model.detecting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Looking for the tools on this Mac…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ToolRow: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var setup: ProviderSetup

    var body: some View {
        SetupCard {
            Toggle(isOn: Binding(get: { model.selected.contains(setup.id) },
                                 set: { _ in model.toggle(setup.id) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(setup.id.displayName).font(.body.weight(.medium))
                    Text(setup.detectText)
                        .font(.caption)
                        .foregroundStyle(setup.found ? Color.primary : Color.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let note = setup.detect?.note, !note.isEmpty {
                        Text(note).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!setup.linked)
        }
    }
}

// MARK: - Step 2: Setup

private struct SetupStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Text("AIStatus reads each tool's sessions through small hooks in the tool's own settings. Here is exactly what would change. Nothing is written until you click Set up.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        ForEach(model.selectedOrdered) { id in
            SetupRow(setup: model.setup(id), disabled: model.settingUpAll)
        }
    }
}

private struct SetupRow: View {
    @ObservedObject var setup: ProviderSetup
    let disabled: Bool

    var body: some View {
        SetupCard {
            HStack {
                Text(setup.id.displayName).font(.body.weight(.medium))
                Text(setup.statusText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if setup.busy == .install {
                    ProgressView().controlSize(.small)
                }
                Button("Set up") { Task { await setup.apply(.install) } }
                    .disabled(disabled || setup.busy != nil || !setup.available
                              || setup.plannedChanges.isEmpty)
            }
            PlanDetailsView(setup: setup)
        }
    }
}

// MARK: - Step 3: Menu bar

private struct MenuBarStep: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Text("Pick the tools shown in the menu bar. The others stay one click away in the panel, and a small orange dot tells you when one of them is waiting for you.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        SetupCard {
            ForEach(model.selectedOrdered) { id in
                let pinned = model.pins.contains(id)
                Toggle(isOn: Binding(get: { pinned }, set: { _ in model.togglePin(id) })) {
                    Text(id.displayName)
                }
                .toggleStyle(.checkbox)
                .disabled(pinned && model.pins.count == 1)
            }
        }
        Text("You can change tools and pins any time from the gear in the AIStatus panel.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
