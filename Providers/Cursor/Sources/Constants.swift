// Constants.swift
//
// Paths and cadence for the Cursor provider. Everything it reads lives in its
// own state dir, written by scripts/hook.py from Cursor's hooks.

import Foundation

enum K {
    /// Preferences domain inside AIStatus (docs/ARCHITECTURE.md §1).
    static let defaultsSuite = "io.github.mbcfranco.aistatus.cursor"

    // Cadence
    static let fileInterval: TimeInterval = 5
    static let pruneInterval: TimeInterval = 60 * 10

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

    // Directories (read/write boundary: ~/.cursor/cursor-bar only)
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let cursorDir = home.appendingPathComponent(".cursor")
    static let stateDir = cursorDir.appendingPathComponent("cursor-bar")
    static let sessionsDir = stateDir.appendingPathComponent("sessions")

    /// Where Cursor.app usually lives; used only to open a session's folder in it.
    static let appCandidates: [URL] = [
        URL(fileURLWithPath: "/Applications/Cursor.app"),
        home.appendingPathComponent("Applications/Cursor.app"),
    ]
}
