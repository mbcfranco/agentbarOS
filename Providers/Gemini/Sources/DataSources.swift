// DataSources.swift
//
// Read-only providers for Antigravity CLI, Antigravity IDE/App state.vscdb,
// and local state files under ~/.gemini/gemini-bar/.
//
// Security invariant: NEVER reads Keychain, oauth_creds.json, or any token key.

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

        // Register terminationHandler BEFORE proc.run() so ultra-fast exits never race the semaphore.
        let waitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in waitSem.signal() }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            return nil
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
                // Escalate to SIGKILL so hung children never trigger an Obj-C exception on terminationStatus.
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

// MARK: - Antigravity CLI (`agy usage --json` + `agy login --status`)

enum AgyCLIProvider {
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
            "\(home)/.gemini/antigravity-cli/bin/agy",
            "\(home)/.gemini/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                // Skip relative or empty PATH entries (e.g. ".") to prevent binary hijacking.
                guard dir.hasPrefix("/") else { continue }
                let full = "\(dir)/agy"
                if fm.isExecutableFile(atPath: full) { return full }
            }
        }
        return nil
    }

    private static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = K.home.path
        let extra = "\(home)/.gemini/antigravity-cli/bin:\(home)/.gemini/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        if let cur = env["PATH"], !cur.isEmpty {
            env["PATH"] = "\(extra):\(cur)"
        } else {
            env["PATH"] = extra
        }
        return env
    }

    /// Runs `agy login --status` and parses the signed-in Google email.
    static func currentSignedInEmail(binary: String) -> String? {
        guard let out = Subprocess.run(
            executable: binary,
            arguments: ["login", "--status"],
            timeout: 8,
            environment: childEnvironment()
        ), !out.timedOut, out.exitCode == 0 else {
            return nil
        }
        let text = String(data: out.stdout, encoding: .utf8) ?? ""
        return extractFirstEmail(in: text)
    }

    /// Runs `agy usage --json` (official CLI subcommand) and converts remaining fractions to used %.
    static func fetchUsage() -> FetchResult {
        guard let binary = findBinary() else {
            return .binaryNotFound
        }

        let email = currentSignedInEmail(binary: binary) ?? DiskStateReader.readActiveGoogleAccountEmail()
        guard let email = email, !email.isEmpty else {
            return .signedOut
        }

        guard let out = Subprocess.run(
            executable: binary,
            arguments: ["usage", "--json"],
            timeout: K.cliTimeout,
            environment: childEnvironment()
        ) else {
            return .failed("could not launch agy")
        }

        if out.timedOut {
            return .failed("timeout")
        }

        guard out.exitCode == 0 else {
            let errText = (String(data: out.stderr, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if errText.lowercased().contains("not signed in") {
                return .signedOut
            }
            return .failed(errText.isEmpty ? "exit \(out.exitCode)" : String(errText.prefix(80)))
        }

        // agy may occasionally emit log lines before JSON; locate the JSON object cleanly.
        guard let jsonData = extractJSONObject(from: out.stdout),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let data = command["data"] as? [String: Any],
              let rawGroups = data["groups"] as? [[String: Any]] else {
            return .failed("unexpected JSON")
        }

        let now = Date()
        var groups = QuotaGroups()

        for g in rawGroups {
            let buckets = g["buckets"] as? [[String: Any]] ?? []
            for b in buckets {
                let id = (b["id"] as? String ?? "").lowercased()
                guard let usedPct = Parse.usedPctFromRemaining(b["remaining_fraction"]) else {
                    continue
                }
                let limit = Limit(
                    usedPct: usedPct,
                    resetsAt: Parse.date(b["reset_time"]),
                    updatedAt: now
                )
                switch id {
                case "gemini-5h":
                    groups.gemini.fiveHour = limit
                case "gemini-weekly":
                    groups.gemini.weekly = limit
                case "3p-5h":
                    groups.thirdParty.fiveHour = limit
                case "3p-weekly":
                    groups.thirdParty.weekly = limit
                default:
                    let gName = (g["name"] as? String ?? "").lowercased()
                    let window = (b["window"] as? String ?? "").lowercased()
                    if gName.contains("gemini") {
                        if window == "5h" { groups.gemini.fiveHour = limit }
                        else if window == "weekly" { groups.gemini.weekly = limit }
                    } else if gName.contains("claude") || gName.contains("gpt") || gName.contains("3p") {
                        if window == "5h" { groups.thirdParty.fiveHour = limit }
                        else if window == "weekly" { groups.thirdParty.weekly = limit }
                    }
                }
            }
        }

        let snap = AccountQuotaSnapshot(
            email: email.lowercased(),
            planTier: "",
            groups: groups,
            source: .agyCLI,
            at: now,
            surface: .cli
        )
        return .ok(snap)
    }

    private static func extractJSONObject(from data: Data) -> Data? {
        if let first = data.firstIndex(of: UInt8(ascii: "{")),
           let last = data.lastIndex(of: UInt8(ascii: "}")),
           first < last {
            return data.subdata(in: first..<(last + 1))
        }
        return nil
    }

    private static let emailRegex = try? NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"
    )

    static func extractFirstEmail(in text: String) -> String? {
        guard let regex = emailRegex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange]).lowercased()
    }
}

// MARK: - Antigravity IDE / App passive state.vscdb reader (read-only, no tokens)

enum IDEStateReader {
    /// Reads ONLY `antigravityUnifiedStateSync.userStatus` from state.vscdb in
    /// immutable read-only mode so it never locks the running IDE/App or touches tokens.
    static func readSnapshot(dbURL: URL, surface: Surface) -> AccountQuotaSnapshot? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbURL.path) else { return nil }

        let mtime = (try? fm.attributesOfItem(atPath: dbURL.path)[.modificationDate] as? Date) ?? Date()

        var db: OpaquePointer?
        let uri = K.sqliteReadOnlyURI(for: dbURL)
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            if let db = db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }

        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = 'antigravityUnifiedStateSync.userStatus' LIMIT 1"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let statement = stmt else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let cStr = sqlite3_column_text(statement, 0) else {
            return nil
        }
        let rawBase64 = String(cString: cStr)
        guard let outer = Data(base64Encoded: rawBase64) else { return nil }

        // userStatus wraps a nested base64 protobuf payload inside the sentinel envelope.
        let inner = extractInnerProtobuf(from: outer) ?? outer
        guard let text = String(data: inner, encoding: .isoLatin1),
              let email = AgyCLIProvider.extractFirstEmail(in: text) else {
            return nil
        }

        let plan = extractPlanTier(in: text)
        let source: DataSource = (surface == .ide) ? .ideState : .appState
        return AccountQuotaSnapshot(
            email: email,
            planTier: plan,
            groups: QuotaGroups(),
            source: source,
            at: mtime,
            surface: surface
        )
    }

    private static let base64ChunkRegex = try? NSRegularExpression(pattern: "[A-Za-z0-9+/=]{80,}")

    private static func extractInnerProtobuf(from outer: Data) -> Data? {
        guard let latin = String(data: outer, encoding: .isoLatin1),
              let regex = base64ChunkRegex else {
            return nil
        }
        let range = NSRange(latin.startIndex..., in: latin)
        let matches = regex.matches(in: latin, range: range)
        for m in matches {
            if let r = Range(m.range, in: latin),
               let decoded = Data(base64Encoded: String(latin[r])) {
                return decoded
            }
        }
        return nil
    }

    private static func extractPlanTier(in text: String) -> String {
        // Match the first user-tier label like "Google AI Pro" or "Google AI Ultra"
        // appearing near the user tier record (ignoring upsell banners when possible).
        if let range = text.range(of: "g1-pro-tier") {
            let _ = range
            return "Google AI Pro"
        }
        if text.contains("g1-ultra-tier") {
            return "Google AI Ultra"
        }
        if text.contains("Google AI Ultra") && !text.contains("Upgrade to AI Ultra") {
            return "Google AI Ultra"
        }
        if text.contains("Google AI Pro") {
            return "Google AI Pro"
        }
        return ""
    }
}

// MARK: - Local disk state (~/.gemini/gemini-bar/ and ~/.gemini/google_accounts.json)

enum DiskStateReader {
    static func readGoogleAccounts(from file: URL = K.googleAccountsFile) -> (active: String?, all: [String]) {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, [])
        }
        var seen = Set<String>()
        var list: [String] = []
        var activeEmail: String?

        if let active = (obj["active"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !active.isEmpty {
            activeEmail = active
            seen.insert(active)
            list.append(active)
        }
        if let old = obj["old"] as? [String] {
            for raw in old {
                let e = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !e.isEmpty && seen.insert(e).inserted {
                    list.append(e)
                }
            }
        }
        return (activeEmail, list)
    }

    static func readActiveGoogleAccountEmail() -> String? {
        readGoogleAccounts().active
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

            let planTier = obj["plan_tier"] as? String ?? ""
            let sourceStr = obj["source"] as? String ?? "savedSnapshot"
            let source: DataSource
            switch sourceStr {
            case "agyCLI":     source = .agyCLI
            case "statusline": source = .statusline
            case "ideState":   source = .ideState
            case "appState":   source = .appState
            default:           source = .savedSnapshot
            }
            let updatedAt = Parse.date(obj["updated_at"])
            let surface = (obj["surface"] as? String).flatMap(Surface.init(rawValue:))

            var groups = QuotaGroups()
            if let g = obj["groups"] as? [String: Any] {
                groups.gemini = parsePair(g["gemini"] as? [String: Any])
                groups.thirdParty = parsePair(g["third_party"] as? [String: Any])
            }

            results.append(AccountQuotaSnapshot(
                email: email,
                planTier: planTier,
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
        let usedPct: Double?
        if let p = Parse.pct(dict["used_pct"]) {
            usedPct = p
        } else {
            usedPct = Parse.usedPctFromRemaining(dict["remaining_fraction"])
        }
        guard let pct = usedPct else { return nil }
        return Limit(
            usedPct: pct,
            resetsAt: Parse.date(dict["resets_at"]),
            updatedAt: Parse.date(dict["updated_at"])
        )
    }

    /// Persists an AccountState snapshot atomically (0600 in 0700 dir) so logged-out
    /// accounts keep their last known usage and reset countdown across restarts.
    static func writeAccountSnapshot(_ account: AccountState) {
        guard !account.email.isEmpty, account.groups.hasData else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: K.accountsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: K.stateDir.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: K.accountsDir.path)
        } catch {
            return
        }

        func encodeLimit(_ l: Limit?) -> [String: Any]? {
            guard let l = l else { return nil }
            var d: [String: Any] = ["used_pct": (l.usedPct * 100).rounded() / 100]
            if let r = l.resetsAt {
                d["resets_at"] = ISO8601DateFormatter().string(from: r)
            }
            if let u = l.updatedAt {
                d["updated_at"] = Int(u.timeIntervalSince1970)
            }
            return d
        }

        func encodePair(_ p: QuotaPair) -> [String: Any] {
            var d: [String: Any] = [:]
            if let fh = encodeLimit(p.fiveHour) { d["five_hour"] = fh }
            if let wk = encodeLimit(p.weekly) { d["weekly"] = wk }
            return d
        }

        let payload: [String: Any] = [
            "email": account.email,
            "plan_tier": account.planTier,
            "source": account.source.rawValue,
            "updated_at": Int((account.at ?? Date()).timeIntervalSince1970),
            "groups": [
                "gemini": encodePair(account.groups.gemini),
                "third_party": encodePair(account.groups.thirdParty),
            ],
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }

        let target = K.accountsDir.appendingPathComponent(K.accountFileName(for: account.email))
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
            // `done` expires by `updated_at` (when the state last changed): statusline.py
            // bumps `seen_at` on every render (~3s) while the CLI TUI stays open, so using
            // `freshest` would keep a finished turn green indefinitely.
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
        let sessionCostUSD: Double?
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
            let cost = d["session_cost_usd"] as? Double
            map[cid] = SessionAccountEntry(
                email: (email?.isEmpty == false) ? email : nil,
                surface: surface,
                cwd: (cwd?.isEmpty == false) ? cwd : nil,
                sessionCostUSD: cost
            )
        }
        return map
    }
}
