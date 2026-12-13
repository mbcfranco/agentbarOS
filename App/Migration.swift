// Migration.swift
//
// One-time move of preferences from the older standalone apps into agentbarOS.
//
//   local.claudebar  -> io.github.mbcfranco.aistatus.claude
//   local.geminibar  -> io.github.mbcfranco.aistatus.gemini
//   local.codexbar   -> io.github.mbcfranco.aistatus.codex
//   local.aistatus   barSlots -> the app's own defaults
//
// A provider suite is only filled when it is still empty, so a choice made in
// agentbarOS is never overwritten. Legacy domains are only read, never deleted
// or changed. The rules are pure (PrefsMigration.plan) and run against a
// PrefsDomains store, so tests use an in-memory one.

import Foundation

/// Read / write access to whole preference domains.
protocol PrefsDomains {
    /// Keys stored in the domain itself (no global or registration defaults);
    /// nil when the domain does not exist.
    func read(_ domain: String) -> [String: Any]?
    func write(_ values: [String: Any], to domain: String)
}

/// The real store: every domain is opened with UserDefaults(suiteName:).
/// `appDomain` (the app's own bundle id) goes through UserDefaults.standard,
/// because a suite named after the main bundle id is not allowed.
struct SystemPrefsDomains: PrefsDomains {
    var appDomain: String = PrefsMigration.appDomain

    private func isApp(_ domain: String) -> Bool {
        domain == appDomain || domain == Bundle.main.bundleIdentifier
    }

    func read(_ domain: String) -> [String: Any]? {
        if isApp(domain) {
            return UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? domain)
        }
        return UserDefaults(suiteName: domain)?.persistentDomain(forName: domain)
    }

    func write(_ values: [String: Any], to domain: String) {
        guard let ud = isApp(domain) ? UserDefaults.standard : UserDefaults(suiteName: domain) else { return }
        for (k, v) in values { ud.set(v, forKey: k) }
    }
}

enum PrefsMigration {
    static let appDomain = "io.github.mbcfranco.aistatus"
    static let legacyAppDomain = "local.aistatus"
    /// Set in the app's defaults once the migration ran.
    static let doneKey = "prefsMigrated"

    /// Standalone app domain for each provider that had one.
    static let legacyDomains: [ProviderID: String] = [
        .claude: "local.claudebar",
        .gemini: "local.geminibar",
        .codex: "local.codexbar",
    ]

    /// System-written keys that only made sense to the old app (window
    /// frames, status item positions, ...).
    static func isSystemKey(_ key: String) -> Bool {
        key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple.")
    }

    /// Pure rule: what to copy into `target` from `legacy`. Nothing when the
    /// target already holds anything of its own or there is nothing to copy.
    static func plan(target: [String: Any]?, legacy: [String: Any]?) -> [String: Any] {
        let own = (target ?? [:]).keys.filter { !isSystemKey($0) }
        guard own.isEmpty, let legacy = legacy else { return [:] }
        return legacy.filter { !isSystemKey($0.key) }
    }

    /// What `run` copied, for logging and tests.
    struct Report: Equatable {
        var providers: [ProviderID] = []
        var barSlots = false
    }

    /// Runs once (guarded by `doneKey` in the app domain). Never deletes or
    /// changes a legacy domain.
    @discardableResult
    static func run(_ store: PrefsDomains) -> Report {
        var report = Report()
        let app = store.read(appDomain) ?? [:]
        if app[doneKey] as? Bool == true { return report }

        for id in ProviderID.allCases {
            guard let legacyName = legacyDomains[id] else { continue }
            let copy = plan(target: store.read(id.defaultsSuite), legacy: store.read(legacyName))
            if !copy.isEmpty {
                store.write(copy, to: id.defaultsSuite)
                report.providers.append(id)
            }
        }

        var appWrites: [String: Any] = [doneKey: true]
        if app[BarSlots.defaultsKey] == nil,
           let slots = store.read(legacyAppDomain)?[BarSlots.defaultsKey] as? [String], !slots.isEmpty {
            appWrites[BarSlots.defaultsKey] = slots
            report.barSlots = true
        }
        store.write(appWrites, to: appDomain)
        return report
    }
}
