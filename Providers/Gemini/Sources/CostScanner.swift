// CostScanner.swift
//
// Incremental local transcript scanner for Antigravity CLI, IDE, and App.
// Reads ~/.gemini/{antigravity-cli,antigravity-ide,antigravity}/brain/*/.system_generated/logs/transcript.jsonl
// using POSIX read(2) with per-file byte offsets and autoreleasepool blocks
// (matching the Claude provider's low-memory design).
//
// Thread safety: all internal state is guarded by `lock`. I/O and parsing run
// into local buffers outside the lock and merge atomically at the end of scan().

import Foundation
import SQLite3

struct ModelRate {
    let inputPerMillion: Double
    let outputPerMillion: Double
    let cacheReadMultiplier: Double
}

enum Pricing {
    /// Built-in reference list prices (USD per 1M tokens).
    /// Models without an official built-in price (such as Gemini 4 preview IDs)
    /// are intentionally omitted rather than guessed. Users can add or override
    /// prices without recompiling via ~/.gemini/gemini-bar/pricing.json:
    ///   { "gemini-4-neon": { "input": 2.0, "output": 12.0, "cache_read_multiplier": 0.1 } }
    private static let defaultEntries: [(prefix: String, rate: ModelRate)] = [
        // Gemini 2.5 / 3 families
        ("gemini-2.5-pro",   ModelRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.25)),
        ("gemini-2.5-flash", ModelRate(inputPerMillion: 0.15, outputPerMillion: 0.60, cacheReadMultiplier: 0.25)),
        ("gemini-3-pro",     ModelRate(inputPerMillion: 2.00, outputPerMillion: 12.0, cacheReadMultiplier: 0.10)),
        ("gemini-3-flash",   ModelRate(inputPerMillion: 0.50, outputPerMillion: 3.00, cacheReadMultiplier: 0.10)),
        ("gemini-3.5-pro",   ModelRate(inputPerMillion: 2.00, outputPerMillion: 12.0, cacheReadMultiplier: 0.10)),
        ("gemini-3.5-flash", ModelRate(inputPerMillion: 0.50, outputPerMillion: 3.00, cacheReadMultiplier: 0.10)),
        ("gemini-3.6-flash", ModelRate(inputPerMillion: 0.50, outputPerMillion: 3.00, cacheReadMultiplier: 0.10)),
        // Third-party models accessible via Antigravity (Anthropic list prices,
        // same table as the Claude provider). Order matters: entries are matched in
        // order, so the older Opus generations (3x the current price) come first.
        ("claude-opus-4-1",  ModelRate(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadMultiplier: 0.10)),
        ("claude-opus-4-0",  ModelRate(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadMultiplier: 0.10)),
        ("claude-3-opus",    ModelRate(inputPerMillion: 15.0, outputPerMillion: 75.0, cacheReadMultiplier: 0.10)),
        ("claude-opus",      ModelRate(inputPerMillion: 5.00, outputPerMillion: 25.0, cacheReadMultiplier: 0.10)),
        ("claude-fable",     ModelRate(inputPerMillion: 10.0, outputPerMillion: 50.0, cacheReadMultiplier: 0.10)),
        ("claude-sonnet",    ModelRate(inputPerMillion: 3.00, outputPerMillion: 15.0, cacheReadMultiplier: 0.10)),
        ("claude-haiku",     ModelRate(inputPerMillion: 1.00, outputPerMillion: 5.00, cacheReadMultiplier: 0.10)),
        ("gpt-5",            ModelRate(inputPerMillion: 2.50, outputPerMillion: 15.0, cacheReadMultiplier: 0.10)),
        ("gpt-4o",           ModelRate(inputPerMillion: 2.50, outputPerMillion: 10.0, cacheReadMultiplier: 0.50)),
    ]

    static func loadCustomEntries(from url: URL = K.customPricingFile) -> [(prefix: String, rate: ModelRate)] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var out: [(String, ModelRate)] = []
        for (key, val) in dict {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedKey.isEmpty,
                  let obj = val as? [String: Any],
                  let inp = obj["input"] as? Double,
                  let outp = obj["output"] as? Double,
                  inp.isFinite, inp >= 0,
                  outp.isFinite, outp >= 0 else { continue }
            let rawMult = (obj["cache_read_multiplier"] as? Double) ?? 0.10
            let mult = (rawMult.isFinite && rawMult >= 0) ? rawMult : 0.10
            out.append((trimmedKey, ModelRate(
                inputPerMillion: inp,
                outputPerMillion: outp,
                cacheReadMultiplier: mult
            )))
        }
        // Longer prefixes match first so specific overrides (e.g. gemini-4-neon-xhigh)
        // beat shorter family prefixes (e.g. gemini-4-neon).
        out.sort { $0.0.count > $1.0.count }
        return out
    }

    static func rate(for model: String, custom: [(prefix: String, rate: ModelRate)]) -> ModelRate? {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, lower != "unknown" else { return nil }
        for (p, r) in custom where lower.hasPrefix(p) || lower.contains(p) {
            return r
        }
        for (p, r) in defaultEntries where lower.hasPrefix(p) || lower.contains(p) {
            return r
        }
        return nil
    }

    static func estimateCost(
        model: String,
        inputTokens: Int,
        cacheReadTokens: Int,
        outputTokens: Int,
        custom: [(prefix: String, rate: ModelRate)]
    ) -> Double? {
        guard let r = rate(for: model, custom: custom) else { return nil }
        let inputPart = (Double(inputTokens) + Double(cacheReadTokens) * r.cacheReadMultiplier) * r.inputPerMillion
        let outputPart = Double(outputTokens) * r.outputPerMillion
        return (inputPart + outputPart) / 1_000_000.0
    }
}

struct Bucket {
    var cost: Double = 0
    var tokens: Int = 0
    var hasPricedCost: Bool = false

    mutating func add(cost: Double, tokens: Int, priced: Bool) {
        self.cost += cost
        self.tokens += tokens
        if priced {
            self.hasPricedCost = true
        }
    }
}

struct CostReport {
    var total = Bucket()
    var daily: [Double] = []
    var dailyTokens: [Double] = []
    var dailyDates: [Date] = []
    var byAccount: [(name: String, emailKey: String, bucket: Bucket)] = []
    var byProject: [(name: String, bucket: Bucket)] = []
    var byModel: [(name: String, bucket: Bucket)] = []
    var partial = false

    /// True when tokens were recorded in the period, yet zero steps had a known price.
    var unpricedOnly: Bool {
        total.tokens > 0 && !total.hasPricedCost
    }
}

enum Tokens {
    static func short(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }
}

enum Money {
    static func full(_ v: Double) -> String {
        if v < 0.01 && v > 0 { return String(format: "$%.3f", v) }
        return String(format: "$%.2f", v)
    }
}

struct TranscriptRecord {
    let dedupeKey: String
    let conversationId: String
    let surface: Surface
    let dayKey: String // yyyy-MM-dd in local timezone
    let model: String
    let inputTokens: Int
    let cacheReadTokens: Int
    let outputTokens: Int

    var totalTokens: Int { inputTokens + cacheReadTokens + outputTokens }
}

final class CostStore {
    private let lock = NSLock()
    private let brainRoots: [(URL, Surface)]
    private let customPricingURL: URL
    private let sessionAccountsURL: URL
    private let summaryDBs: [URL]
    private var _scanned = false
    private var records: [String: TranscriptRecord] = [:]
    private var cursors: [String: UInt64] = [:]
    private var projectByConv: [String: String] = [:]
    private var titleByConv: [String: String] = [:]
    private var accountMap: [String: DiskStateReader.SessionAccountEntry] = [:]
    private var customPricing: [(prefix: String, rate: ModelRate)] = []

    init(
        brainRoots: [(URL, Surface)] = [
            (K.cliDataDir.appendingPathComponent("brain"), .cli),
            (K.ideDataDir.appendingPathComponent("brain"), .ide),
            (K.appDataDir.appendingPathComponent("brain"), .app),
        ],
        customPricingURL: URL = K.customPricingFile,
        sessionAccountsURL: URL = K.sessionAccountsFile,
        summaryDBs: [URL] = [
            K.cliDataDir.appendingPathComponent("conversation_summaries.db"),
            K.appDataDir.appendingPathComponent("conversation_summaries.db"),
        ]
    ) {
        self.brainRoots = brainRoots
        self.customPricingURL = customPricingURL
        self.sessionAccountsURL = sessionAccountsURL
        self.summaryDBs = summaryDBs
    }

    var scanned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _scanned
    }

    private static func makeDayFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }

    func titleForConversation(_ convId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return titleByConv[convId]
    }

    /// Runs on costQueue. Performs all disk & SQLite I/O into local variables,
    /// then acquires `lock` briefly to commit updates without blocking readers.
    func scan() {
        let localPricing = Pricing.loadCustomEntries(from: customPricingURL)
        let localAccountMap = DiskStateReader.readSessionAccountMap(from: sessionAccountsURL)
        let (localTitles, localProjects) = loadConversationMetadata(accountMap: localAccountMap)

        let existingCursors: [String: UInt64] = {
            lock.lock()
            defer { lock.unlock() }
            return cursors
        }()

        var updatedCursors = existingCursors
        var newRecords: [String: TranscriptRecord] = [:]
        let dayFmt = Self.makeDayFormatter()

        let cutoff = Date().addingTimeInterval(-K.transcriptCutoffDays * 86400)
        let roots = brainRoots

        let fm = FileManager.default
        for (brainDir, surface) in roots {
            guard let convDirs = try? fm.contentsOfDirectory(
                at: brainDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for convDir in convDirs {
                let convId = convDir.lastPathComponent
                let transcriptURL = convDir
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl")
                guard let attrs = try? fm.attributesOfItem(atPath: transcriptURL.path),
                      let mtime = attrs[.modificationDate] as? Date,
                      mtime >= cutoff,
                      let sizeNum = attrs[.size] as? NSNumber else {
                    continue
                }
                let fileSize = sizeNum.uint64Value
                let prevOffset = updatedCursors[transcriptURL.path] ?? 0
                let startOffset: UInt64
                if fileSize < prevOffset {
                    // File truncated/replaced; re-read from start.
                    startOffset = 0
                } else if fileSize == prevOffset {
                    continue
                } else {
                    startOffset = prevOffset
                }

                let endOffset = scanFile(
                    path: transcriptURL.path,
                    conversationId: convId,
                    surface: surface,
                    startOffset: startOffset,
                    fileMtime: mtime,
                    dayFormatter: dayFmt,
                    into: &newRecords
                )
                updatedCursors[transcriptURL.path] = endOffset
            }
        }

        lock.lock()
        customPricing = localPricing
        accountMap = localAccountMap
        for (cid, t) in localTitles { titleByConv[cid] = t }
        for (cid, p) in localProjects { projectByConv[cid] = p }
        for (k, rec) in newRecords { records[k] = rec }
        cursors = updatedCursors
        _scanned = true
        lock.unlock()
    }

    private func scanFile(
        path: String,
        conversationId: String,
        surface: Surface,
        startOffset: UInt64,
        fileMtime: Date,
        dayFormatter: DateFormatter,
        into out: inout [String: TranscriptRecord]
    ) -> UInt64 {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return startOffset }
        defer { close(fd) }

        if startOffset > 0 {
            let sought = lseek(fd, off_t(startOffset), SEEK_SET)
            if sought < 0 { return startOffset }
        }

        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var pending = Data()
        var consumed = startOffset

        while true {
            let n = read(fd, &buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            autoreleasepool {
                pending.append(contentsOf: buffer[0..<n])
                var lineStart = pending.startIndex
                while let nl = pending[lineStart...].firstIndex(of: 0x0A) {
                    let lineData = pending[lineStart..<nl]
                    let advance = pending.distance(from: lineStart, to: nl) + 1
                    consumed += UInt64(advance)
                    if let rec = parseLine(
                        Data(lineData),
                        conversationId: conversationId,
                        surface: surface,
                        fallbackDate: fileMtime,
                        dayFormatter: dayFormatter
                    ) {
                        out[rec.dedupeKey] = rec
                    }
                    lineStart = pending.index(after: nl)
                }
                if lineStart > pending.startIndex {
                    pending.removeSubrange(pending.startIndex..<lineStart)
                }
            }
        }
        // Trailing incomplete line (no '\n') is intentionally NOT consumed yet.
        return consumed
    }

    private func parseLine(
        _ data: Data,
        conversationId: String,
        surface: Surface,
        fallbackDate: Date,
        dayFormatter: DateFormatter
    ) -> TranscriptRecord? {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard (obj["type"] as? String) == "PLANNER_RESPONSE" else { return nil }

        let input = max(0, obj["input_tokens"] as? Int ?? 0)
        let cacheRead = max(0, obj["cache_read_tokens"] as? Int ?? 0)
        let output = max(0, obj["output_tokens"] as? Int ?? 0)
        guard input + cacheRead + output > 0 else { return nil }

        let rawModel = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = rawModel.isEmpty ? "unknown" : rawModel
        let stepIdx = obj["step_index"] as? Int ?? -1
        let created = Parse.date(obj["created_at"]) ?? fallbackDate
        let dayKey = dayFormatter.string(from: created)
        let dedupeKey = "\(conversationId):\(stepIdx):\(dayKey)"

        return TranscriptRecord(
            dedupeKey: dedupeKey,
            conversationId: conversationId,
            surface: surface,
            dayKey: dayKey,
            model: model,
            inputTokens: input,
            cacheReadTokens: cacheRead,
            outputTokens: output
        )
    }

    private func loadConversationMetadata(
        accountMap: [String: DiskStateReader.SessionAccountEntry]
    ) -> (titles: [String: String], projects: [String: String]) {
        var titles: [String: String] = [:]
        var projects: [String: String] = [:]

        // 1. SQLite summaries (CLI + Antigravity App)
        for dbURL in summaryDBs where FileManager.default.fileExists(atPath: dbURL.path) {
            var db: OpaquePointer?
            let uri = K.sqliteReadOnlyURI(for: dbURL)
            guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
                  let handle = db else {
                if let db = db { sqlite3_close(db) }
                continue
            }
            var stmt: OpaquePointer?
            let sql = "SELECT conversation_id, title, preview, workspace_uris FROM conversation_summaries"
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                while sqlite3_step(s) == SQLITE_ROW {
                    let cid = sCol(s, 0)
                    guard !cid.isEmpty else { continue }
                    let title = sCol(s, 1)
                    let preview = sCol(s, 2)
                    let uris = sCol(s, 3)

                    if !title.isEmpty {
                        titles[cid] = title
                    } else if titles[cid] == nil, !preview.isEmpty {
                        let firstLine = preview.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? preview
                        titles[cid] = String(firstLine.prefix(80))
                    }
                    if projects[cid] == nil, let proj = extractProjectFromURIs(uris) {
                        projects[cid] = proj
                    }
                }
                sqlite3_finalize(s)
            }
            sqlite3_close(handle)
        }

        // 2. Active session-accounts cwd fallback
        for (cid, entry) in accountMap {
            if projects[cid] == nil, let cwd = entry.cwd, !cwd.isEmpty {
                projects[cid] = URL(fileURLWithPath: cwd).lastPathComponent
            }
        }
        return (titles, projects)
    }

    private func sCol(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cStr)
    }

    private func extractProjectFromURIs(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        if let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = arr.first {
            return projectName(fromURI: first)
        }
        return projectName(fromURI: raw)
    }

    private func projectName(fromURI uri: String) -> String? {
        let cleaned = uri.trimmingCharacters(in: CharacterSet(charactersIn: "[]\"' "))
        if let url = URL(string: cleaned), url.isFileURL {
            return url.lastPathComponent
        }
        if cleaned.hasPrefix("/") {
            return URL(fileURLWithPath: cleaned).lastPathComponent
        }
        return nil
    }

    func report(
        days: Int,
        accountFilter: String?,
        excludedAccounts: Set<String> = [],
        aliases: [String: String]
    ) -> CostReport {
        // Snapshot shared state under lock so report aggregation runs lock-free.
        let snapRecords: [TranscriptRecord]
        let snapAccountMap: [String: DiskStateReader.SessionAccountEntry]
        let snapProjects: [String: String]
        let snapCustomPricing: [(prefix: String, rate: ModelRate)]
        lock.lock()
        snapRecords = Array(records.values)
        snapAccountMap = accountMap
        snapProjects = projectByConv
        snapCustomPricing = customPricing
        lock.unlock()

        let dayFmt = Self.makeDayFormatter()
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var allowedDays: [String] = []
        var allowedDates: [Date] = []
        for offset in stride(from: days - 1, through: 0, by: -1) {
            if let d = cal.date(byAdding: .day, value: -offset, to: today) {
                allowedDays.append(dayFmt.string(from: d))
                allowedDates.append(d)
            }
        }
        let daySet = Set(allowedDays)
        var dailyCost: [String: Double] = [:]
        var dailyTokens: [String: Double] = [:]
        var total = Bucket()
        var byAccount: [String: Bucket] = [:]
        var byProject: [String: Bucket] = [:]
        var byModel: [String: Bucket] = [:]
        var partial = false

        var convReportedCostApplied = Set<String>()

        for rec in snapRecords where daySet.contains(rec.dayKey) {
            let entry = snapAccountMap[rec.conversationId]
            let accountKey = entry?.email ?? K.unassignedAccountKey

            if let filter = accountFilter, filter != accountKey {
                continue
            }
            if excludedAccounts.contains(accountKey) {
                continue
            }

            let estimated = Pricing.estimateCost(
                model: rec.model,
                inputTokens: rec.inputTokens,
                cacheReadTokens: rec.cacheReadTokens,
                outputTokens: rec.outputTokens,
                custom: snapCustomPricing
            )

            var stepCost = estimated ?? 0
            var stepPriced = (estimated != nil)
            if !stepPriced {
                if let reported = entry?.sessionCostUSD, reported > 0,
                   !convReportedCostApplied.contains(rec.conversationId) {
                    stepCost = reported
                    stepPriced = true
                    convReportedCostApplied.insert(rec.conversationId)
                } else {
                    partial = true
                }
            }

            let toks = rec.totalTokens
            total.add(cost: stepCost, tokens: toks, priced: stepPriced)
            dailyCost[rec.dayKey, default: 0] += stepCost
            dailyTokens[rec.dayKey, default: 0] += Double(toks)
            byAccount[accountKey, default: Bucket()].add(cost: stepCost, tokens: toks, priced: stepPriced)

            let project = snapProjects[rec.conversationId] ?? rec.surface.badge
            byProject[project, default: Bucket()].add(cost: stepCost, tokens: toks, priced: stepPriced)
            byModel[rec.model, default: Bucket()].add(cost: stepCost, tokens: toks, priced: stepPriced)
        }

        let sortedAccounts = byAccount.map { (key, bucket) -> (String, String, Bucket) in
            let label: String
            if key == K.unassignedAccountKey {
                label = L10n.unassignedAccount
            } else if let alias = aliases[key], !alias.isEmpty {
                label = alias
            } else {
                label = K.defaultShortTag(for: key)
            }
            return (label, key, bucket)
        }.sorted {
            if $0.2.cost != $1.2.cost { return $0.2.cost > $1.2.cost }
            return $0.2.tokens > $1.2.tokens
        }

        let sortedProjects = byProject.map { ($0.key, $0.value) }.sorted {
            if $0.1.cost != $1.1.cost { return $0.1.cost > $1.1.cost }
            return $0.1.tokens > $1.1.tokens
        }

        let sortedModels = byModel.map { ($0.key, $0.value) }.sorted {
            if $0.1.cost != $1.1.cost { return $0.1.cost > $1.1.cost }
            return $0.1.tokens > $1.1.tokens
        }

        return CostReport(
            total: total,
            daily: allowedDays.map { dailyCost[$0] ?? 0 },
            dailyTokens: allowedDays.map { dailyTokens[$0] ?? 0 },
            dailyDates: allowedDates,
            byAccount: sortedAccounts,
            byProject: sortedProjects,
            byModel: sortedModels,
            partial: partial
        )
    }
}
