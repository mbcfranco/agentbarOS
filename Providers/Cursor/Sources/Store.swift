// Store.swift
//
// Preferences, the 2fps icon pulse, and the store for local sessions and usage imports.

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
    @Published var usageBarMode: UsageBarMode {
        didSet { ud.set(usageBarMode.rawValue, forKey: "usageBarMode") }
    }

    private init() {
        self.animateIcon = ud.object(forKey: "animateIcon") as? Bool ?? true
        let lh = ud.double(forKey: "listHeight")
        self.listHeight = (lh >= Self.minListHeight && lh <= Self.maxListHeight) ? lh : 170
        self.usagePeriod = UsagePeriod(rawValue: ud.integer(forKey: "usagePeriod")) ?? .week
        self.usageBarMode = UsageBarMode(rawValue: ud.string(forKey: "usageBarMode") ?? "") ?? .icon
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
    @Published private(set) var usage: UsageImport?
    @Published private(set) var isImportingUsage = false
    @Published private(set) var usageError: String?
    @Published private var todayUsage = UsageTotal()

    let pulse = Pulse()

    private let ioQueue = DispatchQueue(label: "io.github.mbcfranco.aistatus.cursor.io", qos: .utility)
    private let sessionsDir: URL
    private let usageFile: URL
    private var tickTimer: Timer?
    private var lastPrune: Date = .distantPast
    private var settingsCancellable: AnyCancellable?

    public convenience init() {
        self.init(sessionsDir: K.sessionsDir, startTimer: true)
    }

    init(sessionsDir: URL, startTimer: Bool, usageFile: URL = K.usageFile) {
        self.sessionsDir = sessionsDir
        self.usageFile = usageFile
        settingsCancellable = Settings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.pulse.sync(with: self.headline)
                self.objectWillChange.send()
            }
        }
        ioQueue.async { [weak self] in
            let imported = UsageFile.read(from: usageFile)
            DispatchQueue.main.async {
                self?.usage = imported
                self?.updateTodayUsage()
            }
        }
        refresh()
        if startTimer {
            let t = Timer(timeInterval: K.fileInterval, repeats: true) { [weak self] _ in
                self?.refresh()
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

    /// Orange while a session needs the user, green after a finished turn.
    static func resolveBarTint(sessionState: SessionState) -> NSColor {
        switch sessionState {
        case .waiting: return .systemOrange
        case .done:    return .systemGreen
        case .working, .idle: return .labelColor
        }
    }

    var menuBarTint: NSColor { Self.resolveBarTint(sessionState: headline) }
    var menuBarText: String { Settings.shared.usageBarMode.text(for: todayUsage) }

    // MARK: Actions

    func panelDidOpen() { refresh() }

    func refreshNow() { refresh() }

    func importUsage(from csv: URL) {
        guard !isImportingUsage else { return }
        isImportingUsage = true
        usageError = nil
        let destination = usageFile
        ioQueue.async { [weak self] in
            let result = Result { try UsageFile.replace(with: csv, at: destination) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let imported):
                    self.usage = imported
                    self.updateTodayUsage()
                case .failure(let error):
                    self.usageError = error.localizedDescription
                }
                self.isImportingUsage = false
            }
        }
    }

    // MARK: Disk

    private func refresh() {
        let dir = sessionsDir
        let shouldPrune = Date().timeIntervalSince(lastPrune) > K.pruneInterval
        if shouldPrune { lastPrune = Date() }
        ioQueue.async { [weak self] in
            if shouldPrune { SessionReader.prune(dir: dir) }
            let read = SessionReader.read(from: dir)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if read != self.sessions { self.sessions = read }
                self.updateTodayUsage()
                self.pulse.sync(with: self.headline)
            }
        }
    }

    private func updateTodayUsage() {
        let total = usage?.today() ?? UsageTotal()
        if todayUsage != total { todayUsage = total }
    }
}
