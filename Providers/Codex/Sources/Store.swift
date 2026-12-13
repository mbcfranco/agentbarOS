// Store.swift
//
// UserDefaults settings, 2fps icon animation pulse, and multi-account Store
// coordinating disk snapshots, Codex app-server RPC queries, SQLite thread state,
// and incremental rollout transcripts.

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Preferences (~/Library/Preferences/local.codexbar.plist)

final class Settings: ObservableObject {
    static let shared = Settings()

    static let minListHeight: Double = 100
    static let maxListHeight: Double = 420

    #if EMBEDDED
    // Inside the unified AIStatus app every provider keeps its own preferences
    // domain (the same one the standalone app uses), so keys never collide.
    private let ud = UserDefaults(suiteName: "io.github.mbcfranco.aistatus.codex") ?? .standard
    #else
    private let ud = UserDefaults.standard
    #endif

    @Published var barMode: BarMode {
        didSet { ud.set(barMode.rawValue, forKey: "barMode") }
    }
    @Published var barAccountPolicy: BarAccountPolicy {
        didSet { ud.set(barAccountPolicy.rawValue, forKey: "barAccountPolicy") }
    }
    @Published var barGroupPolicy: BarGroupPolicy {
        didSet { ud.set(barGroupPolicy.rawValue, forKey: "barGroupPolicy") }
    }
    @Published var showAccountTag: Bool {
        didSet { ud.set(showAccountTag, forKey: "showAccountTag") }
    }
    @Published var animateIcon: Bool {
        didSet { ud.set(animateIcon, forKey: "animateIcon") }
    }
    @Published var language: AppLanguage {
        didSet { ud.set(language.rawValue, forKey: "language") }
    }
    @Published var costWindow: Int {
        didSet { ud.set(costWindow, forKey: "costWindow") }
    }
    @Published var listHeight: Double {
        didSet { ud.set(listHeight, forKey: "listHeight") }
    }
    /// Selected account email in the panel, or nil for "All".
    @Published var selectedAccountEmail: String? {
        didSet {
            if let email = selectedAccountEmail {
                ud.set(email, forKey: "selectedAccountEmail")
            } else {
                ud.removeObject(forKey: "selectedAccountEmail")
            }
        }
    }
    @Published var accountAliases: [String: String] {
        didSet { ud.set(accountAliases, forKey: "accountAliases") }
    }
    /// Accounts the user chose to hide everywhere in the UI (quota, menu bar, sessions, cost).
    @Published var hiddenAccounts: Set<String> {
        didSet { ud.set(Array(hiddenAccounts).sorted(), forKey: "hiddenAccounts") }
    }

    private init() {
        self.barMode = BarMode(rawValue: ud.string(forKey: "barMode") ?? "") ?? .fiveHour
        self.barAccountPolicy = BarAccountPolicy(rawValue: ud.string(forKey: "barAccountPolicy") ?? "") ?? .selectedOrActive
        self.barGroupPolicy = BarGroupPolicy(rawValue: ud.string(forKey: "barGroupPolicy") ?? "") ?? .codex
        self.showAccountTag = ud.object(forKey: "showAccountTag") as? Bool ?? false
        self.animateIcon = ud.object(forKey: "animateIcon") as? Bool ?? true
        self.language = AppLanguage(rawValue: ud.string(forKey: "language") ?? "") ?? .system
        let cw = ud.integer(forKey: "costWindow")
        self.costWindow = (cw == 1 || cw == 7 || cw == 30) ? cw : 7
        let lh = ud.double(forKey: "listHeight")
        self.listHeight = (lh >= Self.minListHeight && lh <= Self.maxListHeight) ? lh : 170
        self.selectedAccountEmail = ud.string(forKey: "selectedAccountEmail")
        self.accountAliases = (ud.dictionary(forKey: "accountAliases") as? [String: String]) ?? [:]
        self.hiddenAccounts = Set((ud.stringArray(forKey: "hiddenAccounts") ?? []).map { $0.lowercased() })
    }

    func isHidden(_ email: String) -> Bool { hiddenAccounts.contains(email.lowercased()) }

    func setHidden(_ hidden: Bool, for email: String) {
        var next = hiddenAccounts
        let email = email.lowercased()
        if hidden {
            next.insert(email)
            if selectedAccountEmail == email { selectedAccountEmail = nil }
        } else {
            next.remove(email)
        }
        hiddenAccounts = next
    }

    func setAlias(_ alias: String, for email: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = accountAliases
        if trimmed.isEmpty {
            next.removeValue(forKey: email)
        } else {
            next[email] = trimmed
        }
        accountAliases = next
    }
}

// MARK: - 2fps animation pulse (zero CPU when idle/done)

final class Pulse: ObservableObject {
    @Published var phase: Int = 0
    private var timer: Timer?

    func sync(with state: SessionState) {
        let shouldAnimate = Settings.shared.animateIcon && (state == .working || state == .waiting)
        if shouldAnimate {
            guard timer == nil else { return }
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.phase = (self.phase + 1) % 4
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            timer?.invalidate()
            timer = nil
            if phase != 0 { phase = 0 }
        }
    }
}

// MARK: - Multi-account Store

public final class Store: ObservableObject {
    @Published var accounts: [AccountState] = []
    @Published var sessions: [Session] = []
    @Published var cliStatus: CLIStatus = .ok
    @Published var costTick: Int = 0

    let pulse = Pulse()
    let cost = CostStore()

    private let ioQueue = DispatchQueue(label: "local.codexbar.io", qos: .utility)
    private let cliQueue = DispatchQueue(label: "local.codexbar.cli", qos: .utility)
    private let costQueue = DispatchQueue(label: "local.codexbar.cost", qos: .utility)

    // Strictly owned by ioQueue (never read or written on main or cliQueue).
    private var accountMap: [String: AccountState] = [:]
    private var activeRPCAccount: String?
    private var lastCLIFetch: Date = .distantPast
    private var nextCLIRetry: Date = .distantPast
    private var backoffSeconds: TimeInterval = K.cliBackoffFloor
    private var cliFetchInFlight = false

    // Strictly owned by main thread.
    private var lastCostScan: Date = .distantPast

    private var tickTimer: Timer?
    private var settingsCancellable: AnyCancellable?

    public init() {
        settingsCancellable = Settings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.objectWillChange.send()
            }
        }

        // Initial load: disk + SQLite threads immediately, then Codex RPC & rollout transcripts.
        refreshDiskAndPassive()
        maybeFetchCLI(force: true)
        scheduleCostScan(force: true)

        let t = Timer(timeInterval: K.fileInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        // .common keeps updates flowing while the MenuBarExtra popover is open.
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    deinit {
        tickTimer?.invalidate()
    }

    // MARK: Public actions

    var isPanelOpen = false
    var barWidthFloor: CGFloat = 0

    func panelDidClose() {
        isPanelOpen = false
        barWidthFloor = 0
        objectWillChange.send()
    }

    func panelBecameVisible() {
        guard !isPanelOpen else { return }
        isPanelOpen = true
        barWidthFloor = MenuIcon.image(
            state: headline, text: menuText, tint: menuBarTint, phase: 0
        ).size.width
    }

    func panelDidOpen() {
        panelBecameVisible()
        refreshDiskAndPassive()
        maybeFetchCLI(force: false, minInterval: K.panelRefreshFloor)
        scheduleCostScan(force: false)
    }

    func refreshNow() {
        refreshDiskAndPassive()
        maybeFetchCLI(force: true, minInterval: 0)
        scheduleCostScan(force: true)
    }

    // MARK: Derived views

    var visibleAccounts: [AccountState] {
        let hidden = Settings.shared.hiddenAccounts
        return accounts.filter { !hidden.contains($0.email.lowercased()) }
    }

    var hiddenAccountCount: Int {
        let hidden = Settings.shared.hiddenAccounts
        return accounts.filter { hidden.contains($0.email.lowercased()) }.count
    }

    var selectedAccount: AccountState? {
        guard let email = Settings.shared.selectedAccountEmail else { return nil }
        return visibleAccounts.first { $0.email == email }
    }

    var hasExtraQuotaBuckets: Bool {
        visibleAccounts.contains { !$0.groups.extras.isEmpty }
    }

    var menuBarAccount: AccountState? {
        let accounts = visibleAccounts
        guard !accounts.isEmpty else { return nil }
        let s = Settings.shared
        switch s.barAccountPolicy {
        case .selectedOrActive:
            if let sel = selectedAccount, sel.groups.hasData { return sel }
            if let active = accounts.first(where: { $0.isSignedInNow && $0.groups.hasData }) {
                return active
            }
            if let anySignedIn = accounts.first(where: { $0.isSignedInNow }) {
                return anySignedIn
            }
            return accounts.first
        case .highestUsage:
            let window: QuotaWindowKind = (s.barMode == .weekly) ? .weekly : .fiveHour
            return accounts.max { a, b in
                let la = a.primaryLimit(groupPolicy: s.barGroupPolicy, window: window)?.effectiveUsedPct ?? -1
                let lb = b.primaryLimit(groupPolicy: s.barGroupPolicy, window: window)?.effectiveUsedPct ?? -1
                return la < lb
            }
        }
    }

    var visibleSessions: [Session] {
        let hidden = Settings.shared.hiddenAccounts
        return sessions.filter { s in
            guard let acc = s.account else { return true }
            return !hidden.contains(acc.lowercased())
        }
    }

    var filteredSessions: [Session] {
        guard let email = Settings.shared.selectedAccountEmail else { return visibleSessions }
        return visibleSessions.filter { $0.account == email }
    }

    var headline: SessionState {
        visibleSessions.first?.state ?? .idle
    }

    var menuText: String {
        let s = Settings.shared
        if s.barMode == .iconOnly { return "" }

        let account = menuBarAccount
        let tagPrefix: String
        if s.showAccountTag, let acc = account {
            tagPrefix = "\(acc.displayName(aliases: s.accountAliases)) · "
        } else {
            tagPrefix = ""
        }

        switch s.barMode {
        case .iconOnly:
            return ""
        case .todayCost:
            let rep = cost.report(
                days: 1,
                accountFilter: s.selectedAccountEmail,
                excludedAccounts: s.hiddenAccounts,
                aliases: s.accountAliases
            )
            if rep.unpricedOnly {
                return tagPrefix + Tokens.short(rep.total.tokens) + " tok"
            }
            return tagPrefix + Money.full(rep.total.cost)
        case .fiveHour:
            guard let lim = account?.primaryLimit(groupPolicy: s.barGroupPolicy, window: .fiveHour),
                  !lim.rolledOver else {
                return tagPrefix.isEmpty ? "" : String(tagPrefix.dropLast(3))
            }
            return "\(tagPrefix)\(Int(lim.usedPct.rounded()))%"
        case .weekly:
            guard let lim = account?.primaryLimit(groupPolicy: s.barGroupPolicy, window: .weekly),
                  !lim.rolledOver else {
                return tagPrefix.isEmpty ? "" : String(tagPrefix.dropLast(3))
            }
            return "\(tagPrefix)\(Int(lim.usedPct.rounded()))%"
        case .reset:
            guard let lim = account?.primaryLimit(groupPolicy: s.barGroupPolicy, window: .fiveHour),
                  let label = Self.resetLabel(lim) else {
                return ""
            }
            return tagPrefix + label
        case .usageAndReset:
            guard let lim = account?.primaryLimit(groupPolicy: s.barGroupPolicy, window: .fiveHour) else {
                return ""
            }
            let pctPart = lim.rolledOver ? nil : "\(Int(lim.usedPct.rounded()))%"
            let rstPart = Self.resetLabel(lim)
            switch (pctPart, rstPart) {
            case (let p?, let r?): return "\(tagPrefix)\(p) | \(r)"
            case (let p?, nil):    return "\(tagPrefix)\(p)"
            case (nil, let r?):    return "\(tagPrefix)\(r)"
            case (nil, nil):       return ""
            }
        }
    }

    /// Unified menu bar color applied to BOTH the Codex emblem and the adjacent
    /// metric text so quota thresholds and session events stay visually synchronized.
    static func resolveBarTint(
        sessionState: SessionState,
        quotaSeverity: Severity?,
        isStale: Bool
    ) -> NSColor {
        if !isStale, quotaSeverity == .critical { return .barCritical }
        if (!isStale && quotaSeverity == .warning) || sessionState == .waiting {
            return .systemOrange
        }
        if sessionState == .done { return .systemGreen }
        if isStale { return .barStale }
        return .labelColor
    }

    var menuBarTint: NSColor {
        let s = Settings.shared
        guard let acc = menuBarAccount else {
            return Self.resolveBarTint(sessionState: headline, quotaSeverity: nil, isStale: false)
        }
        let window: QuotaWindowKind = (s.barMode == .weekly) ? .weekly : .fiveHour
        let limit = acc.primaryLimit(groupPolicy: s.barGroupPolicy, window: window)
        let activeLimit = (limit?.rolledOver == false) ? limit : nil
        let showsQuota = (s.barMode == .fiveHour || s.barMode == .weekly || s.barMode == .usageAndReset)
        let stale = showsQuota && (acc.isStale || activeLimit == nil)
        let severity = acc.isStale ? nil : activeLimit?.severity
        return Self.resolveBarTint(
            sessionState: headline,
            quotaSeverity: severity,
            isStale: stale
        )
    }

    static func resetLabel(_ lim: Limit) -> String? {
        if lim.rolledOver { return nil }
        if lim.notStarted { return L10n.onNextUse }
        guard let r = lim.resetsAt else { return nil }
        return compactCountdown(until: r)
    }

    static func compactCountdown(until date: Date) -> String {
        let secs = max(0, Int(date.timeIntervalSinceNow))
        if secs < 60 { return "<1m" }
        let d = secs / 86400
        let h = (secs % 86400) / 3600
        let m = (secs % 3600) / 60
        if d > 0 { return "\(d)d\(h)h" }
        if h > 0 { return String(format: "%dh%02d", h, m) }
        return "\(m)m"
    }

    // MARK: Periodic tick

    private func tick() {
        refreshDiskAndPassive()
        maybeFetchCLI(force: false, minInterval: K.cliInterval)
        scheduleCostScan(force: false)
    }

    // MARK: Disk & passive readers

    private func refreshDiskAndPassive() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }

            let savedSnapshots = DiskStateReader.readSavedAccountSnapshots()
            let accountIdMap = DiskStateReader.readAccountIdMap()
            var hookSessions = DiskStateReader.readSessions()

            let cutoff = Date().addingTimeInterval(-K.staleAfter)
            let dbThreads = CodexStateDBReader.readThreads(since: cutoff)

            // Attach titles & accounts from SQLite threads / cost scanner to hook sessions.
            let threadById = Dictionary(uniqueKeysWithValues: dbThreads.map { ($0.id, $0) })
            for i in hookSessions.indices {
                let sid = hookSessions[i].id
                if hookSessions[i].title == nil {
                    if let t = threadById[sid], !t.title.isEmpty {
                        hookSessions[i].title = t.title
                    } else {
                        hookSessions[i].title = self.cost.titleForSession(sid)
                    }
                }
            }

            // Merge recent SQLite threads that don't have a hook session file yet
            // (useful before hooks are trusted or for IDE/App sessions).
            let existingIds = Set(hookSessions.map { $0.id })
            var mergedSessions = hookSessions
            for t in dbThreads where !existingIds.contains(t.id) {
                let project = t.cwd.isEmpty ? "" : URL(fileURLWithPath: t.cwd).lastPathComponent
                let resolvedEmail = t.creatorAccountId.flatMap { accountIdMap[$0] } ?? self.activeRPCAccount
                mergedSessions.append(Session(
                    id: t.id,
                    project: project,
                    state: .idle,
                    label: "",
                    model: t.model,
                    contextPct: nil,
                    updatedAt: t.updatedAt,
                    title: t.title.isEmpty ? nil : t.title,
                    cwd: t.cwd,
                    surface: t.surface,
                    account: resolvedEmail,
                    transcriptPath: t.rolloutPath
                ))
            }

            mergedSessions.sort {
                if $0.state.priority != $1.state.priority {
                    return $0.state.priority < $1.state.priority
                }
                return $0.updatedAt > $1.updatedAt
            }

            // Ensure all known accounts exist and merge saved snapshots.
            for snap in savedSnapshots {
                self.mergeSnapshot(snap)
            }

            // Merge passive rate-limit observation from rollout logs if newer.
            if let passive = self.cost.latestPassiveLimits {
                let resolvedEmail: String?
                if let aid = passive.accountId, let em = accountIdMap[aid] {
                    resolvedEmail = em
                } else {
                    resolvedEmail = self.activeRPCAccount
                }
                if let email = resolvedEmail, !email.isEmpty {
                    let snap = AccountQuotaSnapshot(
                        email: email,
                        accountId: passive.accountId,
                        planTier: "",
                        workspaceName: "",
                        groups: passive.groups,
                        source: .rolloutLog,
                        at: passive.at,
                        surface: passive.surface
                    )
                    self.mergeSnapshot(snap)
                }
            }

            // Recompute live surfaces from active RPC account + recent sessions.
            var liveSurfaces: [String: Set<Surface>] = [:]
            if let active = self.activeRPCAccount {
                liveSurfaces[active, default: []].insert(.cli)
            }
            for s in mergedSessions {
                if let acc = s.account {
                    liveSurfaces[acc, default: []].insert(s.surface)
                }
            }
            for email in self.accountMap.keys {
                self.accountMap[email]?.activeSurfaces = liveSurfaces[email] ?? []
            }

            let ordered = self.sortedAccounts()
            DispatchQueue.main.async {
                self.accounts = ordered
                self.sessions = mergedSessions
                self.pulse.sync(with: self.headline)
            }
        }
    }

    // MARK: Codex RPC usage fetch (`codex app-server --listen stdio://`)

    private func maybeFetchCLI(
        force: Bool,
        minInterval: TimeInterval = 0
    ) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let now = Date()
            if self.cliFetchInFlight { return }

            if force {
                self.nextCLIRetry = .distantPast
            } else {
                if now < self.nextCLIRetry { return }
                if minInterval > 0 && now.timeIntervalSince(self.lastCLIFetch) < minInterval {
                    return
                }
            }

            self.cliFetchInFlight = true

            // Run subprocess off ioQueue so disk session polling (5s) never stalls.
            self.cliQueue.async { [weak self] in
                let result = CodexRPCProvider.fetchUsage()
                guard let self = self else { return }
                self.ioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.cliFetchInFlight = false
                    self.lastCLIFetch = Date()

                    switch result {
                    case .ok(let snap):
                        self.backoffSeconds = K.cliBackoffFloor
                        self.nextCLIRetry = .distantPast
                        self.activeRPCAccount = snap.email
                        if let aid = snap.accountId, !aid.isEmpty {
                            DiskStateReader.writeAccountIdMapping(accountId: aid, email: snap.email)
                        }
                        self.mergeSnapshot(snap)
                        self.accountMap[snap.email]?.activeSurfaces.insert(.cli)
                        if let merged = self.accountMap[snap.email] {
                            DiskStateReader.writeAccountSnapshot(merged)
                        }
                        let ordered = self.sortedAccounts()
                        DispatchQueue.main.async {
                            self.cliStatus = .ok
                            self.accounts = ordered
                        }
                    case .binaryNotFound:
                        self.nextCLIRetry = Date().addingTimeInterval(K.cliInterval)
                        DispatchQueue.main.async {
                            self.cliStatus = .binaryNotFound
                        }
                    case .signedOut:
                        self.activeRPCAccount = nil
                        self.nextCLIRetry = Date().addingTimeInterval(K.cliInterval)
                        DispatchQueue.main.async {
                            self.cliStatus = .signedOut
                        }
                    case .failed(let msg):
                        let retryAt = Date().addingTimeInterval(self.backoffSeconds)
                        self.nextCLIRetry = retryAt
                        self.backoffSeconds = min(self.backoffSeconds * 2, K.cliBackoffCeiling)
                        DispatchQueue.main.async {
                            if msg.contains("429") || msg.lowercased().contains("rate") {
                                self.cliStatus = .backedOff(until: retryAt)
                            } else {
                                self.cliStatus = .failed(msg)
                            }
                        }
                    }
                }
            }
        }
    }

    private func scheduleCostScan(force: Bool) {
        let now = Date()
        if !force && now.timeIntervalSince(lastCostScan) < K.costInterval { return }
        lastCostScan = now
        costQueue.async { [weak self] in
            guard let self = self else { return }
            self.cost.scan()
            DispatchQueue.main.async {
                self.costTick += 1
            }
        }
    }

    // MARK: Timestamp-based merge with safe future reset inheritance

    private func mergeSnapshot(_ snap: AccountQuotaSnapshot) {
        var cur = accountMap[snap.email] ?? AccountState(email: snap.email)

        if let aid = snap.accountId, !aid.isEmpty {
            cur.accountId = aid
        }
        if !snap.planTier.isEmpty {
            cur.planTier = snap.planTier
        }
        if !snap.workspaceName.isEmpty {
            cur.workspaceName = snap.workspaceName
        }
        if let surface = snap.surface {
            cur.activeSurfaces.insert(surface)
        }

        if snap.groups.hasData {
            let incomingAt = snap.at ?? Date()
            let curAt = cur.at ?? .distantPast

            cur.groups.codex.fiveHour = Self.mergeLimit(existing: cur.groups.codex.fiveHour, incoming: snap.groups.codex.fiveHour)
            cur.groups.codex.weekly = Self.mergeLimit(existing: cur.groups.codex.weekly, incoming: snap.groups.codex.weekly)

            if !snap.groups.extras.isEmpty {
                var byId = Dictionary(uniqueKeysWithValues: cur.groups.extras.map { ($0.id, $0) })
                for ex in snap.groups.extras {
                    if var prev = byId[ex.id] {
                        prev.name = ex.name
                        prev.pair.fiveHour = Self.mergeLimit(existing: prev.pair.fiveHour, incoming: ex.pair.fiveHour)
                        prev.pair.weekly = Self.mergeLimit(existing: prev.pair.weekly, incoming: ex.pair.weekly)
                        byId[ex.id] = prev
                    } else {
                        byId[ex.id] = ex
                    }
                }
                cur.groups.extras = byId.values.sorted { $0.id < $1.id }
            }

            if incomingAt >= curAt {
                if let c = snap.groups.credits { cur.groups.credits = c }
                cur.groups.resetCreditsAvailable = snap.groups.resetCreditsAvailable
                cur.at = incomingAt
                cur.source = snap.source
            }
        } else if cur.source == .none {
            cur.source = snap.source
            cur.at = snap.at
        }

        accountMap[snap.email] = cur
    }

    /// Always picks the fresher limit by timestamp; inherits `resetsAt` ONLY if it is in the future.
    static func mergeLimit(existing: Limit?, incoming: Limit?, now: Date = Date()) -> Limit? {
        guard let inc = incoming else { return existing }
        guard let ex = existing else { return inc }

        let incAt = inc.updatedAt ?? now
        let exAt = ex.updatedAt ?? .distantPast
        let winner = incAt >= exAt ? inc : ex
        let loser = incAt >= exAt ? ex : inc

        var result = winner
        if result.resetsAt == nil, let fallbackReset = loser.resetsAt, fallbackReset > now {
            result.resetsAt = fallbackReset
        }
        return result
    }

    private func sortedAccounts() -> [AccountState] {
        accountMap.values.sorted { a, b in
            if a.isSignedInNow != b.isSignedInNow { return a.isSignedInNow }
            let atA = a.at ?? .distantPast
            let atB = b.at ?? .distantPast
            if atA != atB { return atA > atB }
            return a.email < b.email
        }
    }
}
