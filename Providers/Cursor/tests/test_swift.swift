// test_swift.swift
//
// Zero-dependency Swift unit tests for the session parsing and state logic,
// plus a Python -> Swift contract check (hook.py writes, SessionReader reads).
// Compiled with Sources/ by tests/run_swift_tests.sh.

import AppKit
import Foundation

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

private func testUsageReport() throws {
    let csv = [
        "Date,User,Cloud Agent ID,Kind,Model,Total Tokens,Cost",
        #"2026-03-16T22:59:59.000Z,"User, One",agent-123,Included,composer-2,"1,250",Included"#,
        #"2026-03-16T23:01:00Z,"User ""Two""",agent-456,On-Demand,composer-2,250,$0.0035"#,
        #"2026-03-17T00:31:00Z,"User"# + "\n" + #"Name",agent-789,Included,example-model,120,-"#,
        "2026-03-16T22:25:00Z,,agent-zero,On-Demand,example-model,50,$0.00",
        "2026-03-05T08:25:00Z,,agent-older,On-Demand,old-model,400,$1.00",
        "2026-03-17T12:00:00Z,,agent-invalid,Included,composer-2,\"1,2\",-",
    ].joined(separator: "\r\n")
    let timeZone = TimeZone(identifier: "Europe/Paris")!
    let now = Parse.date("2026-03-17T14:00:00Z")!
    let imported = try UsageFile.parse(Data(("\u{feff}" + csv).utf8), now: now, timeZone: timeZone)
    let today = imported.report(for: .today, now: now)
    let week = imported.report(for: .week, now: now)
    let month = imported.report(for: .month, now: now)

    check(imported.skippedRows == 1, "invalid row is counted and skipped")
    check(imported.today(now: now) == today.total, "menu bar and report agree")
    check(today.total.tokens == 370, "today follows the local date boundary")
    check(today.total.events == 2, "multiline quoted field parses as one row")
    check(today.total.reportedCost == Decimal(string: "0.0035"), "reported sub-cent charge is preserved")
    check(today.total.costEntries == 1, "missing prices stay missing")
    check(week.total.tokens == 1670 && month.total.tokens == 2070, "relative periods include the right days")
    check(week.daily.count == 7 && week.daily[0].total.tokens == 0, "chart fills days without entries")
    check(week.models.map(\.name) == ["composer-2", "example-model"], "model breakdown is ranked by tokens")
    check(week.models.last?.total.reportedCost == 0, "numeric zero remains a reported price")
    check(UsageBarMode.icon.text(for: today.total).isEmpty, "icon-only mode suppresses totals")
    check(UsageBarMode.cost.text(for: today.total).hasSuffix(" tok"), "partial cost falls back to tokens in the bar")
    check(UsageBarMode.cost.text(for: UsageTotal()).isEmpty, "no current rows means no numeric badge")

    let noCosts = "Total Tokens,Date,Model\n42,2026-03-17T08:25:00Z,example-model"
    let unpriced = try UsageFile.parse(Data(noCosts.utf8), now: now, timeZone: timeZone)
    check(unpriced.today(now: now).tokens == 42, "supports reordered columns without cost")
    check(unpriced.today(now: now).reportedCost == nil, "missing cost column stays unpriced")
}

private func testUsageReplacement() throws {
    let root = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("export.csv")
    let destination = root.appendingPathComponent("usage/report.json")
    let header = "Date,User,Model,Total Tokens,Cost\n"
    let isoDate = "2026-03-17T12:00:00Z"
    let date = Parse.date(isoDate)!
    func write(_ csv: String) throws { try Data(csv.utf8).write(to: source) }

    try write(header + "\(isoDate),user@example.com,example-model,100,$0.25")
    let initial = try UsageFile.replace(with: source, at: destination)
    let saved = try String(contentsOf: destination, encoding: .utf8)
    check(!saved.contains("user@example.com"), "report cache discards user identifiers")
    check(initial.today(now: date).tokens == 100, "initial export imports")

    for badCSV in ["Other,Columns\n1,2", header + "\"unclosed", header + "bad date,,example-model,10,-"] {
        try write(badCSV)
        do {
            _ = try UsageFile.replace(with: source, at: destination)
            check(false, "invalid replacement is rejected")
        } catch is UsageImportError {
            check(UsageFile.read(from: destination)?.today(now: date).tokens == 100,
                  "invalid replacement keeps the last good report")
        }
    }

    try write(header + "\(isoDate),,example-model,250,$0.75")
    _ = try UsageFile.replace(with: source, at: destination)
    let restored = UsageFile.read(from: destination)
    check(restored?.today(now: date).tokens == 250, "reload reads only the new report")
    check(restored?.today(now: date).reportedCost == Decimal(string: "0.75"), "reported costs survive a reload")
}

private func testGrokBuildModelScope() throws {
    let csv = """
    Date,Model,Total Tokens,Cost
    2026-03-17T10:00:00Z,grok-4.7,100,$0.02
    2026-03-17T11:00:00Z,xai/grok-4-7-fast,200,$0.04
    2026-03-17T12:00:00Z,Composer 2.5 (Fast),400,$0.08
    2026-03-17T13:00:00Z,cursor-composer-2-5,800,$0.16
    2026-03-17T14:00:00Z,grok-4.6,1600,$0.32
    2026-03-17T15:00:00Z,grok-4.70,3200,$0.64
    2026-03-17T16:00:00Z,claude-sonnet,6400,$1.28
    2026-03-16T16:00:00Z,grok-4.7,50,$0.01
    """
    let now = Parse.date("2026-03-17T18:00:00Z")!
    let imported = try UsageFile.parse(Data(csv.utf8), now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
    let focused = imported.report(for: .week, scope: .featured, now: now)
    let all = imported.report(for: .week, scope: .all, now: now)

    check(focused.models.map(\.name) == ["Composer 2.5", "Grok 4.7"], "focused scope groups model variants")
    check(focused.total.tokens == 1550, "focused total excludes older Grok and third-party models")
    check(focused.total.reportedCost == Decimal(string: "0.31"), "reported cost respects the scope")
    check(focused.daily.last?.total.tokens == 1500, "daily chart respects the scope")
    check(all.models.count == 7 && all.total.tokens == 12750, "all models preserves raw model variants")
    check(imported.today(scope: .featured, now: now).tokens == 1500, "today's focused badge agrees with the chart")
}

private func testGrokBuildProjectHistory() throws {
    let csv = """
    Date,Model,Total Tokens,Cost,Repository
    2026-03-17T10:00:00Z,grok-4.7,100,$0.02,owner/example
    2026-03-17T12:00:00Z,composer-2.5,200,$0.04,owner/another
    2026-03-17T14:00:00Z,third-party,400,$0.08,owner/example
    2026-03-17T16:00:00Z,grok-4.7,800,$0.16,-
    """
    let now = Parse.date("2026-03-17T18:00:00Z")!
    let imported = try UsageFile.parse(Data(csv.utf8), now: now, timeZone: TimeZone(secondsFromGMT: 0)!)
    let focused = imported.report(for: .today, scope: .featured, now: now)
    let all = imported.report(for: .today, scope: .all, now: now)
    check(focused.projects.map(\.name) == ["another", "example"], "ranks the selected models by project")
    check(focused.projects.map { $0.total.tokens } == [200, 100], "only explicitly attributed usage is grouped")
    check(focused.total.tokens == 1100, "unattributed usage still appears in the total")
    check(all.projects.first?.total.tokens == 500, "all models includes third-party project usage")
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
    check(UsageBarMode.quota.text(for: UsageTotal(), quota: quota) == quota?.formattedPercent,
          "quota is visible without an imported report")
    check(UsageBarMode.quota.text(for: UsageTotal()).isEmpty, "no reading produces no percent badge")
    check(Store.resolveBarTint(sessionState: .idle, quotaPercent: 100) == .systemRed,
          "critical quota is red")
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
            runTest("cursor_usage_report") { try testUsageReport() }
            runTest("cursor_usage_replacement") { try testUsageReplacement() }
            runTest("grok_build_model_scope") { try testGrokBuildModelScope() }
            runTest("grok_build_project_history") { try testGrokBuildProjectHistory() }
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
