// Store.swift
//
// Preferences, the 2fps icon pulse, and the store for local sessions, Grok Build
// quota, and automatic local Cursor token usage.

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Preferences

final class Settings: ObservableObject {
    static let shared = Settings()

    static let minListHeight: Double = 100
    static let maxListHeight: Double = 420

    private let ud = UserDefaults(suiteName: K.defaultsSuite) ?? .standard

    @Published var animateIcon: Bool {
        didSet { ud.set(animateIcon, forKey: "animateIcon") }
    }
    @Published var listHeight: Double {
        didSet { ud.set(listHeight, forKey: "listHeight") }
    }
    @Published var usagePeriod: UsagePeriod {
        didSet { ud.set(usagePeriod.rawValue, forKey: "usagePeriod") }
    }
    @Published var usageModelScope: UsageModelScope {
        didSet { ud.set(usageModelScope.rawValue, forKey: "usageModelScope") }
    }
    @Published var usageBarMode: UsageBarMode {
        didSet { ud.set(usageBarMode.rawValue, forKey: "usageBarMode") }
    }

    private init() {
        self.animateIcon = ud.object(forKey: "animateIcon") as? Bool ?? true
        let lh = ud.double(forKey: "listHeight")
        self.listHeight = (lh >= Self.minListHeight && lh <= Self.maxListHeight) ? lh : 170
        self.usagePeriod = UsagePeriod(rawValue: ud.integer(forKey: "usagePeriod")) ?? .week
        self.usageModelScope = UsageModelScope(rawValue: ud.string(forKey: "usageModelScope") ?? "") ?? .featured
        self.usageBarMode = UsageBarMode(rawValue: ud.string(forKey: "usageBarMode") ?? "") ?? .quota
    }
}

// MARK: - 2fps animation pulse (no timer while idle/done)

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

    deinit { timer?.invalidate() }
}

// MARK: - Store

public final class Store: ObservableObject {
    /// Published only when something changed, so an idle Cursor costs no redraws.
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var usageTick = 0
    @Published private(set) var grokQuota = GrokQuotaState.loading
    @Published private var todayTokens: Int64 = 0

    let pulse = Pulse()
    let usageStore: UsageStore

    private let ioQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.cursor.io", qos: .utility)
    private let usageQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.cursor.usage", qos: .utility)
    private let quotaQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.cursor.quota", qos: .utility)
    private let sessionsDir: URL
    private var tickTimer: Timer?
    private var lastPrune: Date = .distantPast
    private var lastUsageScan: Date = .distantPast
    private var lastQuotaAttempt: Date = .distantPast
    private var usageScanInFlight = false
    private var quotaRequestInFlight = false
    private var settingsCancellable: AnyCancellable?

    public convenience init() {
        self.init(sessionsDir: K.sessionsDir, startTimer: true)
    }

    init(sessionsDir: URL, startTimer: Bool, usageStore: UsageStore = UsageStore()) {
        self.sessionsDir = sessionsDir
        self.usageStore = usageStore
        settingsCancellable = Settings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.pulse.sync(with: self.headline)
                self.updateTodayTokens()
                self.objectWillChange.send()
            }
        }
        refresh()
        if startTimer {
            refreshUsage(force: true)
            refreshQuota()
            let t = Timer(timeInterval: K.fileInterval, repeats: true) { [weak self] _ in
                self?.refresh()
                self?.refreshUsage()
                self?.refreshQuota()
            }
            // .common keeps updates flowing while the panel is open.
            RunLoop.main.add(t, forMode: .common)
            tickTimer = t
        }
    }

    deinit {
        tickTimer?.invalidate()
    }

    // MARK: Derived

    /// The state the menu bar shows: the most urgent session's.
    var headline: SessionState {
        Self.headline(of: sessions)
    }

    static func headline(of sessions: [Session]) -> SessionState {
        sessions.min(by: { $0.state.priority < $1.state.priority })?.state ?? .idle
    }

    var waitingCount: Int { sessions.filter { $0.state == .waiting }.count }
    var workingCount: Int { sessions.filter { $0.state == .working }.count }

    /// One color for the icon AND its number, the same pattern as the other
    /// providers (GeminiStatus is the reference). Precedence: critical quota
    /// (>=85%) > warning quota (>=60%) or waiting session (orange) > done
    /// session (green) > labelColor.
    static func resolveBarTint(sessionState: SessionState, quotaPercent: Double? = nil) -> NSColor {
        if let quotaPercent, quotaPercent >= 85 { return .barCritical }
        if let quotaPercent, quotaPercent >= 60 { return .systemOrange }
        switch sessionState {
        case .waiting: return .systemOrange
        case .done:    return .systemGreen
        case .working, .idle: return .labelColor
        }
    }

    var menuBarTint: NSColor {
        let quota = Settings.shared.usageBarMode.showsQuota ? grokQuota.reading : nil
        return Self.resolveBarTint(sessionState: headline, quotaPercent: quota?.usedPercent)
    }

    var menuBarText: String {
        Settings.shared.usageBarMode.text(for: todayTokens, quota: grokQuota.reading)
    }

    // MARK: Actions

    func panelDidOpen() { refreshNow() }

    func refreshNow() {
        refresh()
        refreshUsage(force: true)
        refreshQuota(early: true)
    }

    private func refreshUsage(force: Bool = false) {
        let now = Date()
        let interval: TimeInterval = force ? 5 : K.usageInterval
        guard !usageScanInFlight, now.timeIntervalSince(lastUsageScan) >= interval else { return }
        usageScanInFlight = true
        lastUsageScan = now

        let scanner = usageStore
        usageQueue.async { [weak self] in
            scanner.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                self.usageScanInFlight = false
                self.usageTick &+= 1
                self.updateTodayTokens()
                self.enrichLoadedSessions()
            }
        }
    }

    private func refreshQuota(early: Bool = false) {
        let now = Date()
        let resetPassed = grokQuota.reading?.resetsAt.map { $0 <= now } ?? false
        let interval: TimeInterval = early || resetPassed ? 15 : 300
        guard !quotaRequestInFlight, now.timeIntervalSince(lastQuotaAttempt) >= interval else { return }
        quotaRequestInFlight = true
        lastQuotaAttempt = now
        if resetPassed { grokQuota = .loading }

        quotaQueue.async { [weak self] in
            guard self != nil else { return }
            let result = GrokQuotaClient.fetch(from: GrokQuotaClient.findCLI())
            DispatchQueue.main.async {
                guard let self else { return }
                if self.grokQuota != result { self.grokQuota = result }
                self.quotaRequestInFlight = false
            }
        }
    }

    // MARK: Disk

    private func refresh() {
        let dir = sessionsDir
        let shouldPrune = Date().timeIntervalSince(lastPrune) > K.pruneInterval
        if shouldPrune { lastPrune = Date() }
        let scanner = usageStore
        ioQueue.async { [weak self] in
            if shouldPrune { SessionReader.prune(dir: dir) }
            let read = SessionReader.read(from: dir).map { Self.enrich($0, with: scanner.sessionMeta(for: $0.id)) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if read != self.sessions { self.sessions = read }
                self.updateTodayTokens()
                self.pulse.sync(with: self.headline)
            }
        }
    }

    private func enrichLoadedSessions() {
        let updated = sessions.map { Self.enrich($0, with: usageStore.sessionMeta(for: $0.id)) }
        if updated != sessions { sessions = updated }
    }

    static func enrich(_ session: Session, with meta: SessionMetadata?) -> Session {
        var s = session
        if CursorModel.isPlaceholder(s.model) {
            s.model = meta?.model ?? ""
        }
        if (s.title ?? "").isEmpty, let title = meta?.title, !title.isEmpty {
            s.title = title
        }
        if s.contextPct == nil, let pct = meta?.contextPct {
            s.contextPct = pct
        }
        return s
    }

    private func updateTodayTokens() {
        let total = usageStore.todayTokens(scope: Settings.shared.usageModelScope)
        if todayTokens != total { todayTokens = total }
    }
}
