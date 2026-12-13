// test_swift.swift
//
// Zero-dependency Swift unit tests + Python<->Swift contract verifier.
// Compiled directly against Sources/ (excluding PanelView.swift's @main) via tests/run_swift_tests.sh.

import AppKit
import Foundation

private var failures: [String] = []
private var passedCount = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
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
    if failures.count == before {
        print("  ok  \(name)")
    }
}

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("gs-swift-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - 1. Constants & URI encoding

private func testConstantsAndSQLiteURI() {
    let special = URL(fileURLWithPath: "/tmp/user%20name/dir?a=1#frag/state.vscdb")
    let uri = K.sqliteReadOnlyURI(for: special)
    check(
        uri == "file:/tmp/user%2520name/dir%3Fa=1%23frag/state.vscdb?mode=ro&immutable=1",
        "unexpected SQLite URI: \(uri)"
    )

    // Must match hashlib.sha256(b"alice@example.com").hexdigest()[:16] + ".json"
    check(
        K.accountFileName(for: "  Alice@Example.COM \n") == "ff8d9819fc0e12bf.json",
        "accountFileName SHA-256 mismatch: \(K.accountFileName(for: "Alice@Example.COM"))"
    )
    check(K.defaultShortTag(for: "alice@example.com") == "alice", "short tag <= 8")
    check(K.defaultShortTag(for: "verylongname@example.com") == "verylon…", "short tag > 8")
}

// MARK: - 2. Parsing & Timestamp Merge Semantics

private func testParsingAndMergeSemantics() {
    // ISO-8601 with fractional seconds (6 & 9 digits) and plain Z
    let d1 = Parse.date("2026-12-13T18:00:00Z")
    let d2 = Parse.date("2026-12-13T18:00:00.123456Z")
    let d3 = Parse.date("2026-12-13T18:00:00.123456789+00:00")
    check(d1 != nil && d2 != nil && d3 != nil, "ISO-8601 fractional dates should parse")
    check(d1 == d2 && d2 == d3, "fractional stripping should normalize to same second")

    // Remaining fraction clamping & NaN guard
    check(Parse.usedPctFromRemaining(0.75) == 25.0, "0.75 remaining => 25% used")
    check(Parse.usedPctFromRemaining(-0.5) == 100.0, "negative remaining clamps to 100% used")
    check(Parse.usedPctFromRemaining(1.5) == 0.0, ">1 remaining clamps to 0% used")
    check(Parse.usedPctFromRemaining(Double.nan) == nil, "NaN remaining rejected")
    check(Parse.usedPctFromRemaining(Double.infinity) == nil, "Inf remaining rejected")

    // Rollover semantics
    let now = Date()
    let rolled = Limit(usedPct: 72, resetsAt: now.addingTimeInterval(-60), updatedAt: now)
    check(rolled.rolledOver, "past reset should mark rolledOver")
    check(rolled.effectiveUsedPct == 0, "rolledOver limit must report 0 effective usage")

    // Store.mergeLimit: fresher wins + future-only resetsAt inheritance
    let tOld = now.addingTimeInterval(-300)
    let tNew = now.addingTimeInterval(-10)
    let futureReset = now.addingTimeInterval(3600)
    let pastReset = now.addingTimeInterval(-120)

    let olderWithFutureReset = Limit(usedPct: 20, resetsAt: futureReset, updatedAt: tOld)
    let newerNoReset = Limit(usedPct: 45, resetsAt: nil, updatedAt: tNew)
    let merged1 = Store.mergeLimit(existing: olderWithFutureReset, incoming: newerNoReset, now: now)
    check(merged1?.usedPct == 45, "fresher limit value must win")
    check(merged1?.resetsAt == futureReset, "future resetsAt should be inherited")

    let olderWithExpiredReset = Limit(usedPct: 20, resetsAt: pastReset, updatedAt: tOld)
    let merged2 = Store.mergeLimit(existing: olderWithExpiredReset, incoming: newerNoReset, now: now)
    check(merged2?.usedPct == 45, "fresher limit value must win")
    check(merged2?.resetsAt == nil, "expired resetsAt must NEVER be inherited")

    // Older incoming must NOT overwrite fresher existing
    let merged3 = Store.mergeLimit(existing: newerNoReset, incoming: olderWithFutureReset, now: now)
    check(merged3?.usedPct == 45, "older incoming must not overwrite fresher existing")
    check(merged3?.resetsAt == futureReset, "fresher existing can still inherit future reset")
}

// MARK: - 3. Pricing Validation & Incremental CostScanner

private func testPricingAndIncrementalCostScanner() throws {
    let tmp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Custom pricing with prefix precedence and invalid entries that must be rejected
    let pricingURL = tmp.appendingPathComponent("pricing.json")
    let pricingJSON = """
    {
      "": { "input": 99.0, "output": 99.0 },
      "bad-negative": { "input": -1.0, "output": 5.0 },
      "gemini-4-neon": { "input": 1.0, "output": 2.0, "cache_read_multiplier": 0.1 },
      "gemini-4-neon-xhigh": { "input": 3.0, "output": 6.0, "cache_read_multiplier": 0.25 }
    }
    """
    try pricingJSON.write(to: pricingURL, atomically: true, encoding: .utf8)
    let custom = Pricing.loadCustomEntries(from: pricingURL)
    check(custom.count == 2, "only 2 valid pricing entries should load, got \(custom.count)")

    let rGeneral = Pricing.rate(for: "gemini-4-neon-high", custom: custom)
    let rSpecific = Pricing.rate(for: "gemini-4-neon-xhigh", custom: custom)
    let rUnknown = Pricing.rate(for: "unlisted-preview-model", custom: custom)
    check(rGeneral?.inputPerMillion == 1.0, "family prefix should match gemini-4-neon-high")
    check(rSpecific?.inputPerMillion == 3.0, "longer prefix should beat shorter prefix")
    check(rUnknown == nil, "unknown model must return nil rate (never guess)")

    // Incremental transcript scanning + incomplete trailing line + truncation recovery
    let brain = tmp.appendingPathComponent("brain")
    let logsDir = brain.appendingPathComponent("conv-1/.system_generated/logs")
    try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
    let transcript = logsDir.appendingPathComponent("transcript.jsonl")

    let sessAccountsURL = tmp.appendingPathComponent("session-accounts.json")
    let sessMap = """
    {"conv-1": {"email": "alice@example.com", "surface": "cli", "cwd": "/tmp/demo-app"}}
    """
    try sessMap.write(to: sessAccountsURL, atomically: true, encoding: .utf8)

    let isoNow = ISO8601DateFormatter().string(from: Date())
    let line1 = "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-3-pro\",\"input_tokens\":1000,\"cache_read_tokens\":0,\"output_tokens\":500,\"step_index\":1,\"created_at\":\"\(isoNow)\"}\n"
    let partialLine2 = "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-3-pro\",\"input_tokens\":2000,\"cache_read_tokens\":0,\"output_tokens\":1000,\"step_index\":2,\"created_at\":\"\(isoNow)\"" // no newline yet
    try (line1 + partialLine2).write(to: transcript, atomically: true, encoding: .utf8)

    let costStore = CostStore(
        brainRoots: [(brain, .cli)],
        customPricingURL: tmp.appendingPathComponent("missing-pricing.json"),
        sessionAccountsURL: sessAccountsURL,
        summaryDBs: []
    )
    costStore.scan()
    let rep1 = costStore.report(days: 7, accountFilter: nil, aliases: [:])
    check(rep1.total.tokens == 1500, "scan 1 should count only complete line1 (1500), got \(rep1.total.tokens)")
    check(rep1.byProject.first?.name == "demo-app", "project should resolve from session-accounts cwd")
    check(rep1.dailyDates.count == 7 && rep1.dailyTokens.count == 7, "dailyDates and dailyTokens must align to requested 7d window")

    // Complete line2 by appending newline + add negative token entry (clamped to 0)
    let fh = try FileHandle(forWritingTo: transcript)
    try fh.seekToEnd()
    let appendText = "}\n{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-3-pro\",\"input_tokens\":-500,\"cache_read_tokens\":0,\"output_tokens\":0,\"step_index\":3,\"created_at\":\"\(isoNow)\"}\n"
    fh.write(Data(appendText.utf8))
    try fh.close()

    costStore.scan()
    let rep2 = costStore.report(days: 7, accountFilter: nil, aliases: [:])
    check(rep2.total.tokens == 4500, "scan 2 should pick up completed line2 (4500 total), got \(rep2.total.tokens)")

    // Excluded account filter must omit alice@example.com
    let repExcluded = costStore.report(days: 7, accountFilter: nil, excludedAccounts: ["alice@example.com"], aliases: [:])
    check(repExcluded.total.tokens == 0, "excluded account must produce 0 tokens")

    // Unpriced-only model check in a separate store
    let brain2 = tmp.appendingPathComponent("brain2")
    let logs2 = brain2.appendingPathComponent("conv-u/.system_generated/logs")
    try FileManager.default.createDirectory(at: logs2, withIntermediateDirectories: true)
    let unpricedLine = "{\"type\":\"PLANNER_RESPONSE\",\"model\":\"future-unpriced-x\",\"input_tokens\":10000,\"cache_read_tokens\":0,\"output_tokens\":2000,\"step_index\":1,\"created_at\":\"\(isoNow)\"}\n"
    try unpricedLine.write(to: logs2.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

    let unpricedStore = CostStore(
        brainRoots: [(brain2, .cli)],
        customPricingURL: tmp.appendingPathComponent("missing.json"),
        sessionAccountsURL: tmp.appendingPathComponent("missing-map.json"),
        summaryDBs: []
    )
    unpricedStore.scan()
    let repU = unpricedStore.report(days: 7, accountFilter: nil, aliases: [:])
    check(repU.unpricedOnly, "unpriced model must set unpricedOnly = true")
    check(repU.total.cost == 0, "unpriced model must keep cost == 0")
    check(repU.total.tokens == 12000, "unpriced model must still sum tokens (12000)")
}

// MARK: - 4. Subprocess Timeout & SIGKILL Escalation

private func testSubprocessSafety() {
    // Fast-exiting process (verifies terminationHandler before run() has no race)
    let fast = Subprocess.run(executable: "/bin/echo", arguments: ["hello"], timeout: 5)
    check(fast != nil, "fast echo should run")
    check(fast?.timedOut == false, "fast echo should not time out")
    check(fast?.exitCode == 0, "fast echo exitCode should be 0")
    let outStr = String(data: fast?.stdout ?? Data(), encoding: .utf8) ?? ""
    check(outStr.trimmingCharacters(in: .whitespacesAndNewlines) == "hello", "fast echo stdout mismatch")

    // Process ignoring SIGTERM must escalate to SIGKILL without crashing on terminationStatus
    let hung = Subprocess.run(
        executable: "/bin/sh",
        arguments: ["-c", "trap '' TERM; sleep 30"],
        timeout: 0.3
    )
    check(hung != nil, "hung subprocess should return Output")
    check(hung?.timedOut == true, "hung subprocess must report timedOut = true")
}

// MARK: - 5. Reveal Validation

private func testRevealValidation() throws {
    check(Reveal.isAgyExecutable("agy"), "bare agy matches")
    check(Reveal.isAgyExecutable("agy usage --json"), "agy with args matches")
    check(Reveal.isAgyExecutable("/opt/homebrew/bin/agy --version"), "absolute /agy matches")
    check(!Reveal.isAgyExecutable("/opt/homebrew/bin/agy-helper"), "agy-helper must not match")
    check(!Reveal.isAgyExecutable("/usr/bin/python3 /tmp/agy"), "python3 running /tmp/agy must not match")

    let tmp = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Real .app directory with Contents/Info.plist -> valid
    let validApp = tmp.appendingPathComponent("FakeTerm.app")
    let contents = validApp.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    try "<plist/>".write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    let cmdValid = "\(validApp.path)/Contents/MacOS/FakeTerm --arg"
    check(Reveal.extractAppBundlePath(from: cmdValid) == validApp.path, "valid .app bundle should extract")

    // Directory ending in .app WITHOUT Contents/Info.plist -> rejected
    let decoyApp = tmp.appendingPathComponent("Decoy.app")
    try FileManager.default.createDirectory(at: decoyApp, withIntermediateDirectories: true)
    let cmdDecoy = "\(decoyApp.path)/evil.sh"
    check(Reveal.extractAppBundlePath(from: cmdDecoy) == nil, "decoy .app without Info.plist must be rejected")

    // Relative path -> rejected
    check(Reveal.extractAppBundlePath(from: "Relative.app/Contents/MacOS/Bin") == nil, "relative .app must be rejected")
}

// MARK: - 6. Unified Menu Bar Tint Precedence

private func testUnifiedMenuBarTint() {
    // Critical quota (>=85%) takes top precedence over every session state
    check(
        Store.resolveBarTint(sessionState: .done, quotaSeverity: .critical, isStale: false) == .barCritical,
        "critical quota must turn bar red even when session is done"
    )
    check(
        Store.resolveBarTint(sessionState: .waiting, quotaSeverity: .critical, isStale: false) == .barCritical,
        "critical quota must override waiting orange"
    )

    // Warning quota (>=60%) or waiting session -> orange
    check(
        Store.resolveBarTint(sessionState: .idle, quotaSeverity: .warning, isStale: false) == .systemOrange,
        "warning quota must turn bar orange"
    )
    check(
        Store.resolveBarTint(sessionState: .done, quotaSeverity: .warning, isStale: false) == .systemOrange,
        "warning quota must override done green"
    )
    check(
        Store.resolveBarTint(sessionState: .waiting, quotaSeverity: .normal, isStale: false) == .systemOrange,
        "waiting session must turn bar orange"
    )

    // Done session with normal quota -> green
    check(
        Store.resolveBarTint(sessionState: .done, quotaSeverity: .normal, isStale: false) == .systemGreen,
        "done session with normal quota must turn bar green"
    )

    // Stale quota stays muted unless an active session event (waiting/done) is signaling
    check(
        Store.resolveBarTint(sessionState: .idle, quotaSeverity: .critical, isStale: true) == .barStale,
        "stale reading must use barStale when idle"
    )
    check(
        Store.resolveBarTint(sessionState: .waiting, quotaSeverity: nil, isStale: true) == .systemOrange,
        "waiting session still signals orange even when quota is stale"
    )

    // Normal quota + idle/working -> monochrome menu bar ink
    check(
        Store.resolveBarTint(sessionState: .working, quotaSeverity: .normal, isStale: false) == .labelColor,
        "working + normal quota must stay monochrome"
    )
    check(
        Store.resolveBarTint(sessionState: .idle, quotaSeverity: nil, isStale: false) == .labelColor,
        "idle + no quota must stay monochrome"
    )
}

// MARK: - 6b. Countdown settled / window not started

private func testCountdownSettledAndNotStarted() {
    let now = Date()
    let future = now.addingTimeInterval(3600)
    let past = now.addingTimeInterval(-60)

    // 0% with no reset: the window has not started, nothing to fetch.
    let idle = Limit(usedPct: 0, resetsAt: nil, updatedAt: now)
    check(idle.notStarted, "0% with no reset must be notStarted")
    check(idle.countdownSettled(now: now), "0% must count as settled (no date exists yet)")
    check(Store.resetLabel(idle) == L10n.onNextUse, "not-started window shows the 'on use' label")

    // Usage with a future reset: settled, shows a countdown.
    let running = Limit(usedPct: 40, resetsAt: future, updatedAt: now)
    check(!running.notStarted, "usage with a reset is not notStarted")
    check(running.countdownSettled(now: now), "future reset is settled")
    check(Store.resetLabel(running) != nil && Store.resetLabel(running) != L10n.onNextUse,
          "running window shows a countdown")

    // Usage without a reset: NOT settled (the CLI must still be asked).
    let missing = Limit(usedPct: 40, resetsAt: nil, updatedAt: now)
    check(!missing.countdownSettled(now: now), "usage without reset must not be settled")
    check(Store.resetLabel(missing) == nil, "no countdown is shown without a reset time")

    // Usage with an expired reset: NOT settled, and no label (rolled over).
    let expired = Limit(usedPct: 40, resetsAt: past, updatedAt: now)
    check(!expired.countdownSettled(now: now), "expired reset must not be settled")
    check(Store.resetLabel(expired) == nil, "rolled-over window shows no countdown")

    // Groups: one unsettled limit keeps the poller awake; missing limits are ignored.
    var groups = QuotaGroups()
    groups.gemini.fiveHour = running
    groups.thirdParty.fiveHour = idle
    check(groups.countdownsSettled(now: now), "running + not-started groups are settled")
    groups.gemini.weekly = missing
    check(!groups.countdownsSettled(now: now), "any limit missing its reset keeps the poller awake")
    check(QuotaGroups().countdownsSettled(now: now), "empty groups have nothing to fetch")
}

// MARK: - 7. Cross-Language Python <-> Swift Contract Verification

private func verifyPythonSwiftContract(homePath: String) {
    let home = URL(fileURLWithPath: homePath)
    let gemini = home.appendingPathComponent(".gemini")
    let state = gemini.appendingPathComponent("gemini-bar")

    let ga = DiskStateReader.readGoogleAccounts(from: gemini.appendingPathComponent("google_accounts.json"))
    check(ga.active == "alice@example.com", "contract: active google account mismatch: \(String(describing: ga.active))")
    check(ga.all.contains("bob@example.com"), "contract: old google account missing")

    let snaps = DiskStateReader.readSavedAccountSnapshots(from: state.appendingPathComponent("accounts"))
    check(snaps.count == 1, "contract: expected 1 account snapshot, got \(snaps.count)")
    if let snap = snaps.first {
        check(snap.email == "alice@example.com", "contract: snapshot email mismatch")
        check(snap.planTier == "Pro", "contract: snapshot planTier mismatch")
        check(snap.source == .statusline, "contract: snapshot source mismatch")
        check(snap.groups.gemini.fiveHour?.usedPct == 25.0, "contract: gemini 5h usedPct mismatch")
        check(snap.groups.gemini.weekly?.usedPct == 60.0, "contract: gemini 7d usedPct mismatch")
        check(snap.groups.thirdParty.fiveHour?.usedPct == 10.0, "contract: 3p 5h usedPct mismatch")
    }

    let sessions = DiskStateReader.readSessions(from: state.appendingPathComponent("sessions"))
    check(sessions.count == 2, "contract: expected 2 sessions (statusline + hook), got \(sessions.count)")
    let byId = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
    check(byId["conv-cli-1"]?.state == .working, "contract: statusline session state mismatch")
    check(byId["conv-cli-1"]?.contextPct == 25, "contract: statusline contextPct mismatch")
    check(byId["conv-cli-1"]?.title == "Contract Check", "contract: statusline title mismatch")
    check(byId["conv-hook-root"]?.state == .waiting, "contract: hook session state mismatch")
    check(byId["conv-hook-root"]?.account == "alice@example.com", "contract: hook session account mismatch")

    let map = DiskStateReader.readSessionAccountMap(from: state.appendingPathComponent("session-accounts.json"))
    check(map["conv-cli-1"]?.email == "alice@example.com", "contract: session-accounts cli mapping missing")
    check(map["conv-cli-1"]?.sessionCostUSD == 0.42, "contract: session-accounts cost mismatch")
    check(map["conv-hook-sub"]?.email == "alice@example.com", "contract: session-accounts subagent mapping missing")
}

// MARK: - Entrypoint

@main
struct SwiftTestRunner {
    static func main() {
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "--verify-contract" {
            print("Running Python <-> Swift contract verification...")
            runTest("python_swift_contract") {
                verifyPythonSwiftContract(homePath: args[2])
            }
        } else {
            print("Running Swift unit tests...")
            runTest("constants_and_sqlite_uri") { testConstantsAndSQLiteURI() }
            runTest("parsing_and_merge_semantics") { testParsingAndMergeSemantics() }
            runTest("pricing_and_incremental_cost_scanner") { try testPricingAndIncrementalCostScanner() }
            runTest("subprocess_timeout_and_sigkill") { testSubprocessSafety() }
            runTest("reveal_bundle_and_agy_validation") { try testRevealValidation() }
            runTest("unified_menu_bar_tint") { testUnifiedMenuBarTint() }
            runTest("countdown_settled_and_not_started") { testCountdownSettledAndNotStarted() }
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
