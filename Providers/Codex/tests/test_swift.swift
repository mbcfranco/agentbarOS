// test_swift.swift
//
// Zero-dependency Swift unit tests + Python <-> Swift cross-language contract verifier.

import AppKit
import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    }
}

private func runUnitTests() {
    let now = Date()
    let future = now.addingTimeInterval(3600)
    let past = now.addingTimeInterval(-3600)

    // 1. Parse RPC responses (ChatGPT Plus + extra bucket + reset credits)
    let accountResp: [String: Any] = [
        "id": 2,
        "result": [
            "account": [
                "type": "chatgpt",
                "email": "Alice@Example.com",
                "planType": "plus",
                "workspaceName": "Acme",
            ],
            "requiresOpenaiAuth": true,
            "workspaceRouting": [
                "chatgptAccountId": "acct-123",
            ],
        ],
    ]
    let limitsResp: [String: Any] = [
        "id": 3,
        "result": [
            "accountId": "acct-123",
            "rateLimits": [
                "limitId": "codex",
                "primary": ["usedPercent": 62, "windowDurationMins": 300, "resetsAt": Int(future.timeIntervalSince1970)],
                "secondary": ["usedPercent": 14, "windowDurationMins": 10080, "resetsAt": Int(future.addingTimeInterval(86400).timeIntervalSince1970)],
                "credits": ["hasCredits": true, "unlimited": false, "balance": "$12.50"],
                "planType": "plus",
            ],
            "rateLimitsByLimitId": [
                "codex": [
                    "limitId": "codex",
                    "primary": ["usedPercent": 62, "windowDurationMins": 300, "resetsAt": Int(future.timeIntervalSince1970)],
                ],
                "codex_spark": [
                    "limitId": "codex_spark",
                    "limitName": "Codex Spark",
                    "primary": ["usedPercent": 88, "windowDurationMins": 300, "resetsAt": Int(future.timeIntervalSince1970)],
                ],
            ],
            "rateLimitResetCredits": ["availableCount": 1],
        ],
    ]

    switch CodexRPCProvider.parseRPCResponses(accountResp: accountResp, limitsResp: limitsResp, now: now) {
    case .ok(let snap):
        expect(snap.email == "alice@example.com", "email normalized lowercase")
        expect(snap.accountId == "acct-123", "accountId extracted")
        expect(snap.planTier == "Plus", "plan tier formatted")
        expect(snap.groups.codex.fiveHour?.usedPct == 62, "5h usedPercent == 62")
        expect(snap.groups.codex.weekly?.usedPct == 14, "7d usedPercent == 14")
        expect(snap.groups.extras.count == 1, "extra bucket parsed")
        expect(snap.groups.extras.first?.name == "Codex Spark", "extra bucket name")
        expect(snap.groups.credits?.shouldDisplay == true, "credits displayed when hasCredits true")
        expect(snap.groups.resetCreditsAvailable == 1, "reset credits parsed")
    default:
        expect(false, "expected .ok from parseRPCResponses")
    }

    // Signed-out account response
    let signedOutResp: [String: Any] = ["id": 2, "result": ["account": NSNull(), "requiresOpenaiAuth": true]]
    if case .signedOut = CodexRPCProvider.parseRPCResponses(accountResp: signedOutResp, limitsResp: nil, now: now) {
        // ok
    } else {
        expect(false, "expected .signedOut when account is null")
    }

    // 2. Timestamp-wins merge + future-only reset inheritance
    let older = Limit(usedPct: 50, resetsAt: future, updatedAt: now.addingTimeInterval(-60))
    let newerNoReset = Limit(usedPct: 70, resetsAt: nil, updatedAt: now)
    let merged = Store.mergeLimit(existing: older, incoming: newerNoReset, now: now)
    expect(merged?.usedPct == 70, "newer limit wins")
    expect(merged?.resetsAt == future, "inherits future resetsAt")

    let olderPast = Limit(usedPct: 50, resetsAt: past, updatedAt: now.addingTimeInterval(-60))
    let mergedPast = Store.mergeLimit(existing: olderPast, incoming: newerNoReset, now: now)
    expect(mergedPast?.resetsAt == nil, "does NOT inherit expired resetsAt")

    // 3. Synchronized bar tint precedence
    expect(Store.resolveBarTint(sessionState: .done, quotaSeverity: .critical, isStale: false) == .barCritical, "critical quota beats done")
    expect(Store.resolveBarTint(sessionState: .working, quotaSeverity: .warning, isStale: false) == .systemOrange, "warning quota turns orange")
    expect(Store.resolveBarTint(sessionState: .waiting, quotaSeverity: .normal, isStale: false) == .systemOrange, "waiting session turns orange")
    expect(Store.resolveBarTint(sessionState: .done, quotaSeverity: .normal, isStale: false) == .systemGreen, "done session turns green")
    expect(Store.resolveBarTint(sessionState: .working, quotaSeverity: .normal, isStale: false) == .labelColor, "normal working stays monochrome")

    // 4. OpenAI Pricing (cached input NOT double-counted; unknown models return nil; custom overrides work)
    let custom: [(String, ModelRate)] = [("gpt-6.2-sol", ModelRate(inputPerMillion: 2.0, outputPerMillion: 10.0, cacheReadMultiplier: 0.1))]
    expect(Pricing.estimateCost(model: "gpt-6.2-sol", nonCachedInputTokens: 1_000_000, cacheReadTokens: 0, outputTokens: 0, custom: []) == nil, "unpriced preview model returns nil")
    let customCost = Pricing.estimateCost(model: "gpt-6.2-sol", nonCachedInputTokens: 500_000, cacheReadTokens: 500_000, outputTokens: 100_000, custom: custom)
    expect(abs((customCost ?? 0) - 2.1) < 0.0001, "custom pricing exact (0.5*2 + 0.5*0.2 + 0.1*10 = 2.1)")

    let gpt5Cost = Pricing.estimateCost(model: "gpt-5-mini", nonCachedInputTokens: 1_000_000, cacheReadTokens: 0, outputTokens: 1_000_000, custom: [])
    expect(abs((gpt5Cost ?? 0) - 2.25) < 0.0001, "gpt-5-mini matches before gpt-5 (0.25 + 2.00 = 2.25)")

    // 5. Incremental CostStore rollout scanner
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let sessDir = tmpDir.appendingPathComponent("sessions/2026/12/13")
    try? FileManager.default.createDirectory(at: sessDir, withIntermediateDirectories: true)

    let isoNow = ISO8601DateFormatter().string(from: now)
    let rolloutURL = sessDir.appendingPathComponent("rollout-2026-12-13T10-00-00-sess-roll-1.jsonl")
    let lines = [
        "{\"timestamp\":\"\(isoNow)\",\"type\":\"session_meta\",\"payload\":{\"id\":\"sess-roll-1\",\"cwd\":\"/tmp/alpha-proj\",\"source\":\"vscode\",\"creator_account_id\":\"acct-123\"}}",
        "{\"timestamp\":\"\(isoNow)\",\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-5.3-codex\",\"cwd\":\"/tmp/alpha-proj\"}}",
        "{\"timestamp\":\"\(isoNow)\",\"ordinal\":1,\"type\":\"token_usage_record\",\"payload\":{\"session_id\":\"sess-roll-1\",\"response_id\":\"resp_1\",\"model\":\"gpt-5.3-codex\",\"usage\":{\"input_tokens\":10000,\"cached_input_tokens\":4000,\"output_tokens\":500,\"total_tokens\":10500}}}",
        "{\"timestamp\":\"\(isoNow)\",\"ordinal\":2,\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":10000,\"cached_input_tokens\":4000,\"output_tokens\":500}},\"rate_limits\":{\"limit_id\":\"codex\",\"primary\":{\"used_percent\":45.0,\"window_minutes\":300,\"resets_at\":\(Int(future.timeIntervalSince1970))}}}}",
    ].joined(separator: "\n") + "\n"
    try? lines.write(to: rolloutURL, atomically: true, encoding: .utf8)

    let accountIdsURL = tmpDir.appendingPathComponent("account-ids.json")
    try? "{\"acct-123\":\"alice@example.com\"}".write(to: accountIdsURL, atomically: true, encoding: .utf8)

    let costStore = CostStore(
        sessionsRoot: tmpDir.appendingPathComponent("sessions"),
        customPricingURL: tmpDir.appendingPathComponent("pricing.json"),
        sessionAccountsURL: tmpDir.appendingPathComponent("session-accounts.json"),
        accountIdsURL: accountIdsURL,
        stateDBURL: tmpDir.appendingPathComponent("missing.sqlite")
    )
    costStore.scan()
    let rep = costStore.report(days: 1, accountFilter: "alice@example.com", aliases: [:])
    // Total tokens = (10000 - 4000) + 4000 + 500 = 10500 (no double counting of event_msg:token_count!)
    expect(rep.total.tokens == 10_500, "rollout scanned without double counting (got \(rep.total.tokens))")
    expect(rep.byProject.first?.name == "alpha-proj", "project extracted from session_meta cwd")
    expect(costStore.latestPassiveLimits?.groups.codex.fiveHour?.usedPct == 45.0, "passive rate_limits parsed from event_msg")

    // 6. Reveal executable matching + SQLite URI escaping
    expect(Reveal.isCodexExecutable("/opt/homebrew/bin/codex --model gpt-5"), "matches /opt/homebrew/bin/codex")
    expect(!Reveal.isCodexExecutable("/usr/bin/codex-helper"), "rejects partial basename codex-helper")
    let trickyURL = URL(fileURLWithPath: "/tmp/a%20b?c#d/state_5.sqlite")
    expect(K.sqliteReadOnlyURI(for: trickyURL) == "file:/tmp/a%2520b%3Fc%23d/state_5.sqlite?mode=ro&immutable=1", "SQLite URI escapes %, ?, #")

    // 7. MenuIcon renders valid non-empty NSImage
    let img = MenuIcon.image(state: .working, text: "62%", tint: .systemOrange, phase: 1)
    expect(img.size.height == 18 && img.size.width > 30, "MenuIcon image dimensions valid")
}

private func verifyContract(codexHome: String) {
    let sessionsDir = URL(fileURLWithPath: codexHome).appendingPathComponent("codex-bar/sessions")
    let sessions = DiskStateReader.readSessions(from: sessionsDir)
    expect(sessions.count == 1, "expected 1 session from Python hook.py (got \(sessions.count))")
    if let s = sessions.first {
        expect(s.id == "sess-contract-1", "session id matches")
        expect(s.state == .waiting, "PermissionRequest mapped to .waiting")
        expect(s.label == "needs approval", "label matches")
        expect(s.surface == .cli, "surface matches")
        expect(s.account == "alice@example.com", "account attribution matches")
    }
}

@main
struct SwiftTestRunner {
    static func main() {
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--verify-contract" {
            verifyContract(codexHome: args[2])
        } else {
            runUnitTests()
        }
        if failures > 0 {
            fputs("Swift tests FAILED (\(failures) failure(s)).\n", stderr)
            exit(1)
        }
        print(args.contains("--verify-contract") ? "Python <-> Swift contract OK" : "Swift unit tests OK")
    }
}
