// DataSources.swift
//
// Read-only providers for OpenAI Codex (`codex app-server` stdio JSON-RPC),
// read-only SQLite thread metadata (`~/.codex/state_5.sqlite`), and local
// state files under `~/.codex/codex-bar/`.
//
// Security invariant: NEVER reads Keychain, `~/.codex/auth.json`, or any token key.

import Foundation
import SQLite3

// MARK: - Subprocess runner (read-only, bounded timeout)

enum Subprocess {
    struct Output {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        stdinData: Data? = nil,
        environment: [String: String]? = nil
    ) -> Output? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let env = environment {
            proc.environment = env
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        // Register terminationHandler BEFORE proc.run() so ultra-fast exits never race the semaphore.
        let waitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in waitSem.signal() }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            return nil
        }

        if let data = stdinData, let p = inPipe {
            DispatchQueue.global(qos: .utility).async {
                p.fileHandleForWriting.write(data)
                try? p.fileHandleForWriting.close()
            }
        }

        let group = DispatchGroup()
        let dataLock = NSLock()
        var outData = Data()
        var errData = Data()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = outPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            outData = d
            dataLock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = errPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock()
            errData = d
            dataLock.unlock()
            group.leave()
        }

        let deadline = DispatchTime.now() + timeout
        var timedOut = false
        if waitSem.wait(timeout: deadline) == .timedOut {
            timedOut = true
            proc.terminate()
            if waitSem.wait(timeout: .now() + 0.5) == .timedOut, proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = waitSem.wait(timeout: .now() + 0.5)
            }
        }
        _ = group.wait(timeout: .now() + 2)

        let exitCode: Int32 = proc.isRunning ? -1 : proc.terminationStatus
        dataLock.lock()
        let capturedOut = outData
        let capturedErr = errData
        dataLock.unlock()
        return Output(exitCode: exitCode, stdout: capturedOut, stderr: capturedErr, timedOut: timedOut)
    }
}

// MARK: - OpenAI Codex CLI (`codex app-server --listen stdio://`)

enum CodexRPCProvider {
    enum FetchResult {
        case ok(AccountQuotaSnapshot)
        case binaryNotFound
        case signedOut
        case failed(String)
    }

    static func findBinary() -> String? {
        let fm = FileManager.default
        let home = K.home.path
        let candidates = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.cargo/bin/codex",
            "/usr/bin/codex",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                // Skip relative or empty PATH entries (e.g. ".") to prevent binary hijacking.
                guard dir.hasPrefix("/") else { continue }
                let full = "\(dir)/codex"
                if fm.isExecutableFile(atPath: full) { return full }
            }
        }
        return nil
    }

    private static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = K.home.path
        let extra = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.cargo/bin:/usr/bin:/bin"
        if let cur = env["PATH"], !cur.isEmpty {
            env["PATH"] = "\(extra):\(cur)"
        } else {
            env["PATH"] = extra
        }
        return env
    }

    /// Queries the official `codex app-server` over stdio JSON-RPC for the signed-in account
    /// and live rate-limit windows. Zero direct HTTP calls and zero credential reading.
    static func fetchUsage(timeout: TimeInterval = K.cliTimeout) -> FetchResult {
        guard let binary = findBinary() else {
            return .binaryNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["app-server", "--listen", "stdio://"]
        proc.environment = childEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let waitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in waitSem.signal() }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            return .failed("could not launch codex")
        }

        // Write JSON-RPC handshake + account/read + account/rateLimits/read.
        let requests: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": ["name": "codex-status", "version": "1.0.0"],
                    "capabilities": ["experimentalApi": true],
                ],
            ],
            [
                "jsonrpc": "2.0",
                "method": "initialized",
                "params": [String: Any](),
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "account/read",
                "params": [String: Any](),
            ],
            [
                "jsonrpc": "2.0",
                "id": 3,
                "method": "account/rateLimits/read",
                "params": [String: Any](),
            ],
        ]

        var wire = Data()
        for req in requests {
            if let line = try? JSONSerialization.data(withJSONObject: req, options: []) {
                wire.append(line)
                wire.append(0x0A)
            }
        }
        inPipe.fileHandleForWriting.write(wire)

        let msgLock = NSLock()
        var responses: [Int: [String: Any]] = [:]
        var errText = ""
        let doneSem = DispatchSemaphore(value: 0)
        var signaledDone = false

        // Drain stderr concurrently to avoid pipe deadlocks.
        DispatchQueue.global(qos: .utility).async {
            let d = errPipe.fileHandleForReading.readDataToEndOfFile()
            let s = String(data: d, encoding: .utf8) ?? ""
            msgLock.lock()
            errText = s
            msgLock.unlock()
        }

        // Read newline-delimited JSON-RPC responses from stdout.
        DispatchQueue.global(qos: .utility).async {
            let fd = outPipe.fileHandleForReading.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 16_384)
            var pending = Data()
            while true {
                let n = read(fd, &buf, buf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let lineData = Data(pending[pending.startIndex..<nl])
                    pending.removeSubrange(pending.startIndex...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                       let id = obj["id"] as? Int {
                        msgLock.lock()
                        responses[id] = obj
                        let ready = responses[2] != nil && responses[3] != nil
                        if ready && !signaledDone {
                            signaledDone = true
                            doneSem.signal()
                        }
                        msgLock.unlock()
                        if ready { return }
                    }
                }
            }
            msgLock.lock()
            if !signaledDone {
                signaledDone = true
                doneSem.signal()
            }
            msgLock.unlock()
        }

        let timedOut = doneSem.wait(timeout: .now() + timeout) == .timedOut
        try? inPipe.fileHandleForWriting.close()
        if proc.isRunning {
            proc.terminate()
            if waitSem.wait(timeout: .now() + 0.5) == .timedOut, proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = waitSem.wait(timeout: .now() + 0.5)
            }
        }

        msgLock.lock()
        let respAccount = responses[2]
        let respLimits = responses[3]
        let capturedErr = errText.trimmingCharacters(in: .whitespacesAndNewlines)
        msgLock.unlock()

        if timedOut && respAccount == nil && respLimits == nil {
            return .failed("timeout")
        }

        return parseRPCResponses(accountResp: respAccount, limitsResp: respLimits, stderrText: capturedErr)
    }

    static func parseRPCResponses(
        accountResp: [String: Any]?,
        limitsResp: [String: Any]?,
        stderrText: String = "",
        now: Date = Date()
    ) -> FetchResult {
        if let err = accountResp?["error"] as? [String: Any] {
            let msg = (err["message"] as? String ?? "account error").trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.lowercased().contains("auth") || msg.lowercased().contains("login") || msg.lowercased().contains("sign") {
                return .signedOut
            }
            return .failed(String(msg.prefix(80)))
        }

        let accountResult = accountResp?["result"] as? [String: Any]
        let accountObj = accountResult?["account"] as? [String: Any]
        let accountType = (accountObj?["type"] as? String ?? "").lowercased()

        if accountObj == nil {
            if let reqAuth = accountResult?["requiresOpenaiAuth"] as? Bool, reqAuth {
                return .signedOut
            }
            if !stderrText.isEmpty {
                return .failed(String(stderrText.prefix(80)))
            }
            return .signedOut
        }

        let rawEmail = (accountObj?["email"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let planRaw = accountObj?["planType"] as? String
        let workspaceName = (accountObj?["workspaceName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let routing = accountResult?["workspaceRouting"] as? [String: Any]
        var accountId = (routing?["chatgptAccountId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let emailKey: String
        let planTier: String
        if !rawEmail.isEmpty {
            emailKey = rawEmail
            planTier = Parse.formatPlanTier(planRaw)
        } else if accountType == "apikey" {
            emailKey = "openai-api-key"
            planTier = "API Key"
        } else if !accountType.isEmpty {
            emailKey = accountType
            planTier = Parse.formatPlanTier(accountType)
        } else {
            return .signedOut
        }

        var groups = QuotaGroups()
        var finalPlan = planTier

        if let limitsResult = limitsResp?["result"] as? [String: Any] {
            if accountId == nil || accountId?.isEmpty == true {
                accountId = (limitsResult["accountId"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            groups = parseRateLimitsPayload(limitsResult, now: now, fallbackPlan: &finalPlan)
        } else if let err = limitsResp?["error"] as? [String: Any] {
            let msg = (err["message"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if accountType != "apikey" && !msg.isEmpty {
                if msg.lowercased().contains("429") || msg.lowercased().contains("rate") {
                    return .failed(String(msg.prefix(80)))
                }
            }
        }

        let snap = AccountQuotaSnapshot(
            email: emailKey,
            accountId: (accountId?.isEmpty == false) ? accountId : nil,
            planTier: finalPlan,
            workspaceName: workspaceName,
            groups: groups,
            source: .codexRPC,
            at: now,
            surface: .cli
        )
        return .ok(snap)
    }

    static func parseRateLimitsPayload(
        _ payload: [String: Any],
        now: Date = Date(),
        fallbackPlan: inout String
    ) -> QuotaGroups {
        var groups = QuotaGroups()

        if let resetObj = payload["rateLimitResetCredits"] as? [String: Any],
           let avail = resetObj["availableCount"] as? Int, avail > 0 {
            groups.resetCreditsAvailable = avail
        }

        if let primarySnap = payload["rateLimits"] as? [String: Any] {
            groups.codex = parseRateLimitSnapshot(primarySnap, now: now)
            if fallbackPlan.isEmpty, let pt = primarySnap["planType"] as? String {
                fallbackPlan = Parse.formatPlanTier(pt)
            }
            if let cred = parseCredits(primarySnap["credits"] as? [String: Any]) {
                groups.credits = cred
            }
        }

        if let byId = payload["rateLimitsByLimitId"] as? [String: Any] {
            var extras: [ExtraQuotaBucket] = []
            for (rawKey, rawVal) in byId {
                guard let snap = rawVal as? [String: Any] else { continue }
                let lid = (snap["limitId"] as? String ?? rawKey)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let pair = parseRateLimitSnapshot(snap, now: now)
                if lid.lowercased() == "codex" {
                    if !groups.codex.hasData && pair.hasData {
                        groups.codex = pair
                    }
                    if groups.credits == nil, let cred = parseCredits(snap["credits"] as? [String: Any]) {
                        groups.credits = cred
                    }
                    if fallbackPlan.isEmpty, let pt = snap["planType"] as? String {
                        fallbackPlan = Parse.formatPlanTier(pt)
                    }
                } else if pair.hasData {
                    let displayName = Parse.formatLimitName(id: lid, name: snap["limitName"] as? String)
                    extras.append(ExtraQuotaBucket(id: lid, name: displayName, pair: pair))
                }
            }
            extras.sort { $0.id < $1.id }
            groups.extras = extras
        }

        return groups
    }

    static func parseRateLimitSnapshot(_ snap: [String: Any], now: Date) -> QuotaPair {
        var pair = QuotaPair()
        let primary = parseRateLimitWindow(snap["primary"] as? [String: Any], now: now)
        let secondary = parseRateLimitWindow(snap["secondary"] as? [String: Any], now: now)

        // Classify windows by duration when provided (<= 24h -> 5h/primary, > 24h -> 7d/weekly).
        for (idx, maybeLim) in [primary, secondary].enumerated() {
            guard let lim = maybeLim else { continue }
            if let mins = lim.windowDurationMins {
                if mins <= 1440 {
                    pair.fiveHour = lim
                } else {
                    pair.weekly = lim
                }
            } else if idx == 0 {
                pair.fiveHour = lim
            } else {
                pair.weekly = lim
            }
        }
        return pair
    }

    private static func parseRateLimitWindow(_ dict: [String: Any]?, now: Date) -> Limit? {
        guard let dict = dict else { return nil }
        let usedPct = Parse.pct(dict["usedPercent"]) ?? Parse.pct(dict["used_percent"])
        guard let pct = usedPct else { return nil }
        let resetsAt = Parse.date(dict["resetsAt"]) ?? Parse.date(dict["resets_at"])
        let mins = (dict["windowDurationMins"] as? Int) ?? (dict["window_minutes"] as? Int)
        return Limit(usedPct: pct, resetsAt: resetsAt, updatedAt: now, windowDurationMins: mins)
    }

    private static func parseCredits(_ dict: [String: Any]?) -> CreditsInfo? {
        guard let dict = dict else { return nil }
        let hasCredits = dict["hasCredits"] as? Bool ?? dict["has_credits"] as? Bool ?? false
        let unlimited = dict["unlimited"] as? Bool ?? false
        let balance = dict["balance"] as? String
        return CreditsInfo(hasCredits: hasCredits, unlimited: unlimited, balance: balance)
    }
}

// MARK: - Codex SQLite state reader (`~/.codex/state_5.sqlite`, read-only immutable)

enum CodexStateDBReader {
    struct ThreadInfo {
        let id: String
        let title: String
        let cwd: String
        let surface: Surface
        let model: String
        let creatorAccountId: String?
        let updatedAt: Date
        let rolloutPath: String?
    }

    /// Reads recent non-archived threads from `~/.codex/state_5.sqlite` in immutable
    /// read-only mode so it never locks running Codex processes or touches credentials.
    static func readThreads(from dbURL: URL = K.codexStateDB, since cutoff: Date? = nil) -> [ThreadInfo] {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [] }

        var db: OpaquePointer?
        let uri = K.sqliteReadOnlyURI(for: dbURL)
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            if let db = db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(handle) }

        let sql = """
        SELECT id, title, name, preview, cwd, source, model, creator_account_id, updated_at, rollout_path
        FROM threads
        WHERE archived = 0
        ORDER BY updated_at DESC
        LIMIT 250
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let statement = stmt else {
            return []
        }
        defer { sqlite3_finalize(statement) }

        var out: [ThreadInfo] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = colText(statement, 0)
            guard !id.isEmpty else { continue }
            let rawTitle = colText(statement, 1)
            let rawName = colText(statement, 2)
            let rawPreview = colText(statement, 3)
            let cwd = colText(statement, 4)
            let rawSource = colText(statement, 5)
            // Skip internal subagent rows (e.g. guardian / thread_spawn JSON strings).
            if rawSource.hasPrefix("{") { continue }

            let model = colText(statement, 6)
            let creatorAcc = colText(statement, 7)
            let updatedSec = sqlite3_column_int64(statement, 8)
            let updatedAt = updatedSec > 0
                ? Date(timeIntervalSince1970: Double(updatedSec))
                : .distantPast
            if let cutoff = cutoff, updatedAt < cutoff { continue }

            let rolloutPath = colText(statement, 9)
            let title: String
            if !rawName.isEmpty {
                title = rawName
            } else if !rawTitle.isEmpty {
                title = rawTitle
            } else if !rawPreview.isEmpty {
                let firstLine = rawPreview.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? rawPreview
                title = String(firstLine.prefix(80))
            } else {
                title = ""
            }

            out.append(ThreadInfo(
                id: id,
                title: title,
                cwd: cwd,
                surface: Surface.fromCodexSource(rawSource),
                model: model,
                creatorAccountId: creatorAcc.isEmpty ? nil : creatorAcc,
                updatedAt: updatedAt,
                rolloutPath: rolloutPath.isEmpty ? nil : rolloutPath
            ))
        }
        return out
    }

    private static func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cStr).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Local disk state (`~/.codex/codex-bar/`)

enum DiskStateReader {
    static func readAccountIdMap(from file: URL = K.accountIdsFile) -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }

    static func writeAccountIdMapping(accountId: String, email: String, to file: URL = K.accountIdsFile) {
        let aid = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !aid.isEmpty, !em.isEmpty else { return }
        var current = readAccountIdMap(from: file)
        if current[aid] == em { return }
        current[aid] = em
        atomicWriteJSON(current, to: file)
    }

    static func readSavedAccountSnapshots(from dir: URL = K.accountsDir) -> [AccountQuotaSnapshot] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        var results: [AccountQuotaSnapshot] = []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let email = (obj["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !email.isEmpty else {
                continue
            }

            let accountId = (obj["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let planTier = obj["plan_tier"] as? String ?? ""
            let workspaceName = obj["workspace_name"] as? String ?? ""
            let sourceStr = obj["source"] as? String ?? "savedSnapshot"
            let source: DataSource
            switch sourceStr {
            case "codexRPC":   source = .codexRPC
            case "rolloutLog": source = .rolloutLog
            case "stateDB":    source = .stateDB
            default:           source = .savedSnapshot
            }
            let updatedAt = Parse.date(obj["updated_at"])
            let surface = (obj["surface"] as? String).flatMap(Surface.init(rawValue:))

            var groups = QuotaGroups()
            if let g = obj["groups"] as? [String: Any] {
                groups.codex = parsePair(g["codex"] as? [String: Any])
                if let rawExtras = g["extras"] as? [[String: Any]] {
                    for ex in rawExtras {
                        guard let id = ex["id"] as? String, !id.isEmpty else { continue }
                        let name = ex["name"] as? String ?? Parse.formatLimitName(id: id, name: nil)
                        let pair = parsePair(ex)
                        if pair.hasData {
                            groups.extras.append(ExtraQuotaBucket(id: id, name: name, pair: pair))
                        }
                    }
                }
                if let c = g["credits"] as? [String: Any] {
                    groups.credits = CreditsInfo(
                        hasCredits: c["has_credits"] as? Bool ?? false,
                        unlimited: c["unlimited"] as? Bool ?? false,
                        balance: c["balance"] as? String
                    )
                }
                if let rc = g["reset_credits_available"] as? Int {
                    groups.resetCreditsAvailable = max(0, rc)
                }
            }

            results.append(AccountQuotaSnapshot(
                email: email,
                accountId: (accountId?.isEmpty == false) ? accountId : nil,
                planTier: planTier,
                workspaceName: workspaceName,
                groups: groups,
                source: source,
                at: updatedAt,
                surface: surface
            ))
        }
        return results
    }

    private static func parsePair(_ dict: [String: Any]?) -> QuotaPair {
        guard let dict = dict else { return QuotaPair() }
        return QuotaPair(
            fiveHour: parseLimit(dict["five_hour"] as? [String: Any]),
            weekly: parseLimit(dict["weekly"] as? [String: Any])
        )
    }

    private static func parseLimit(_ dict: [String: Any]?) -> Limit? {
        guard let dict = dict else { return nil }
        guard let pct = Parse.pct(dict["used_pct"]) else { return nil }
        return Limit(
            usedPct: pct,
            resetsAt: Parse.date(dict["resets_at"]),
            updatedAt: Parse.date(dict["updated_at"]),
            windowDurationMins: dict["window_mins"] as? Int
        )
    }

    /// Persists an AccountState snapshot atomically (0600 in 0700 dir) so logged-out
    /// accounts keep their last known usage and reset countdown across restarts.
    static func writeAccountSnapshot(_ account: AccountState, toDir dir: URL = K.accountsDir) {
        guard !account.email.isEmpty, account.groups.hasData else { return }

        func encodeLimit(_ l: Limit?) -> [String: Any]? {
            guard let l = l else { return nil }
            var d: [String: Any] = ["used_pct": (l.usedPct * 100).rounded() / 100]
            if let r = l.resetsAt {
                d["resets_at"] = ISO8601DateFormatter().string(from: r)
            }
            if let u = l.updatedAt {
                d["updated_at"] = Int(u.timeIntervalSince1970)
            }
            if let mins = l.windowDurationMins {
                d["window_mins"] = mins
            }
            return d
        }

        func encodePair(_ p: QuotaPair) -> [String: Any] {
            var d: [String: Any] = [:]
            if let fh = encodeLimit(p.fiveHour) { d["five_hour"] = fh }
            if let wk = encodeLimit(p.weekly) { d["weekly"] = wk }
            return d
        }

        var groupsObj: [String: Any] = [
            "codex": encodePair(account.groups.codex),
            "reset_credits_available": account.groups.resetCreditsAvailable,
        ]
        if !account.groups.extras.isEmpty {
            groupsObj["extras"] = account.groups.extras.map { ex -> [String: Any] in
                var item = encodePair(ex.pair)
                item["id"] = ex.id
                item["name"] = ex.name
                return item
            }
        }
        if let c = account.groups.credits {
            var cObj: [String: Any] = [
                "has_credits": c.hasCredits,
                "unlimited": c.unlimited,
            ]
            if let bal = c.balance { cObj["balance"] = bal }
            groupsObj["credits"] = cObj
        }

        var payload: [String: Any] = [
            "email": account.email,
            "plan_tier": account.planTier,
            "workspace_name": account.workspaceName,
            "source": account.source.rawValue,
            "updated_at": Int((account.at ?? Date()).timeIntervalSince1970),
            "groups": groupsObj,
        ]
        if let aid = account.accountId, !aid.isEmpty {
            payload["account_id"] = aid
        }

        let target = dir.appendingPathComponent(K.accountFileName(for: account.email))
        atomicWriteJSON(payload, to: target)
    }

    static func atomicWriteJSON(_ obj: Any, to target: URL) {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            if dir.path.hasPrefix(K.stateDir.path) {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: K.stateDir.path)
            }
        } catch {
            return
        }

        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
            return
        }

        let tmp = target.appendingPathExtension("tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        let written: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        close(fd)
        if written {
            if rename(tmp.path, target.path) != 0 {
                unlink(tmp.path)
            }
        } else {
            unlink(tmp.path)
        }
    }

    static func readSessions(from dir: URL = K.sessionsDir) -> [Session] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        let now = Date()
        var out: [Session] = []

        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = obj["session_id"] as? String, !sid.isEmpty else {
                continue
            }

            let updatedAt = Parse.date(obj["updated_at"]) ?? .distantPast
            let seenAt = Parse.date(obj["seen_at"]) ?? .distantPast
            let freshest = max(updatedAt, seenAt)
            let age = now.timeIntervalSince(freshest)
            if age > K.staleAfter { continue }

            let rawState = SessionState(rawValue: obj["state"] as? String ?? "idle") ?? .idle
            let rawLabel = obj["label"] as? String ?? ""
            let stateAge = now.timeIntervalSince(updatedAt)
            let state: SessionState
            let label: String
            if rawState == .done && stateAge > K.doneExpireAfter {
                state = .idle
                label = ""
            } else if (rawState == .waiting || rawState == .working) && age > K.activeExpireAfter {
                state = .idle
                label = ""
            } else {
                state = rawState
                label = rawLabel
            }

            let cwd = obj["cwd"] as? String ?? ""
            let project: String
            if let p = obj["project"] as? String, !p.isEmpty {
                project = p
            } else {
                project = URL(fileURLWithPath: cwd).lastPathComponent
            }
            let surface = Surface(rawValue: obj["surface"] as? String ?? "cli") ?? .cli
            let account = (obj["account"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            out.append(Session(
                id: sid,
                project: project,
                state: state,
                label: label,
                model: obj["model"] as? String ?? "",
                contextPct: obj["context_pct"] as? Int,
                updatedAt: freshest,
                title: obj["title"] as? String,
                cwd: cwd,
                surface: surface,
                account: (account?.isEmpty == false) ? account : nil,
                transcriptPath: obj["transcript_path"] as? String
            ))
        }

        out.sort {
            if $0.state.priority != $1.state.priority {
                return $0.state.priority < $1.state.priority
            }
            return $0.updatedAt > $1.updatedAt
        }
        return out
    }

    struct SessionAccountEntry {
        let email: String?
        let surface: Surface
        let cwd: String?
    }

    static func readSessionAccountMap(from file: URL = K.sessionAccountsFile) -> [String: SessionAccountEntry] {
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var map: [String: SessionAccountEntry] = [:]
        for (cid, raw) in root {
            guard let d = raw as? [String: Any] else { continue }
            let email = (d["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let surface = Surface(rawValue: d["surface"] as? String ?? "cli") ?? .cli
            let cwd = d["cwd"] as? String
            map[cid] = SessionAccountEntry(
                email: (email?.isEmpty == false) ? email : nil,
                surface: surface,
                cwd: (cwd?.isEmpty == false) ? cwd : nil
            )
        }
        return map
    }
}
