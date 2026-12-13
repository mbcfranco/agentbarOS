// Store.swift
//
// UserDefaults settings, 2fps icon animation pulse, and multi-account Store
// coordinating disk snapshots, IDE/App passive state, agy CLI queries, and transcripts.

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Preferences (~/Library/Preferences/local.geminibar.plist)

final class Settings: ObservableObject {
    static let shared = Settings()

    static let minListHeight: Double = 100
    static let maxListHeight: Double = 420

    #if EMBEDDED
    // Inside the unified AIStatus app every provider keeps its own preferences
    // domain (the same one the standalone app uses), so keys never collide.
    private let ud = UserDefaults(suiteName: "io.github.mbcfranco.aistatus.gemini") ?? .standard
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
        self.barGroupPolicy = BarGroupPolicy(rawValue: ud.string(forKey: "barGroupPolicy") ?? "") ?? .gemini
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

    private let ioQueue = DispatchQueue(label: "local.geminibar.io", qos: .utility)
    private let cliQueue = DispatchQueue(label: "local.geminibar.cli", qos: .utility)
    private let costQueue = DispatchQueue(label: "local.geminibar.cost", qos: .utility)

    // Strictly owned by ioQueue (never read or written on main or cliQueue).
    private var accountMap: [String: AccountState] = [:]
    private var activeCLIAccount: String?
    private var lastCLIFetch: Date = .distantPast
    private var nextCLIRetry: Date = .distantPast
    private var backoffSeconds: TimeInterval = K.cliBackoffFloor
    private var cliFetchInFlight = false

    // Strictly owned by main thread.
    private var lastCostScan: Date = .distantPast

    private var tickTimer: Timer?
    private var settingsCancellable: AnyCancellable?

    public init() {
        // Trigger UI redraws when language or display preferences change.
        settingsCancellable = Settings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.objectWillChange.send()
            }
        }

        // Initial load: disk + IDE/App state immediately, then CLI usage & transcripts.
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

    /// True while the panel window is on screen. Not @Published: only read by the
    /// menu bar label, which re-renders on its own triggers.
    var isPanelOpen = false
    /// Widest status item drawn while the panel is open; the item never gets
    /// narrower than this until the panel closes, so the window stays put.
    var barWidthFloor: CGFloat = 0

    func panelDidClose() {
        isPanelOpen = false
        barWidthFloor = 0
        objectWillChange.send() // let the status item shrink back to its natural width
    }

    /// Pin the status item's current width as the floor for this panel session.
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
        maybeFetchCLI(force: false, minInterval: K.panelRefreshFloor, respectPassiveFresh: false)
        scheduleCostScan(force: false)
    }

    func refreshNow() {
        refreshDiskAndPassive()
        maybeFetchCLI(force: true, minInterval: 0, respectPassiveFresh: false)
        scheduleCostScan(force: true)
    }

    // MARK: Derived views

    /// Accounts shown in the UI (everything except the ones the user hid).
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

    /// Account rendered in the macOS menu bar according to the user's policy.
    var menuBarAccount: AccountState? {
        let accounts = visibleAccounts
        guard !accounts.isEmpty else { return nil }
        let s = Settings.shared
        switch s.barAccountPolicy {
        case .selectedOrActive:
            // A selected account without quota data (e.g. an old, signed-out
            // account) would leave the bar with just the icon; show the active
            // account's numbers instead.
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

    /// Sessions not owned by a hidden account (sessions without a known account stay visible).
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
                // No public price: show today's tokens instead of a dash.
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

    /// Unified menu bar color applied to BOTH the Antigravity arch and the adjacent
    /// metric text so quota thresholds and session events stay visually synchronized.
    /// Precedence: critical quota (>=85%, red) > warning quota (>=60%) or waiting
    /// session (orange) > done session (green) > stale quota > monochrome labelColor.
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

    /// Bar text for the 5h timer: the countdown, "on use" when the window has
    /// not started (0% has no reset time by definition, and a bare "0%" looked
    /// like a bug), or nil when there is nothing honest to show.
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
        maybeFetchCLI(force: false, minInterval: K.cliInterval, respectPassiveFresh: true)
        scheduleCostScan(force: false)
    }

    // MARK: Disk & passive readers

    private func refreshDiskAndPassive() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }

            let googleAccounts = DiskStateReader.readGoogleAccounts()
            let savedSnapshots = DiskStateReader.readSavedAccountSnapshots()
            let ideSnap = IDEStateReader.readSnapshot(dbURL: K.ideStateDB, surface: .ide)
            let appSnap = IDEStateReader.readSnapshot(dbURL: K.appStateDB, surface: .app)
            var diskSessions = DiskStateReader.readSessions()

            // Attach transcript/summary titles to sessions lacking one.
            for i in diskSessions.indices where diskSessions[i].title == nil {
                diskSessions[i].title = self.cost.titleForConversation(diskSessions[i].id)
            }

            // Recompute active surfaces from current live observations.
            var liveSurfaces: [String: Set<Surface>] = [:]
            if let cliEmail = googleAccounts.active {
                liveSurfaces[cliEmail, default: []].insert(.cli)
                self.activeCLIAccount = cliEmail
            }
            if let ide = ideSnap {
                liveSurfaces[ide.email, default: []].insert(.ide)
            }
            if let app = appSnap {
                liveSurfaces[app.email, default: []].insert(.app)
            }

            // Ensure all known accounts exist in map.
            var knownEmails = Set(googleAccounts.all)
            for s in savedSnapshots { knownEmails.insert(s.email) }
            if let ide = ideSnap { knownEmails.insert(ide.email) }
            if let app = appSnap { knownEmails.insert(app.email) }

            for email in knownEmails {
                if self.accountMap[email] == nil {
                    self.accountMap[email] = AccountState(email: email)
                }
            }

            // Merge snapshots by freshness.
            for snap in savedSnapshots {
                self.mergeSnapshot(snap)
            }
            if let ide = ideSnap { self.mergeSnapshot(ide) }
            if let app = appSnap { self.mergeSnapshot(app) }

            // Update active surfaces on all accounts.
            for email in self.accountMap.keys {
                self.accountMap[email]?.activeSurfaces = liveSurfaces[email] ?? []
            }

            let ordered = self.sortedAccounts()
            DispatchQueue.main.async {
                self.accounts = ordered
                self.sessions = diskSessions
                self.pulse.sync(with: self.headline)
            }
        }
    }

    // MARK: CLI usage fetch (`agy usage --json`)

    private func maybeFetchCLI(
        force: Bool,
        minInterval: TimeInterval = 0,
        respectPassiveFresh: Bool = false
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
                // A fresh statusLine snapshot makes `agy usage` redundant, but
                // only if it also carries the reset times: a fresh percentage
                // with a missing or expired countdown still needs the CLI.
                if respectPassiveFresh,
                   let email = self.activeCLIAccount,
                   let acc = self.accountMap[email],
                   acc.source == .statusline,
                   let at = acc.at,
                   now.timeIntervalSince(at) < K.passiveFresh,
                   acc.groups.countdownsSettled(now: now) {
                    return
                }
            }

            self.cliFetchInFlight = true

            // Run subprocess off ioQueue so disk session polling (5s) never stalls
            // while `agy login --status` + `agy usage --json` execute.
            self.cliQueue.async { [weak self] in
                let result = AgyCLIProvider.fetchUsage()
                guard let self = self else { return }
                self.ioQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.cliFetchInFlight = false
                    self.lastCLIFetch = Date()

                    switch result {
                    case .ok(let snap):
                        self.backoffSeconds = K.cliBackoffFloor
                        self.nextCLIRetry = .distantPast
                        self.activeCLIAccount = snap.email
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

        if !snap.planTier.isEmpty {
            cur.planTier = snap.planTier
        }
        if let surface = snap.surface {
            cur.activeSurfaces.insert(surface)
        }

        if snap.groups.hasData {
            let incomingAt = snap.at ?? Date()
            let curAt = cur.at ?? .distantPast

            cur.groups.gemini.fiveHour = Self.mergeLimit(existing: cur.groups.gemini.fiveHour, incoming: snap.groups.gemini.fiveHour)
            cur.groups.gemini.weekly = Self.mergeLimit(existing: cur.groups.gemini.weekly, incoming: snap.groups.gemini.weekly)
            cur.groups.thirdParty.fiveHour = Self.mergeLimit(existing: cur.groups.thirdParty.fiveHour, incoming: snap.groups.thirdParty.fiveHour)
            cur.groups.thirdParty.weekly = Self.mergeLimit(existing: cur.groups.thirdParty.weekly, incoming: snap.groups.thirdParty.weekly)

            if incomingAt >= curAt {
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
