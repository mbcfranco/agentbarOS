// SetupModel.swift
//
// Per-provider setup state shown by Onboarding and Settings > Tools: what
// `detect`, `status` and `plan` said, and the result of the last `install` /
// `uninstall`. Every call goes through SetupRunner (off the main thread).

import Foundation
import SwiftUI

/// Result of an install / uninstall, kept to show what happened.
struct SetupActionResult: Equatable {
    let command: SetupCommand
    let result: SetupResult
}

@MainActor
final class ProviderSetup: ObservableObject, Identifiable {
    let id: ProviderID
    /// The provider's Swift module is in this build (it can be enabled).
    let linked: Bool
    /// The bundle carries its setup.py.
    let available: Bool

    @Published private(set) var detect: SetupResult?
    @Published private(set) var status: SetupResult?
    @Published private(set) var plan: SetupResult?
    @Published private(set) var lastAction: SetupActionResult?
    /// Command running now; nil when idle.
    @Published private(set) var busy: SetupCommand?

    init(_ id: ProviderID) {
        self.id = id
        self.linked = ProviderFactory.isLinked(id)
        self.available = SetupRunner.isAvailable(id)
    }

    static func all() -> [ProviderID: ProviderSetup] {
        Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, ProviderSetup($0)) })
    }

    // MARK: Derived

    var found: Bool { detect?.ok == true && detect?.installed == true }
    var configured: Bool { status?.ok == true && status?.configured == true }
    var plannedChanges: [SetupChange] { plan?.ok == true ? (plan?.changes ?? []) : [] }
    var foreignItems: [SetupItem] { (status?.items ?? []).filter(\.isForeign) }
    /// What `uninstall` would remove (entries agentbarOS added).
    var ourItems: [SetupItem] { (status?.items ?? []).filter(\.isOurs) }

    var detectText: String {
        guard linked else { return "Not included in this build" }
        guard available else { return "Setup not bundled with this build" }
        guard let d = detect else { return "Checking…" }
        if !d.ok { return d.error ?? "Could not check" }
        if d.installed == true {
            if let p = d.path, !p.isEmpty { return "Found at \(p)" }
            return "Found"
        }
        return "Not found"
    }

    var statusText: String {
        guard available else { return "Setup not available" }
        guard let s = status else { return busy == .status ? "Checking…" : "" }
        if !s.ok { return s.error ?? "Could not read the setup state" }
        if s.configured == true { return "Hooks set up" }
        let items = s.items ?? []
        if items.contains(where: \.isOurs) { return "Partly set up" }
        return "Not set up"
    }

    // MARK: Commands

    func loadDetect() async {
        guard available else { detect = .notAvailable; return }
        busy = .detect
        detect = await SetupRunner.run(id, .detect)
        busy = nil
    }

    /// `status` and `plan`: both read-only, shown before anything is written.
    func loadStatusAndPlan() async {
        guard available else { status = .notAvailable; plan = .notAvailable; return }
        busy = .status
        status = await SetupRunner.run(id, .status)
        busy = .plan
        plan = await SetupRunner.run(id, .plan)
        busy = nil
    }

    func loadStatus() async {
        guard available else { status = .notAvailable; return }
        busy = .status
        status = await SetupRunner.run(id, .status)
        busy = nil
    }

    /// install or uninstall, then re-read the state.
    func apply(_ command: SetupCommand) async {
        guard available, command == .install || command == .uninstall else { return }
        busy = command
        let r = await SetupRunner.run(id, command)
        lastAction = SetupActionResult(command: command, result: r)
        busy = nil
        await loadStatusAndPlan()
    }
}
