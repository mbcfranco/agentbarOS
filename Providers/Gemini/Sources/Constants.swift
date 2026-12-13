// Constants.swift
//
// Paths, cadence constants, dynamic menu bar colors, and small utilities.

import AppKit
import CryptoKit
import Foundation

enum K {
    static let bundleID = "io.github.mbcfranco.aistatus"
    static let unassignedAccountKey = "__unassigned__"

    // Cadence & backoff
    static let cliInterval: TimeInterval = 300
    static let cliBackoffFloor: TimeInterval = 600
    static let cliBackoffCeiling: TimeInterval = 3600
    static let cliTimeout: TimeInterval = 15
    static let panelRefreshFloor: TimeInterval = 60
    static let passiveFresh: TimeInterval = 420
    static let fileInterval: TimeInterval = 5
    static let costInterval: TimeInterval = 30
    static let staleAfter: TimeInterval = 60 * 60 * 6
    static let doneExpireAfter: TimeInterval = 60 * 10
    static let activeExpireAfter: TimeInterval = 60 * 30
    static let dataStale: TimeInterval = 60 * 15
    static let transcriptCutoffDays: Double = 35

    // Directories & files (read/write boundaries are documented in SECURITY.md)
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let geminiDir = home.appendingPathComponent(".gemini")
    static let stateDir = geminiDir.appendingPathComponent("gemini-bar")
    static let accountsDir = stateDir.appendingPathComponent("accounts")
    static let sessionsDir = stateDir.appendingPathComponent("sessions")
    static let sessionAccountsFile = stateDir.appendingPathComponent("session-accounts.json")
    static let customPricingFile = stateDir.appendingPathComponent("pricing.json")
    static let googleAccountsFile = geminiDir.appendingPathComponent("google_accounts.json")

    static let cliDataDir = geminiDir.appendingPathComponent("antigravity-cli")
    static let ideDataDir = geminiDir.appendingPathComponent("antigravity-ide")
    static let appDataDir = geminiDir.appendingPathComponent("antigravity")

    static let ideStateDB = home
        .appendingPathComponent("Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb")
    static let appStateDB = home
        .appendingPathComponent("Library/Application Support/Antigravity/User/globalStorage/state.vscdb")

    /// Deterministic 16-char hex filename for an account email.
    static func accountFileName(for email: String) -> String {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16)) + ".json"
    }

    static func defaultShortTag(for email: String) -> String {
        let local = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
        let cleaned = local.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 8 { return cleaned }
        return String(cleaned.prefix(7)) + "…"
    }

    /// Builds a safe SQLite immutable read-only file URI, percent-encoding `%`, `?`, and `#`
    /// per SQLite URI filename rules so unusual home directory paths never misparse query params.
    static func sqliteReadOnlyURI(for url: URL) -> String {
        let encoded = url.path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?mode=ro&immutable=1"
    }
}

extension NSColor {
    /// High-contrast critical red tuned for menu bar wallpapers in light and dark mode.
    static let barCritical = NSColor(name: "barCritical") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1.00, green: 0.45, blue: 0.39, alpha: 1)
            : NSColor(srgbRed: 0.72, green: 0.08, blue: 0.05, alpha: 1)
    }

    /// Opaque muted ink for stale menu bar readings (avoids alpha washout over wallpaper).
    static let barStale = NSColor(name: "barStale") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.74, alpha: 1)
            : NSColor(white: 0.36, alpha: 1)
    }
}
