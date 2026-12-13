// test_swift.swift
//
// Zero-dependency Swift unit tests for the session parsing and state logic,
// plus a Python -> Swift contract check (hook.py writes, SessionReader reads).
// Compiled with Sources/ by tests/run_swift_tests.sh.

import AppKit
import Foundation
import SQLite3

private var failures: [String] = []
private var passedCount = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String,
                   file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passedCount += 1
    } else {
        let msg = "FAIL (\(file):\(line)): \(message)"
        failures.append(msg)
        fputs(msg + "\n", stderr)
    }
}

private func runTest(_ name: String, _ body: () throws -> Void) {
    let before = failures.count
    do {
        try body()
    } catch {
        failures.append("FAIL (\(name)): unexpected error \(error)")
        fputs("FAIL (\(name)): unexpected error \(error)\n", stderr)
    }
    if failures.count == before { print("  ok  \(name)") }
}

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("cursor-swift-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func json(_ obj: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: obj)
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func file(_ state: String, age: TimeInterval, id: String = "conv-1",
                  extra: [String: Any] = [:]) -> [String: Any] {
    var obj: [String: Any] = [
        "session_id": id,
        "cwd": "/tmp/example-project",
        "project": "example-project",
        "state": state,
        "label": "thinking",
        "last_event": "beforeSubmitPrompt",
        "updated_at": Int(now.timeIntervalSince1970 - age),
    ]
    for (k, v) in extra { obj[k] = v }
    return obj
}

// MARK: - Parsing

private func testParseBasics() {
    let s = SessionReader.parse(json(file("working", age: 5, extra: ["model": "example-model"])), now: now)
    check(s != nil, "valid file parses")
    check(s?.id == "conv-1", "id")
    check(s?.state == .working, "state")
    check(s?.label == "thinking", "label")
    check(s?.project == "example-project", "project")
    check(s?.cwd == "/tmp/example-project", "cwd")
    check(s?.model == "example-model", "model")
    check(s?.lastEvent == "beforeSubmitPrompt", "last event")
    check(s?.headline == "example-project", "headline falls back to project")
    check(s?.updatedAt == now.addingTimeInterval(-5), "updated_at epoch seconds")

    var noProject = file("idle", age: 1)
    noProject["project"] = ""
    check(SessionReader.parse(json(noProject), now: now)?.project == "example-project",
          "project derived from cwd")

    let titled = SessionReader.parse(json(file("done", age: 1, extra: ["title": "Fix login"])), now: now)
    check(titled?.headline == "Fix login", "title wins in headline")

    var bare = file("idle", age: 1)
    bare["project"] = ""
    bare["cwd"] = ""
    check(SessionReader.parse(json(bare), now: now)?.headline == "Cursor chat", "generic headline")
}

private func testParseRejectsMalformed() {
    check(SessionReader.parse(Data("not json".utf8), now: now) == nil, "garbage")
    check(SessionReader.parse(Data("[1,2]".utf8), now: now) == nil, "array root")
    var noId = file("working", age: 1)
    noId["session_id"] = ""
    check(SessionReader.parse(json(noId), now: now) == nil, "empty id")
    var noDate = file("working", age: 1)
    noDate.removeValue(forKey: "updated_at")
    check(SessionReader.parse(json(noDate), now: now) == nil, "missing updated_at")
    let weird = SessionReader.parse(json(file("exploding", age: 1)), now: now)
    check(weird?.state == .idle, "unknown state reads as idle")
    var wrongTypes = file("working", age: 1)
    wrongTypes["label"] = 42
    wrongTypes["model"] = ["x"]
    let wt = SessionReader.parse(json(wrongTypes), now: now)
    check(wt?.label == "" && wt?.model == "", "wrong field types are ignored")
}

private func testDateFormats() {
    check(Parse.date(1_800_000_000) == now, "int seconds")
    check(Parse.date(1_800_000_000_000.0) == now, "milliseconds")
    check(Parse.date("1800000000") == now, "numeric string")
    check(Parse.date("2027-01-15T08:00:00Z") != nil, "ISO-8601")
    check(Parse.date("2027-01-15T08:00:00.123Z") != nil, "ISO-8601 fractional")
    check(Parse.date(-5) == nil, "negative rejected")
    check(Parse.date("soon") == nil, "text rejected")
}

// MARK: - Expiry rules

private func testExpiry() {
    func state(_ raw: String, _ age: TimeInterval) -> SessionState? {
        SessionReader.parse(json(file(raw, age: age)), now: now)?.state
    }
    check(state("done", K.doneExpireAfter - 1) == .done, "fresh done stays done")
    check(state("done", K.doneExpireAfter + 1) == .idle, "old done turns idle")
    check(state("working", K.activeExpireAfter - 1) == .working, "fresh working stays")
    check(state("working", K.activeExpireAfter + 1) == .idle, "silent working turns idle")
    check(state("waiting", K.activeExpireAfter + 1) == .idle, "silent waiting turns idle")
    check(state("idle", K.staleAfter - 1) == .idle, "idle shown until stale")
    check(state("idle", K.staleAfter + 1) == nil, "stale hidden")
    let expired = SessionReader.parse(json(file("done", age: K.doneExpireAfter + 1)), now: now)
    check(expired?.label == "", "expired label cleared")
}

// MARK: - Directory reading, ordering, pruning

private func testReadSortAndPrune() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    func write(_ name: String, _ obj: [String: Any]) throws {
        try json(obj).write(to: dir.appendingPathComponent(name))
    }
    try write("a.json", file("done", age: 10, id: "a"))
    try write("b.json", file("working", age: 100, id: "b"))
    try write("c.json", file("waiting", age: 200, id: "c"))
    try write("d.json", file("working", age: 5, id: "d"))
    try write("e.json", file("idle", age: K.staleAfter + 10, id: "e"))
    try Data("{broken".utf8).write(to: dir.appendingPathComponent("f.json"))
    try Data("ignored".utf8).write(to: dir.appendingPathComponent("notes.txt"))

    let list = SessionReader.read(from: dir, now: now)
    check(list.map(\.id) == ["c", "d", "b", "a"], "waiting, then working newest first, then done: \(list.map(\.id))")
    check(Store.headline(of: list) == .waiting, "headline is the most urgent state")
    check(Store.headline(of: []) == .idle, "no sessions -> idle")

    // Prune deletes only old regular files.
    let old = dir.appendingPathComponent("a.json")
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-K.deleteAfter - 60)], ofItemAtPath: old.path)
    let removed = SessionReader.prune(dir: dir)
    check(removed == 1, "one old file pruned, got \(removed)")
    check(!FileManager.default.fileExists(atPath: old.path), "old file gone")
    check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("b.json").path), "fresh file kept")
    check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path), "non-json kept")
    check(SessionReader.read(from: dir.appendingPathComponent("missing"), now: now).isEmpty, "missing dir")
}

// MARK: - Bar tint and icon

private func testTintAndIcon() {
    check(Store.resolveBarTint(sessionState: .waiting) == .systemOrange, "waiting orange")
    check(Store.resolveBarTint(sessionState: .done) == .systemGreen, "done green")
    check(Store.resolveBarTint(sessionState: .working) == .labelColor, "working ink")
    check(Store.resolveBarTint(sessionState: .idle) == .labelColor, "idle ink")
    for state in [SessionState.waiting, .working, .done, .idle] {
        let img = MenuIcon.image(state: state, tint: .labelColor, phase: 1)
        check(img.size.height == 18 && img.size.width > 0, "icon size for \(state)")
    }
    check(relativeAge(now.addingTimeInterval(-30), now: now) == "now", "age now")
    check(relativeAge(now.addingTimeInterval(-300), now: now) == "5m ago", "age minutes")
    check(relativeAge(now.addingTimeInterval(-7200), now: now) == "2h ago", "age hours")
    check(relativeAge(now.addingTimeInterval(-172_800), now: now) == "2d ago", "age days")
}

private func testCursorGlyph() {
    let image = MenuIcon.image(state: .idle, tint: .white, phase: 0)
    let scale = 4
    guard let canvas = CGContext(data: nil, width: Int(image.size.width) * scale,
                                 height: Int(image.size.height) * scale, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return check(false, "can allocate icon preview")
    }

    canvas.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: false)
    image.draw(in: CGRect(origin: .zero, size: image.size))
    NSGraphicsContext.restoreGraphicsState()
    guard let raster = canvas.makeImage() else { return check(false, "can render Cursor glyph") }

    let bitmap = NSBitmapImageRep(cgImage: raster)
    func alpha(_ x: Double, _ y: Double) -> CGFloat {
        bitmap.colorAt(x: Int(x * Double(scale)), y: Int(y * Double(scale)))?.alphaComponent ?? -1
    }
    check(alpha(7, 4) > 0.9, "cube has a filled roof")
    check(alpha(3, 10) > 0.9, "cube has a filled left face")
    check(alpha(9, 7) < 0.1, "cube has an open center")
    check(alpha(12, 10.4) > 0.9, "official cube has a continuous right face")
    check(alpha(15.1, 14.2) < 0.1, "the area outside the cube is clear")
}

// MARK: - Python -> Swift contract

private func verifyContract(sessionsDir: String) {
    let list = SessionReader.read(from: URL(fileURLWithPath: sessionsDir))
    let byId = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    check(byId["contract-working"]?.state == .working, "contract: working session")
    check(byId["contract-working"]?.project == "demo-contract", "contract: project")
    check(byId["contract-working"]?.label == "thinking", "contract: label")
    check(byId["contract-done"]?.state == .done, "contract: done session")
    check(byId["contract-error"]?.state == .waiting, "contract: error -> waiting")
    check(list.first?.id == "contract-error", "contract: waiting sorts first")
}

private func testCursorModelFormatting() {
    check(CursorModel.featuredName(for: "grok-4.7") == "Grok 4.7", "grok-4.7 normalized")
    check(CursorModel.featuredName(for: "grok-4.7-high") == "Grok 4.7", "grok-4.7-high normalized")
    check(CursorModel.featuredName(for: "xai/grok-4-7-fast") == "Grok 4.7", "xai/grok-4-7-fast normalized")
    check(CursorModel.featuredName(for: "composer-2.5") == "Composer 2.5", "composer-2.5 normalized")
    check(CursorModel.featuredName(for: "cursor-composer-2-5") == "Composer 2.5", "cursor-composer-2-5 normalized")
    check(CursorModel.featuredName(for: "composer-2") == "Composer 2", "composer-2 normalized")
    check(CursorModel.featuredName(for: "composer") == "Composer", "composer normalized")
    check(CursorModel.featuredName(for: "grok-4.6") == nil, "older grok excluded from featured")
    check(CursorModel.featuredName(for: "claude-sonnet") == nil, "third-party excluded from featured")
    check(CursorModel.sessionDisplayName(for: "default") == nil, "default placeholder hidden on session row")
    check(CursorModel.sessionDisplayName(for: "  ") == nil, "blank placeholder hidden on session row")
    check(CursorModel.sessionDisplayName(for: "grok-4.7") == "Grok 4.7", "real model formatted on session row")
    check(CursorModel.reportDisplayName(for: "default") == "Auto", "unresolved default labeled Auto in report")
}

private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &err)
    if rc != SQLITE_OK {
        let msg = err.map { String(cString: $0) } ?? "sqlite error \(rc)"
        sqlite3_free(err)
        throw NSError(domain: "sqlite", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

private func testLocalSQLiteUsageAndEnrichment() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }

    let stateDB = root.appendingPathComponent("state.vscdb")
    let trackingDB = root.appendingPathComponent("ai-code-tracking.db")
    let wsDir = root.appendingPathComponent("workspaceStorage", isDirectory: true)
    let wsA = wsDir.appendingPathComponent("ws-alpha", isDirectory: true)
    try FileManager.default.createDirectory(at: wsA, withIntermediateDirectories: true)
    try Data(#"{"folder":"file:///tmp/workspace-alpha"}"#.utf8)
        .write(to: wsA.appendingPathComponent("workspace.json"))

    let timeZone = TimeZone(secondsFromGMT: 0)!
    let refNow = Parse.date("2026-03-17T18:00:00Z")!
    let todayMs = Int64(Parse.date("2026-03-17T12:00:00Z")!.timeIntervalSince1970 * 1000)
    let yesterdayMs = Int64(Parse.date("2026-03-16T12:00:00Z")!.timeIntervalSince1970 * 1000)
    let twoWeeksAgoMs = Int64(Parse.date("2026-03-03T12:00:00Z")!.timeIntervalSince1970 * 1000)

    // Create temporary state.vscdb
    var sdb: OpaquePointer?
    check(sqlite3_open(stateDB.path, &sdb) == SQLITE_OK, "open temp state.vscdb")
    defer { if let sdb { sqlite3_close(sdb) } }
    try execSQL(sdb!, """
        CREATE TABLE composerHeaders (
            composerId TEXT PRIMARY KEY,
            workspaceId TEXT,
            createdAt INTEGER,
            lastUpdatedAt INTEGER,
            recency INTEGER
        );
        CREATE TABLE cursorDiskKV (key TEXT UNIQUE, value BLOB);
    """)

    func insertComposer(id: String, wsId: String, ts: Int64, payload: [String: Any]) throws {
        let blob = String(data: json(payload), encoding: .utf8)!
            .replacingOccurrences(of: "'", with: "''")
        try execSQL(sdb!, "INSERT INTO composerHeaders VALUES ('\(id)', '\(wsId)', \(ts), \(ts), \(ts));")
        try execSQL(sdb!, "INSERT INTO cursorDiskKV VALUES ('composerData:\(id)', '\(blob)');")
    }

    try insertComposer(id: "c-grok", wsId: "ws-direct", ts: todayMs, payload: [
        "name": "Refactor parser",
        "modelConfig": ["modelName": "grok-4.7"],
        "promptTokenBreakdown": ["totalUsedTokens": 120_000],
        "contextUsagePercent": 46.8,
        "workspaceIdentifier": ["uri": ["fsPath": "/tmp/project-one"]],
    ])
    try insertComposer(id: "c-composer", wsId: "ws-alpha", ts: todayMs, payload: [
        "name": "Build sidebar",
        "modelConfig": ["modelName": "composer-2.5"],
        "contextTokensUsed": 80_000,
    ])
    try insertComposer(id: "c-default-resolved", wsId: "ws-alpha", ts: yesterdayMs, payload: [
        "name": "Fix bug",
        "modelConfig": ["modelName": "default"],
        "promptTokenBreakdown": ["totalUsedTokens": 50_000],
    ])
    try insertComposer(id: "c-other", wsId: "ws-alpha", ts: twoWeeksAgoMs, payload: [
        "name": "Audit",
        "modelConfig": ["modelName": "third-party-model"],
        "promptTokenBreakdown": ["totalUsedTokens": 40_000],
    ])

    // Create temporary ai-code-tracking.db resolving c-default-resolved -> grok-4.7
    var tdb: OpaquePointer?
    check(sqlite3_open(trackingDB.path, &tdb) == SQLITE_OK, "open temp tracking db")
    defer { if let tdb { sqlite3_close(tdb) } }
    try execSQL(tdb!, """
        CREATE TABLE ai_code_hashes (
            hash TEXT PRIMARY KEY,
            conversationId TEXT,
            model TEXT,
            createdAt INTEGER NOT NULL
        );
        INSERT INTO ai_code_hashes VALUES ('h1', 'c-default-resolved', 'grok-4.7', \(yesterdayMs));
        INSERT INTO ai_code_hashes VALUES ('h2', 'c-default-resolved', 'grok-4.7', \(yesterdayMs));
    """)

    let store = UsageStore(stateDB: stateDB, trackingDB: trackingDB, workspaceStorageDir: wsDir)
    store.scan(now: refNow, timeZone: timeZone)
    check(store.scanned, "usage store marks scanned")

    let todayFeatured = store.report(for: .today, scope: .featured, now: refNow, timeZone: timeZone)
    let weekFeatured = store.report(for: .week, scope: .featured, now: refNow, timeZone: timeZone)
    let monthAll = store.report(for: .month, scope: .all, now: refNow, timeZone: timeZone)

    check(todayFeatured.totalTokens == 200_000, "today sums Grok 4.7 + Composer 2.5")
    check(weekFeatured.totalTokens == 250_000, "7d includes default session resolved to Grok 4.7 via tracking db")
    check(weekFeatured.models.map(\.name) == ["Grok 4.7", "Composer 2.5"], "featured models ranked by tokens")
    check(weekFeatured.models.map(\.tokens) == [170_000, 80_000], "Grok 4.7 combines direct + resolved sessions")
    check(weekFeatured.projects.map(\.name) == ["workspace-alpha", "project-one"],
          "projects resolve from workspaceStorage and fsPath")
    check(monthAll.totalTokens == 290_000, "all-models 30d includes third-party model")
    check(UsageBarMode.tokens.text(for: todayFeatured.totalTokens) == "200.0k tok", "menu bar token text")
    check(UsageBarMode.icon.text(for: todayFeatured.totalTokens).isEmpty, "icon-only suppresses tokens")

    // Session enrichment replaces "default" model and populates title + contextPct
    let rawSession = Session(
        id: "c-grok", project: "project-one", cwd: "/tmp/project-one",
        state: .idle, label: "", model: "default", lastEvent: "sessionStart",
        updatedAt: refNow, title: nil
    )
    let enriched = Store.enrich(rawSession, with: store.sessionMeta(for: "c-grok"))
    check(enriched.model == "grok-4.7", "session enrichment resolves default to grok-4.7")
    check(enriched.title == "Refactor parser", "session enrichment fills title")
    check(enriched.contextPct == 47, "session enrichment fills context percentage")

    let fallbackSession = Session(
        id: "unknown-session", project: "p", cwd: "/tmp/p",
        state: .idle, label: "", model: "default", lastEvent: "sessionStart",
        updatedAt: refNow, title: nil
    )
    check(Store.enrich(fallbackSession, with: nil).model.isEmpty,
          "unresolved default placeholder is cleared")
}

private func testGrokQuota() {
    let response: [String: Any] = [
        "status": "ok",
        "plan": "Premium",
        "period": "weekly",
        "usedPercent": 100.0,
        "resetsAt": "2099-12-15T13:00:31Z",
        "partialFailure": NSNull(),
    ]
    let quota = GrokQuota.parse(json(response), now: now)
    check(quota?.title == "Weekly quota", "describes the CLI's actual quota period")
    check(quota?.usedPercent == 100, "accepts the quota from Grok Build 2.x")
    check(quota?.resetsAt == Parse.date("2099-12-15T13:00:31Z"), "reads the plan reset")
    check(quota?.plan == "Premium", "reads the active plan for display")
    check(UsageBarMode.quota.text(for: 0, quota: quota) == quota?.formattedPercent,
          "quota is visible without token usage")
    check(UsageBarMode.quota.text(for: 0).isEmpty, "no reading produces no percent badge")
    check(Store.resolveBarTint(sessionState: .idle, quotaPercent: 100) == .barCritical,
          "critical quota uses the shared bar red")
    let resetQuota = GrokQuota(period: "weekly", usedPercent: 100,
                               resetsAt: now.addingTimeInterval(3 * 86400 + 4 * 3600 + 120))
    check(UsageBarMode.reset.text(for: 0, quota: resetQuota, now: now) == "3d4h",
          "reset mode shows days and hours")
    check(UsageBarMode.quotaAndReset.text(for: 0, quota: resetQuota, now: now)
          == "\(resetQuota.formattedPercent) | 3d4h", "quota + reset joins both halves")
    let noReset = GrokQuota(period: "weekly", usedPercent: 40, resetsAt: nil)
    check(UsageBarMode.quotaAndReset.text(for: 0, quota: noReset) == noReset.formattedPercent,
          "no reset date leaves no dangling separator")
    check(UsageBarMode.reset.text(for: 0, quota: noReset).isEmpty, "no reset date, no timer")
    check(UsageBarMode.compactCountdown(seconds: 4 * 3600 + 53 * 60) == "4h53", "hours and minutes")
    check(UsageBarMode.compactCountdown(seconds: 12 * 60) == "12m", "minutes")
    check(UsageBarMode.compactCountdown(seconds: 30) == "<1m", "under a minute")
    check(UsageBarMode.reset.showsQuota && !UsageBarMode.tokens.showsQuota,
          "quota severity colors only the quota modes")
    check(Store.resolveBarTint(sessionState: .idle, quotaPercent: 60) == .systemOrange,
          "warning quota is orange")
    check(GrokQuota.parse(json(response), now: .distantFuture) == nil,
          "expired readings never appear as current")
    check(GrokQuota.parse(json(["status": "error", "usedPercent": 0]), now: now) == nil,
          "error is not displayed as zero usage")
}

private func testGrokCLI() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("grok")

    func write(_ script: String) throws {
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    try write("""
    case "$*" in
      "usage --json")
        echo '{"status":"ok","period":"weekly","usedPercent":26.11,"resetsAt":"2099-12-15T13:00:31Z"}'
        ;;
      "whoami --format json")
        echo '{"isAuthenticated":true,"userInfo":{"email":"builder@example.com","firstName":"Example"}}'
        ;;
      *) exit 2 ;;
    esac
    """)
    let quota = GrokQuotaClient.fetch(from: executable).reading
    check(quota?.usedPercent == 26.11,
          "spawns the CLI with the read-only JSON command")
    check(quota?.accountName == "builder", "uses the account name without displaying the full address")

    try write("""
    echo 'not signed in; run grok login' >&2
    exit 1
    """)
    check(GrokQuotaClient.fetch(from: executable) == .signInRequired, "sign-in failure classified")
    check(GrokQuotaClient.fetch(from: nil) == .cliMissing, "missing CLI classified")
}

@main
struct SwiftTestRunner {
    static func main() {
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "--verify-contract" {
            print("Running Python -> Swift contract verification...")
            runTest("python_swift_contract") { verifyContract(sessionsDir: args[2]) }
        } else {
            print("Running Swift unit tests...")
            runTest("parse_basics") { testParseBasics() }
            runTest("parse_rejects_malformed") { testParseRejectsMalformed() }
            runTest("date_formats") { testDateFormats() }
            runTest("expiry_rules") { testExpiry() }
            runTest("read_sort_and_prune") { try testReadSortAndPrune() }
            runTest("tint_and_icon") { testTintAndIcon() }
            runTest("cursor_glyph") { testCursorGlyph() }
            runTest("cursor_model_formatting") { testCursorModelFormatting() }
            runTest("local_sqlite_usage_and_enrichment") { try testLocalSQLiteUsageAndEnrichment() }
            runTest("grok_quota") { testGrokQuota() }
            runTest("grok_cli") { try testGrokCLI() }
        }
        if failures.isEmpty {
            print("OK: \(passedCount) Swift assertions passed.")
            exit(0)
        } else {
            fputs("FAILED: \(failures.count) assertion(s) failed.\n", stderr)
            exit(1)
        }
    }
}
