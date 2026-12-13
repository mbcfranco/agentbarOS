// CostScanner.swift
//
// Incremental local session rollout scanner for OpenAI Codex (CLI, IDE, Desktop App).
// Reads ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl using POSIX read(2) with
// per-file byte offsets and autoreleasepool blocks.
//
// Also reads non-secret thread metadata (title, cwd, source, creator_account_id)
// from ~/.codex/state_5.sqlite in immutable read-only mode.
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
    /// Built-in OpenAI API reference list prices (USD per 1M tokens).
    /// Unreleased or preview models without official public list prices are
    /// intentionally omitted rather than guessed (the panel displays tokens only
    /// unless overridden via ~/.codex/codex-bar/pricing.json).
    ///
    /// Order matters: more specific model IDs come before shorter family prefixes.
    private static let defaultEntries: [(prefix: String, rate: ModelRate)] = [
        // GPT-5 family
        ("gpt-5.4-nano",       ModelRate(inputPerMillion: 0.20, outputPerMillion: 1.25, cacheReadMultiplier: 0.10)),
        ("gpt-5.4-mini",       ModelRate(inputPerMillion: 0.75, outputPerMillion: 4.50, cacheReadMultiplier: 0.10)),
        ("gpt-5.4",            ModelRate(inputPerMillion: 2.50, outputPerMillion: 15.0, cacheReadMultiplier: 0.10)),
        ("gpt-5.3-codex",      ModelRate(inputPerMillion: 1.75, outputPerMillion: 14.0, cacheReadMultiplier: 0.10)),
        ("gpt-5.2-codex",      ModelRate(inputPerMillion: 1.75, outputPerMillion: 14.0, cacheReadMultiplier: 0.10)),
        ("gpt-5.2",            ModelRate(inputPerMillion: 1.75, outputPerMillion: 14.0, cacheReadMultiplier: 0.10)),
        ("gpt-5.1-codex-mini", ModelRate(inputPerMillion: 0.25, outputPerMillion: 2.00, cacheReadMultiplier: 0.10)),
        ("gpt-5.1-codex",      ModelRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.10)),
        ("gpt-5.1",            ModelRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.10)),
        ("gpt-5-codex",        ModelRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.10)),
        ("gpt-5-nano",         ModelRate(inputPerMillion: 0.05, outputPerMillion: 0.40, cacheReadMultiplier: 0.10)),
        ("gpt-5-mini",         ModelRate(inputPerMillion: 0.25, outputPerMillion: 2.00, cacheReadMultiplier: 0.10)),
        ("gpt-5",              ModelRate(inputPerMillion: 1.25, outputPerMillion: 10.0, cacheReadMultiplier: 0.10)),
        // Codex mini
        ("codex-mini",         ModelRate(inputPerMillion: 1.50, outputPerMillion: 6.00, cacheReadMultiplier: 0.25)),
        // o-series reasoning models
        ("o4-mini",            ModelRate(inputPerMillion: 1.10, outputPerMillion: 4.40, cacheReadMultiplier: 0.25)),
        ("o3-pro",             ModelRate(inputPerMillion: 20.0, outputPerMillion: 80.0, cacheReadMultiplier: 0.25)),
        ("o3-mini",            ModelRate(inputPerMillion: 1.10, outputPerMillion: 4.40, cacheReadMultiplier: 0.50)),
        ("o3",                 ModelRate(inputPerMillion: 2.00, outputPerMillion: 8.00, cacheReadMultiplier: 0.25)),
        ("o1-mini",            ModelRate(inputPerMillion: 1.10, outputPerMillion: 4.40, cacheReadMultiplier: 0.50)),
        ("o1",                 ModelRate(inputPerMillion: 15.0, outputPerMillion: 60.0, cacheReadMultiplier: 0.50)),
        // GPT-4.1 & GPT-4o families
        ("gpt-4.1-nano",       ModelRate(inputPerMillion: 0.10, outputPerMillion: 0.40, cacheReadMultiplier: 0.25)),
        ("gpt-4.1-mini",       ModelRate(inputPerMillion: 0.40, outputPerMillion: 1.60, cacheReadMultiplier: 0.25)),
        ("gpt-4.1",            ModelRate(inputPerMillion: 2.00, outputPerMillion: 8.00, cacheReadMultiplier: 0.25)),
        ("gpt-4o-mini",        ModelRate(inputPerMillion: 0.15, outputPerMillion: 0.60, cacheReadMultiplier: 0.50)),
        ("gpt-4o",             ModelRate(inputPerMillion: 2.50, outputPerMillion: 10.0, cacheReadMultiplier: 0.50)),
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
        // Longer prefixes match first so specific overrides beat family prefixes.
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

    /// Computes USD cost from non-cached input tokens, cached input tokens, and output tokens.
    static func estimateCost(
        model: String,
        nonCachedInputTokens: Int,
        cacheReadTokens: Int,
        outputTokens: Int,
        custom: [(prefix: String, rate: ModelRate)]
    ) -> Double? {
        guard let r = rate(for: model, custom: custom) else { return nil }
        let inputPart = (Double(nonCachedInputTokens) + Double(cacheReadTokens) * r.cacheReadMultiplier) * r.inputPerMillion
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
    let sessionId: String
    let surface: Surface
    let dayKey: String // yyyy-MM-dd in local timezone
    let model: String
    /// Non-cached input tokens (input_tokens - cached_input_tokens).
    let nonCachedInputTokens: Int
    let cacheReadTokens: Int
    let outputTokens: Int

    var totalTokens: Int { nonCachedInputTokens + cacheReadTokens + outputTokens }
}

final class CostStore {
    private struct FileScanState {
        var offset: UInt64 = 0
        var sessionId: String = ""
        var surface: Surface = .cli
        var cwd: String = ""
        var model: String = "unknown"
        var creatorAccountId: String?
        var hasModernTokenRecords: Bool = false
        var lineIndex: Int = 0
    }

    struct PassiveRateLimitObservation {
        let accountId: String?
        let groups: QuotaGroups
        let at: Date
        let surface: Surface
    }

    private let lock = NSLock()
    private let sessionsRoot: URL
    private let customPricingURL: URL
    private let sessionAccountsURL: URL
    private let accountIdsURL: URL
    private let stateDBURL: URL

    private var _scanned = false
    private var records: [String: TranscriptRecord] = [:]
    private var fileStates: [String: FileScanState] = [:]
    private var projectBySession: [String: String] = [:]
    private var titleBySession: [String: String] = [:]
    private var creatorAccountBySession: [String: String] = [:]
    private var accountMap: [String: DiskStateReader.SessionAccountEntry] = [:]
    private var accountIdToEmail: [String: String] = [:]
    private var customPricing: [(prefix: String, rate: ModelRate)] = []
    private var _latestPassiveLimits: PassiveRateLimitObservation?

    init(
        sessionsRoot: URL = K.codexSessionsDir,
        customPricingURL: URL = K.customPricingFile,
        sessionAccountsURL: URL = K.sessionAccountsFile,
        accountIdsURL: URL = K.accountIdsFile,
        stateDBURL: URL = K.codexStateDB
    ) {
        self.sessionsRoot = sessionsRoot
        self.customPricingURL = customPricingURL
        self.sessionAccountsURL = sessionAccountsURL
        self.accountIdsURL = accountIdsURL
        self.stateDBURL = stateDBURL
    }

    var scanned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _scanned
    }

    var latestPassiveLimits: PassiveRateLimitObservation? {
        lock.lock()
        defer { lock.unlock() }
        return _latestPassiveLimits
    }

    private static func makeDayFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }

    func titleForSession(_ sessionId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return titleBySession[sessionId]
    }

    /// Runs on costQueue. Performs all disk & SQLite I/O into local variables,
    /// then acquires `lock` briefly to commit updates without blocking readers.
    func scan() {
        let localPricing = Pricing.loadCustomEntries(from: customPricingURL)
        let localAccountMap = DiskStateReader.readSessionAccountMap(from: sessionAccountsURL)
        let localAccountIdMap = DiskStateReader.readAccountIdMap(from: accountIdsURL)

        var localTitles: [String: String] = [:]
        var localProjects: [String: String] = [:]
        var localCreators: [String: String] = [:]

        // 1. Read thread titles, cwds, and creator_account_id from state_5.sqlite (RO immutable).
        for t in CodexStateDBReader.readThreads(from: stateDBURL) {
            if !t.title.isEmpty { localTitles[t.id] = t.title }
            if !t.cwd.isEmpty { localProjects[t.id] = URL(fileURLWithPath: t.cwd).lastPathComponent }
            if let aid = t.creatorAccountId { localCreators[t.id] = aid }
        }
        for (sid, entry) in localAccountMap {
            if localProjects[sid] == nil, let cwd = entry.cwd, !cwd.isEmpty {
                localProjects[sid] = URL(fileURLWithPath: cwd).lastPathComponent
            }
        }

        let existingStates: [String: FileScanState] = {
            lock.lock()
            defer { lock.unlock() }
            return fileStates
        }()

        var updatedStates = existingStates
        var newRecords: [String: TranscriptRecord] = [:]
        var freshestPassive: PassiveRateLimitObservation?
        let dayFmt = Self.makeDayFormatter()
        let cutoff = Date().addingTimeInterval(-K.transcriptCutoffDays * 86400)

        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            while let item = enumerator.nextObject() as? URL {
                guard item.pathExtension == "jsonl" else { continue }
                guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      let mtime = values.contentModificationDate,
                      mtime >= cutoff,
                      let sizeInt = values.fileSize else {
                    continue
                }
                let fileSize = UInt64(max(0, sizeInt))
                var st = updatedStates[item.path] ?? FileScanState()
                if st.sessionId.isEmpty {
                    st.sessionId = extractSessionId(fromFilename: item.lastPathComponent)
                }

                if fileSize < st.offset {
                    st = FileScanState()
                    st.sessionId = extractSessionId(fromFilename: item.lastPathComponent)
                } else if fileSize == st.offset {
                    continue
                }

                var filePassive: PassiveRateLimitObservation?
                scanFile(
                    path: item.path,
                    state: &st,
                    fileMtime: mtime,
                    dayFormatter: dayFmt,
                    into: &newRecords,
                    passiveLimits: &filePassive
                )
                updatedStates[item.path] = st

                if !st.cwd.isEmpty && localProjects[st.sessionId] == nil {
                    localProjects[st.sessionId] = URL(fileURLWithPath: st.cwd).lastPathComponent
                }
                if let aid = st.creatorAccountId, !aid.isEmpty {
                    localCreators[st.sessionId] = aid
                }
                if let fp = filePassive {
                    if freshestPassive == nil || fp.at > freshestPassive!.at {
                        freshestPassive = fp
                    }
                }
            }
        }

        lock.lock()
        customPricing = localPricing
        accountMap = localAccountMap
        accountIdToEmail = localAccountIdMap
        for (sid, t) in localTitles { titleBySession[sid] = t }
        for (sid, p) in localProjects { projectBySession[sid] = p }
        for (sid, aid) in localCreators { creatorAccountBySession[sid] = aid }
        for (k, rec) in newRecords { records[k] = rec }
        fileStates = updatedStates
        if let fp = freshestPassive {
            if _latestPassiveLimits == nil || fp.at >= _latestPassiveLimits!.at {
                _latestPassiveLimits = fp
            }
        }
        _scanned = true
        lock.unlock()
    }

    private func extractSessionId(fromFilename name: String) -> String {
        let stem = name.replacingOccurrences(of: ".jsonl", with: "")
        // Format: rollout-2026-12-13T14-26-03-<uuid>
        if stem.hasPrefix("rollout-"), stem.count > 28 {
            return String(stem.dropFirst(28))
        }
        return stem
    }

    private func scanFile(
        path: String,
        state: inout FileScanState,
        fileMtime: Date,
        dayFormatter: DateFormatter,
        into out: inout [String: TranscriptRecord],
        passiveLimits: inout PassiveRateLimitObservation?
    ) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }

        if state.offset > 0 {
            let sought = lseek(fd, off_t(state.offset), SEEK_SET)
            if sought < 0 { return }
        }

        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var pending = Data()
        var consumed = state.offset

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
                    state.lineIndex += 1
                    parseLine(
                        Data(lineData),
                        state: &state,
                        fallbackDate: fileMtime,
                        dayFormatter: dayFormatter,
                        into: &out,
                        passiveLimits: &passiveLimits
                    )
                    lineStart = pending.index(after: nl)
                }
                if lineStart > pending.startIndex {
                    pending.removeSubrange(pending.startIndex..<lineStart)
                }
            }
        }
        // Trailing incomplete line (no '\n') is intentionally NOT consumed yet.
        state.offset = consumed
    }

    private func parseLine(
        _ data: Data,
        state: inout FileScanState,
        fallbackDate: Date,
        dayFormatter: DateFormatter,
        into out: inout [String: TranscriptRecord],
        passiveLimits: inout PassiveRateLimitObservation?
    ) {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        let payload = obj["payload"] as? [String: Any] ?? [:]

        switch type {
        case "session_meta":
            if let sid = payload["id"] as? String, !sid.isEmpty {
                state.sessionId = sid
            }
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                state.cwd = cwd
            }
            let src = (payload["source"] as? String) ?? (payload["originator"] as? String)
            state.surface = Surface.fromCodexSource(src)
            if let aid = payload["creator_account_id"] as? String, !aid.isEmpty {
                state.creatorAccountId = aid
            }

        case "turn_context":
            if let m = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                state.model = m
            }
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                state.cwd = cwd
            }

        case "token_usage_record":
            state.hasModernTokenRecords = true
            guard let usage = payload["usage"] as? [String: Any] else { return }
            let rawInput = max(0, usage["input_tokens"] as? Int ?? 0)
            let cachedInput = min(rawInput, max(0, usage["cached_input_tokens"] as? Int ?? 0))
            let nonCachedInput = max(0, rawInput - cachedInput)
            let output = max(0, usage["output_tokens"] as? Int ?? 0)
            guard nonCachedInput + cachedInput + output > 0 else { return }

            let rawModel = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let model = rawModel.isEmpty ? state.model : rawModel
            let created = Parse.date(obj["timestamp"]) ?? fallbackDate
            let dayKey = dayFormatter.string(from: created)
            let respId = (payload["response_id"] as? String) ?? "ord\(obj["ordinal"] as? Int ?? state.lineIndex)"
            let sid = (payload["session_id"] as? String) ?? (payload["thread_id"] as? String) ?? state.sessionId
            let dedupeKey = "\(sid):\(respId):\(dayKey)"

            out[dedupeKey] = TranscriptRecord(
                dedupeKey: dedupeKey,
                sessionId: sid,
                surface: state.surface,
                dayKey: dayKey,
                model: model.isEmpty ? "unknown" : model,
                nonCachedInputTokens: nonCachedInput,
                cacheReadTokens: cachedInput,
                outputTokens: output
            )

        case "event_msg":
            guard (payload["type"] as? String) == "token_count" else { return }
            let eventDate = Parse.date(obj["timestamp"]) ?? fallbackDate

            // Passive rate limits from rollout logs (useful fallback if RPC is unavailable).
            if let rl = payload["rate_limits"] as? [String: Any] {
                let pair = CodexRPCProvider.parseRateLimitSnapshot(rl, now: eventDate)
                if pair.hasData {
                    var groups = QuotaGroups()
                    let lid = (rl["limit_id"] as? String ?? "codex").lowercased()
                    if lid == "codex" {
                        groups.codex = pair
                    } else {
                        let name = Parse.formatLimitName(id: lid, name: rl["limit_name"] as? String)
                        groups.extras = [ExtraQuotaBucket(id: lid, name: name, pair: pair)]
                    }
                    let obs = PassiveRateLimitObservation(
                        accountId: state.creatorAccountId,
                        groups: groups,
                        at: eventDate,
                        surface: state.surface
                    )
                    if passiveLimits == nil || obs.at >= passiveLimits!.at {
                        passiveLimits = obs
                    }
                }
            }

            // Legacy rollout fallback: only count event_msg:token_count when no modern
            // `token_usage_record` exists in the same rollout file (prevents double counting).
            guard !state.hasModernTokenRecords,
                  let info = payload["info"] as? [String: Any],
                  let lastUsage = info["last_token_usage"] as? [String: Any] else {
                return
            }
            let rawInput = max(0, lastUsage["input_tokens"] as? Int ?? 0)
            let cachedInput = min(rawInput, max(0, lastUsage["cached_input_tokens"] as? Int ?? 0))
            let nonCachedInput = max(0, rawInput - cachedInput)
            let output = max(0, lastUsage["output_tokens"] as? Int ?? 0)
            guard nonCachedInput + cachedInput + output > 0 else { return }

            let dayKey = dayFormatter.string(from: eventDate)
            let ordinal = obj["ordinal"] as? Int ?? state.lineIndex
            let dedupeKey = "\(state.sessionId):tc:\(ordinal):\(dayKey)"
            out[dedupeKey] = TranscriptRecord(
                dedupeKey: dedupeKey,
                sessionId: state.sessionId,
                surface: state.surface,
                dayKey: dayKey,
                model: state.model.isEmpty ? "unknown" : state.model,
                nonCachedInputTokens: nonCachedInput,
                cacheReadTokens: cachedInput,
                outputTokens: output
            )

        default:
            break
        }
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
        let snapCreators: [String: String]
        let snapAccountIdToEmail: [String: String]
        let snapProjects: [String: String]
        let snapCustomPricing: [(prefix: String, rate: ModelRate)]
        lock.lock()
        snapRecords = Array(records.values)
        snapAccountMap = accountMap
        snapCreators = creatorAccountBySession
        snapAccountIdToEmail = accountIdToEmail
        snapProjects = projectBySession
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

        for rec in snapRecords where daySet.contains(rec.dayKey) {
            let entry = snapAccountMap[rec.sessionId]
            let resolvedEmail: String?
            if let e = entry?.email, !e.isEmpty {
                resolvedEmail = e
            } else if let aid = snapCreators[rec.sessionId], let mapped = snapAccountIdToEmail[aid] {
                resolvedEmail = mapped
            } else {
                resolvedEmail = nil
            }
            let accountKey = resolvedEmail ?? K.unassignedAccountKey

            if let filter = accountFilter, filter != accountKey {
                continue
            }
            if excludedAccounts.contains(accountKey) {
                continue
            }

            let estimated = Pricing.estimateCost(
                model: rec.model,
                nonCachedInputTokens: rec.nonCachedInputTokens,
                cacheReadTokens: rec.cacheReadTokens,
                outputTokens: rec.outputTokens,
                custom: snapCustomPricing
            )

            let stepCost = estimated ?? 0
            let stepPriced = (estimated != nil)
            if !stepPriced {
                partial = true
            }

            let toks = rec.totalTokens
            total.add(cost: stepCost, tokens: toks, priced: stepPriced)
            dailyCost[rec.dayKey, default: 0] += stepCost
            dailyTokens[rec.dayKey, default: 0] += Double(toks)
            byAccount[accountKey, default: Bucket()].add(cost: stepCost, tokens: toks, priced: stepPriced)

            let project = snapProjects[rec.sessionId] ?? rec.surface.badge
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
