// Constants.swift
//
// Paths and cadence for Cursor session tracking and local usage scanning.

import AppKit
import Foundation

enum K {
    /// Preferences domain inside agentbarOS (docs/ARCHITECTURE.md §1).
    static let defaultsSuite = "io.github.mbcfranco.aistatus.cursor"

    // Cadence
    static let fileInterval: TimeInterval = 5
    static let usageInterval: TimeInterval = 30
    static let pruneInterval: TimeInterval = 60 * 10
    static let usageCutoffDays: Double = 35

    // Session lifetimes, measured from the session's last update.
    /// A finished turn stays green this long, then reads as idle.
    static let doneExpireAfter: TimeInterval = 60 * 10
    /// A working/waiting session with no news for this long is treated as idle
    /// (Cursor quit, window closed, or a hook missed).
    static let activeExpireAfter: TimeInterval = 60 * 30
    /// Sessions older than this are not shown.
    static let staleAfter: TimeInterval = 60 * 60 * 6
    /// Session files older than this are deleted from the state dir.
    static let deleteAfter: TimeInterval = 60 * 60 * 24

    // Provider-owned state
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let cursorDir = home.appendingPathComponent(".cursor")
    static let stateDir = cursorDir.appendingPathComponent("cursor-bar")
    static let sessionsDir = stateDir.appendingPathComponent("sessions")

    // Read-only local Cursor databases (opened with mode=ro&immutable=1;
    // only non-secret composer metadata and token breakdowns are read).
    static let cursorUserDir = home
        .appendingPathComponent("Library/Application Support/Cursor/User", isDirectory: true)
    static let cursorStateDB = cursorUserDir
        .appendingPathComponent("globalStorage/state.vscdb")
    static let cursorWorkspaceStorageDir = cursorUserDir
        .appendingPathComponent("workspaceStorage", isDirectory: true)
    static let aiTrackingDB = cursorDir
        .appendingPathComponent("ai-tracking/ai-code-tracking.db")

    /// Builds a safe SQLite immutable read-only file URI, percent-encoding `%`, `?`, and `#`
    /// per SQLite URI filename rules so unusual home directory paths never misparse query params.
    static func sqliteReadOnlyURI(for url: URL) -> String {
        let encoded = url.path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?mode=ro&immutable=1"
    }

    /// Where Cursor.app usually lives; used only to open a session's folder in it.
    static let appCandidates: [URL] = [
        URL(fileURLWithPath: "/Applications/Cursor.app"),
        home.appendingPathComponent("Applications/Cursor.app"),
    ]
}

extension NSColor {
    /// The critical red the other providers use in the menu bar: coral in dark
    /// mode, crimson in light mode, so it stays readable over any wallpaper.
    static let barCritical = NSColor(name: "barCritical") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1.00, green: 0.45, blue: 0.39, alpha: 1)
            : NSColor(srgbRed: 0.72, green: 0.08, blue: 0.05, alpha: 1)
    }
}
