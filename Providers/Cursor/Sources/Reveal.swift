// Reveal.swift
//
// On a click, opens the session's workspace folder in Cursor (which brings the
// existing window forward), or in Finder when Cursor.app is not where we look.
// Nothing runs unless the user clicks; no Accessibility permission needed.

import AppKit
import Foundation

enum Reveal {
    static func cursorApp(candidates: [URL] = K.appCandidates) -> URL? {
        candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func session(_ session: Session) {
        let fm = FileManager.default
        let folder: URL? = (!session.cwd.isEmpty && fm.fileExists(atPath: session.cwd))
            ? URL(fileURLWithPath: session.cwd) : nil
        let app = cursorApp()

        switch (folder, app) {
        case let (folder?, app?):
            NSWorkspace.shared.open([folder], withApplicationAt: app,
                                    configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        case let (nil, app?):
            NSWorkspace.shared.openApplication(at: app,
                                               configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        case let (folder?, nil):
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        case (nil, nil):
            break
        }
    }
}
