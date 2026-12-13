// Usage.swift
//
// Automatic local usage and session-metadata scanner for Cursor.
// Reads only non-secret composer metadata from Cursor's local SQLite stores
// (opened read-only with mode=ro&immutable=1):
//   - ~/Library/Application Support/Cursor/User/globalStorage/state.vscdb
//     (composerHeaders + composerData:<id> promptTokenBreakdown / contextTokensUsed / modelConfig / name)
//   - ~/.cursor/ai-tracking/ai-code-tracking.db
//     (ai_code_hashes model fallback when a composer's modelConfig says "default")
//   - ~/Library/Application Support/Cursor/User/workspaceStorage/<id>/workspace.json
//     (folder name when workspaceIdentifier is omitted on composerData)

import Foundation
import SQLite3

// MARK: - Model classification

enum CursorModel {
    /// True when the raw model string is empty or Cursor's placeholder "default".
    static func isPlaceholder(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "default"
    }

    /// Recognizes the user's primary Cursor models (Grok 4.7 and Composer variants)
    /// and returns a clean display name. Returns nil for other models.
    static func featuredName(for modelID: String) -> String? {
        let name = modelID.split(separator: "/").last ?? modelID[...]
        var parts = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        if parts.first == "cursor" || parts.first == "xai" { parts.removeFirst() }
        guard let head = parts.first else { return nil }
        if head == "grok" {
            if parts.count >= 3 && parts[1] == "4" && parts[2] == "7" {
                return "Grok 4.7"
            }
            return nil
        }
        if head == "composer" {
            if parts.count >= 3 && parts[1] == "2" && parts[2] == "5" {
                return "Composer 2.5"
            }
            if parts.count >= 2 && parts[1].allSatisfy(\.isNumber) {
                if parts.count >= 3 && parts[2].allSatisfy(\.isNumber) {
                    return "Composer \(parts[1]).\(parts[2])"
                }
                return "Composer \(parts[1])"
            }
            return "Composer"
        }
        return nil
    }

    /// Display name for a session row (hides empty/"default" placeholders).
    static func sessionDisplayName(for raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isPlaceholder(trimmed) else { return nil }
        return featuredName(for: trimmed) ?? trimmed
    }

    /// Display name for the Tokens breakdown.
    static func reportDisplayName(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPlaceholder(trimmed) { return "Auto" }
        return featuredName(for: trimmed) ?? trimmed
    }
}

enum UsageModelScope: String, CaseIterable, Identifiable {
    case featured, all

    var id: Self { self }
    var title: String { self == .featured ? "Grok & Composer" : "All models" }

    func reportLabel(for modelID: String) -> String? {
        switch self {
        case .featured:
            return CursorModel.featuredName(for: modelID)
        case .all:
            return CursorModel.reportDisplayName(for: modelID)
        }
    }
}

enum UsagePeriod: Int, CaseIterable, Identifiable {
    case today = 1
    case week = 7
    case month = 30

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .today: return "Today"
        case .week: return "7d"
        case .month: return "30d"
        }
    }
}

enum UsageBarMode: String, CaseIterable, Identifiable {
    // Same choices and order as the other providers' "Display" menu
    // (GeminiStatus is the reference), plus Cursor's own token count.
    case icon, quota, reset, quotaAndReset, tokens

    var id: Self { self }

    var title: String {
        switch self {
        case .icon: return "Icon only"
        case .quota: return "Grok Build plan quota"
        case .reset: return "Time until reset"
        case .quotaAndReset: return "Quota + reset timer"
        case .tokens: return "Today's tokens"
        }
    }

    /// The modes whose number is the quota, so its severity colors the bar.
    var showsQuota: Bool { self == .quota || self == .reset || self == .quotaAndReset }

    func text(for todayTokens: Int64, quota: GrokQuota? = nil, now: Date = Date()) -> String {
        switch self {
        case .quota:
            return quota?.formattedPercent ?? ""
        case .reset:
            return quota.flatMap { Self.resetLabel($0, now: now) } ?? ""
        case .quotaAndReset:
            // The separator only goes in when both halves exist, or the bar
            // would show "| 2d4h" or "100% |", which reads as a bug.
            guard let quota else { return "" }
            return [quota.formattedPercent, Self.resetLabel(quota, now: now)]
                .compactMap { $0 }.joined(separator: " | ")
        case .icon:
            return ""
        case .tokens:
            guard todayTokens > 0 else { return "" }
            return UsageFormat.tokens(todayTokens) + " tok"
        }
    }

    /// Countdown until the quota resets, in the other providers' format:
    /// "3d4h", "4h53", "12m", "<1m". Nil when the API sent no reset date.
    static func resetLabel(_ quota: GrokQuota, now: Date = Date()) -> String? {
        guard let reset = quota.resetsAt else { return nil }
        return compactCountdown(seconds: Int(reset.timeIntervalSince(now)))
    }

    static func compactCountdown(seconds: Int) -> String {
        let secs = max(0, seconds)
        if secs < 60 { return "<1m" }
        let d = secs / 86400
        let h = (secs % 86400) / 3600
        let m = (secs % 3600) / 60
        if d > 0 { return "\(d)d\(h)h" }
        if h > 0 { return String(format: "%dh%02d", h, m) }
        return "\(m)m"
    }
}

enum UsageFormat {
    static func tokens(_ amount: Int64) -> String {
        if amount >= 1_000_000_000 { return String(format: "%.1fB", Double(amount) / 1_000_000_000) }
        if amount >= 1_000_000 { return String(format: "%.1fM", Double(amount) / 1_000_000) }
        if amount >= 1_000 { return String(format: "%.1fk", Double(amount) / 1_000) }
        return "\(amount)"
    }

    static func shortDay(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Usage records and reports

struct SessionMetadata: Equatable {
    let model: String?
    let title: String?
    let contextPct: Int?
    let project: String?
}

struct ComposerUsageRecord: Equatable {
    let id: String
    let dayKey: String // yyyy-MM-dd in local timezone
    let model: String
    let project: String
    let tokens: Int64
}

struct UsageReport {
    let totalTokens: Int64
    let daily: [(date: Date, tokens: Int64)]
    let projects: [(name: String, tokens: Int64)]
    let models: [(name: String, tokens: Int64)]
}

// MARK: - Local SQLite scanner

final class UsageStore {
    private let lock = NSLock()
    private let stateDB: URL
    private let trackingDB: URL
    private let workspaceStorageDir: URL
    private var _scanned = false
    private var records: [ComposerUsageRecord] = []
    private var sessionMetaById: [String: SessionMetadata] = [:]
    private var workspaceProjectCache: [String: String] = [:]

    init(
        stateDB: URL = K.cursorStateDB,
        trackingDB: URL = K.aiTrackingDB,
        workspaceStorageDir: URL = K.cursorWorkspaceStorageDir
    ) {
        self.stateDB = stateDB
        self.trackingDB = trackingDB
        self.workspaceStorageDir = workspaceStorageDir
    }

    var scanned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _scanned
    }

    func sessionMeta(for sessionID: String) -> SessionMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return sessionMetaById[sessionID]
    }

    private static func makeDayFormatter(timeZone: TimeZone = .current) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        return f
    }

    /// Scans Cursor's local read-only SQLite databases into local arrays,
    /// then swaps the snapshot atomically under `lock`.
    func scan(now: Date = Date(), timeZone: TimeZone = .current) {
        let cutoffMs = Int64((now.timeIntervalSince1970 - K.usageCutoffDays * 86_400) * 1000)
        let trackingModels = loadTrackingModels(cutoffMs: cutoffMs)

        var localWorkspaceCache: [String: String] = {
            lock.lock()
            defer { lock.unlock() }
            return workspaceProjectCache
        }()

        var localRecords: [ComposerUsageRecord] = []
        var localMeta: [String: SessionMetadata] = [:]
        let dayFmt = Self.makeDayFormatter(timeZone: timeZone)

        if FileManager.default.fileExists(atPath: stateDB.path) {
            var db: OpaquePointer?
            let uri = K.sqliteReadOnlyURI(for: stateDB)
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
               let handle = db {
                defer { sqlite3_close(handle) }

                let headers = readRecentComposerHeaders(handle: handle, cutoffMs: cutoffMs)
                var dataStmt: OpaquePointer?
                let dataSQL = "SELECT value FROM cursorDiskKV WHERE key = ?"
                if sqlite3_prepare_v2(handle, dataSQL, -1, &dataStmt, nil) == SQLITE_OK,
                   let stmt = dataStmt {
                    defer { sqlite3_finalize(stmt) }
                    for header in headers {
                        autoreleasepool {
                            sqlite3_reset(stmt)
                            sqlite3_clear_bindings(stmt)
                            let key = "composerData:\(header.composerId)"
                            _ = key.withCString { cKey in
                                sqlite3_bind_text(stmt, 1, cKey, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                            }
                            guard sqlite3_step(stmt) == SQLITE_ROW,
                                  let raw = columnData(stmt, 0),
                                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                                return
                            }

                            let rawModel = extractModel(from: obj, fallback: trackingModels[header.composerId])
                            let title = cleanString(obj["name"])
                            let ctxPct = extractContextPct(from: obj)
                            let project = extractProject(from: obj, workspaceId: header.workspaceId,
                                                         cache: &localWorkspaceCache)

                            localMeta[header.composerId] = SessionMetadata(
                                model: CursorModel.isPlaceholder(rawModel) ? nil : rawModel,
                                title: title.isEmpty ? nil : title,
                                contextPct: ctxPct,
                                project: project
                            )

                            let tokens = extractTokens(from: obj)
                            guard tokens > 0 else { return }
                            let tsMs = header.lastUpdatedAt ?? header.createdAt ?? header.recency
                            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
                            localRecords.append(ComposerUsageRecord(
                                id: header.composerId,
                                dayKey: dayFmt.string(from: date),
                                model: rawModel,
                                project: project ?? "Cursor",
                                tokens: tokens
                            ))
                        }
                    }
                }
            } else if let db {
                sqlite3_close(db)
            }
        }

        lock.lock()
        records = localRecords
        sessionMetaById = localMeta
        workspaceProjectCache = localWorkspaceCache
        _scanned = true
        lock.unlock()
    }

    func todayTokens(scope: UsageModelScope = .featured, now: Date = Date(),
                     timeZone: TimeZone = .current) -> Int64 {
        report(for: .today, scope: scope, now: now, timeZone: timeZone).totalTokens
    }

    func report(for period: UsagePeriod, scope: UsageModelScope = .featured,
                now: Date = Date(), timeZone: TimeZone = .current) -> UsageReport {
        let snapshot: [ComposerUsageRecord] = {
            lock.lock()
            defer { lock.unlock() }
            return records
        }()

        let dayFmt = Self.makeDayFormatter(timeZone: timeZone)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let today = cal.startOfDay(for: now)

        var allowedDays: [String] = []
        var allowedDates: [Date] = []
        for offset in stride(from: period.rawValue - 1, through: 0, by: -1) {
            if let d = cal.date(byAdding: .day, value: -offset, to: today) {
                allowedDays.append(dayFmt.string(from: d))
                allowedDates.append(d)
            }
        }
        let daySet = Set(allowedDays)

        var totalTokens: Int64 = 0
        var dailyTokens: [String: Int64] = [:]
        var byProject: [String: Int64] = [:]
        var byModel: [String: Int64] = [:]

        for rec in snapshot where daySet.contains(rec.dayKey) {
            guard let modelLabel = scope.reportLabel(for: rec.model) else { continue }
            totalTokens = saturatingAdd(totalTokens, rec.tokens)
            dailyTokens[rec.dayKey] = saturatingAdd(dailyTokens[rec.dayKey] ?? 0, rec.tokens)
            byProject[rec.project] = saturatingAdd(byProject[rec.project] ?? 0, rec.tokens)
            byModel[modelLabel] = saturatingAdd(byModel[modelLabel] ?? 0, rec.tokens)
        }

        let daily = zip(allowedDates, allowedDays).map { ($0.0, dailyTokens[$0.1] ?? 0) }
        return UsageReport(
            totalTokens: totalTokens,
            daily: daily,
            projects: ranked(byProject),
            models: ranked(byModel)
        )
    }

    // MARK: - Helpers

    private struct ComposerHeaderRow {
        let composerId: String
        let workspaceId: String
        let createdAt: Int64?
        let lastUpdatedAt: Int64?
        let recency: Int64
    }

    private func readRecentComposerHeaders(handle: OpaquePointer, cutoffMs: Int64) -> [ComposerHeaderRow] {
        var stmt: OpaquePointer?
        let sql = """
        SELECT composerId, workspaceId, createdAt, lastUpdatedAt, recency
        FROM composerHeaders
        WHERE recency >= ?
        ORDER BY recency DESC
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            return []
        }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, cutoffMs)

        var out: [ComposerHeaderRow] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let cid = columnString(s, 0)
            guard !cid.isEmpty else { continue }
            out.append(ComposerHeaderRow(
                composerId: cid,
                workspaceId: columnString(s, 1),
                createdAt: columnInt64(s, 2),
                lastUpdatedAt: columnInt64(s, 3),
                recency: columnInt64(s, 4) ?? 0
            ))
        }
        return out
    }

    private func loadTrackingModels(cutoffMs: Int64) -> [String: String] {
        guard FileManager.default.fileExists(atPath: trackingDB.path) else { return [:] }
        var db: OpaquePointer?
        let uri = K.sqliteReadOnlyURI(for: trackingDB)
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(handle) }

        var stmt: OpaquePointer?
        let sql = """
        SELECT conversationId, model, COUNT(*) AS n
        FROM ai_code_hashes
        WHERE createdAt >= ?
          AND conversationId IS NOT NULL AND conversationId != ''
          AND model IS NOT NULL AND model != '' AND lower(model) != 'default'
        GROUP BY conversationId, model
        ORDER BY n DESC
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            return [:]
        }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, cutoffMs)

        var best: [String: String] = [:]
        while sqlite3_step(s) == SQLITE_ROW {
            let cid = columnString(s, 0)
            let model = columnString(s, 1)
            if !cid.isEmpty && !model.isEmpty && best[cid] == nil {
                best[cid] = model
            }
        }
        return best
    }

    private func extractModel(from obj: [String: Any], fallback: String?) -> String {
        if let mc = obj["modelConfig"] as? [String: Any] {
            let name = cleanString(mc["modelName"])
            if !CursorModel.isPlaceholder(name) { return name }
            if let selected = mc["selectedModels"] as? [[String: Any]] {
                for entry in selected {
                    let mid = cleanString(entry["modelId"])
                    if !CursorModel.isPlaceholder(mid) { return mid }
                }
            }
        }
        if let fallback, !CursorModel.isPlaceholder(fallback) {
            return fallback
        }
        return "default"
    }

    private func extractTokens(from obj: [String: Any]) -> Int64 {
        if let ptb = obj["promptTokenBreakdown"] as? [String: Any],
           let total = int64Value(ptb["totalUsedTokens"]), total > 0 {
            return total
        }
        if let ctx = int64Value(obj["contextTokensUsed"]), ctx > 0 {
            return ctx
        }
        return 0
    }

    private func extractContextPct(from obj: [String: Any]) -> Int? {
        guard let num = obj["contextUsagePercent"] as? NSNumber else { return nil }
        let v = num.doubleValue
        guard v.isFinite, v > 0 else { return nil }
        return min(max(Int(v.rounded()), 0), 100)
    }

    private func extractProject(from obj: [String: Any], workspaceId: String,
                                cache: inout [String: String]) -> String? {
        if let ws = obj["workspaceIdentifier"] as? [String: Any],
           let uri = ws["uri"] as? [String: Any] {
            for key in ["fsPath", "path"] {
                let raw = cleanString(uri[key])
                if !raw.isEmpty {
                    let name = URL(fileURLWithPath: raw).lastPathComponent
                    if !name.isEmpty && name != "/" { return name }
                }
            }
        }
        guard !workspaceId.isEmpty else { return nil }
        if let cached = cache[workspaceId] { return cached.isEmpty ? nil : cached }

        let wsFile = workspaceStorageDir
            .appendingPathComponent(workspaceId, isDirectory: true)
            .appendingPathComponent("workspace.json")
        if let data = try? Data(contentsOf: wsFile),
           let wsObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let folder = wsObj["folder"] as? String, !folder.isEmpty {
            let name: String
            if let url = URL(string: folder), url.isFileURL {
                name = url.lastPathComponent
            } else {
                name = URL(fileURLWithPath: folder).lastPathComponent
            }
            if !name.isEmpty && name != "/" {
                cache[workspaceId] = name
                return name
            }
        }
        cache[workspaceId] = ""
        return nil
    }

    private func cleanString(_ raw: Any?) -> String {
        guard let s = raw as? String else { return "" }
        let filtered = String(s.prefix(128).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })
        return filtered.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func int64Value(_ raw: Any?) -> Int64? {
        if let n = raw as? NSNumber {
            let v = n.doubleValue
            guard v.isFinite, v >= 0, v < Double(Int64.max) else { return nil }
            return Int64(v.rounded())
        }
        if let s = raw as? String { return Int64(s) }
        return nil
    }

    private func columnString(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private func columnInt64(_ stmt: OpaquePointer, _ idx: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, idx)
    }

    private func columnData(_ stmt: OpaquePointer, _ idx: Int32) -> Data? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(stmt, idx) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, idx))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int64.max : sum
    }

    private func ranked(_ totals: [String: Int64]) -> [(name: String, tokens: Int64)] {
        totals.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }.map { ($0.key, $0.value) }
    }
}
