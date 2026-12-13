// Models.swift
//
// Session model and the pure reader for the files scripts/hook.py writes to
// ~/.cursor/cursor-bar/sessions/<id>.json:
//
//   {"session_id", "cwd", "project", "state", "label", "last_event",
//    "updated_at" (epoch seconds), "model"?, "title"?}
//
// Parsing takes `now` as a parameter so the expiry rules are unit tested.

import AppKit
import Foundation
import SwiftUI

enum SessionState: String {
    case waiting, working, done, idle

    /// Lower number = higher priority on the menu bar and in the list.
    var priority: Int {
        switch self {
        case .waiting: return 0
        case .working: return 1
        case .done:    return 2
        case .idle:    return 3
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "exclamationmark.circle.fill"
        case .working: return "circle.dotted"
        case .done:    return "checkmark.circle"
        case .idle:    return "circle"
        }
    }

    var tint: Color {
        switch self {
        case .waiting: return .orange
        case .working: return .blue
        case .done:    return .green
        case .idle:    return .secondary
        }
    }

    var title: String {
        switch self {
        case .waiting: return "Needs you"
        case .working: return "Working"
        case .done:    return "Done"
        case .idle:    return "Idle"
        }
    }
}

struct Session: Identifiable, Equatable {
    let id: String
    let project: String
    let cwd: String
    let state: SessionState
    let label: String
    var model: String
    let lastEvent: String
    let updatedAt: Date
    var title: String?
    var contextPct: Int? = nil

    var headline: String {
        if let t = title, !t.isEmpty { return t }
        return project.isEmpty ? "Cursor chat" : project
    }
}

enum Parse {
    /// Epoch seconds (Int/Double/numeric String) or ISO-8601.
    static func date(_ raw: Any?) -> Date? {
        switch raw {
        case let n as NSNumber:
            let v = n.doubleValue
            guard v.isFinite, v > 0 else { return nil }
            return Date(timeIntervalSince1970: v > 1e12 ? v / 1000 : v)
        case let s as String:
            if let v = Double(s) { return date(NSNumber(value: v)) }
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: s)
        default:
            return nil
        }
    }

    static func string(_ raw: Any?) -> String {
        (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

enum SessionReader {
    /// One session file -> Session, applying the expiry rules; nil when the
    /// file is malformed or too old to show.
    static func parse(_ data: Data, now: Date = Date()) -> Session? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let sid = Parse.string(obj["session_id"])
        guard !sid.isEmpty, let updatedAt = Parse.date(obj["updated_at"]) else { return nil }

        let age = now.timeIntervalSince(updatedAt)
        if age > K.staleAfter { return nil }

        let raw = SessionState(rawValue: Parse.string(obj["state"])) ?? .idle
        var state = raw
        var label = Parse.string(obj["label"])
        if raw == .done && age > K.doneExpireAfter {
            state = .idle
            label = ""
        } else if (raw == .working || raw == .waiting) && age > K.activeExpireAfter {
            state = .idle
            label = ""
        }

        let cwd = Parse.string(obj["cwd"])
        var project = Parse.string(obj["project"])
        if project.isEmpty, !cwd.isEmpty {
            project = URL(fileURLWithPath: cwd).lastPathComponent
        }
        let title = Parse.string(obj["title"])

        return Session(
            id: sid,
            project: project,
            cwd: cwd,
            state: state,
            label: label,
            model: Parse.string(obj["model"]),
            lastEvent: Parse.string(obj["last_event"]),
            updatedAt: updatedAt,
            title: title.isEmpty ? nil : title
        )
    }

    /// All showable sessions, most urgent first, then newest first.
    static func read(from dir: URL = K.sessionsDir, now: Date = Date()) -> [Session] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        var byId: [String: Session] = [:]
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), let s = parse(data, now: now) else { continue }
            if let existing = byId[s.id], existing.updatedAt >= s.updatedAt { continue }
            byId[s.id] = s
        }
        return sort(Array(byId.values))
    }

    static func sort(_ sessions: [Session]) -> [Session] {
        sessions.sorted {
            if $0.state.priority != $1.state.priority {
                return $0.state.priority < $1.state.priority
            }
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
    }

    /// Deletes session files (and leftover temp files) not modified for
    /// `olderThan`. Only regular files directly inside `dir` are touched.
    @discardableResult
    static func prune(dir: URL = K.sessionsDir, now: Date = Date(),
                      olderThan: TimeInterval = K.deleteAfter) -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else {
            return 0
        }
        var removed = 0
        for url in files where url.lastPathComponent.contains(".json") {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > olderThan else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}

/// "now", "5m", "2h", "3d": how long ago a session last changed.
func relativeAge(_ date: Date, now: Date = Date()) -> String {
    let secs = max(0, Int(now.timeIntervalSince(date)))
    if secs < 60 { return "now" }
    if secs < 3600 { return "\(secs / 60)m ago" }
    if secs < 86400 { return "\(secs / 3600)h ago" }
    return "\(secs / 86400)d ago"
}
