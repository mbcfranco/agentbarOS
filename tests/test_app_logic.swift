// Unit tests for the app's own rules: enabled providers, panel mode,
// preference migration and the setup.py contract. Run: ./tests/run_tests.sh
//
// No real HOME, no real preference domain: the migration runs against an
// in-memory store and setup.py fixtures run in a temporary folder with a
// temporary HOME.
import Foundation

var failures = 0
func check(_ ok: Bool, _ msg: String) {
    if ok { print("  ok  \(msg)") } else { failures += 1; print("FAIL  \(msg)") }
}

/// In-memory preference domains; records every write.
final class MemoryDomains: PrefsDomains {
    var domains: [String: [String: Any]]
    var writes: [String] = []
    init(_ d: [String: [String: Any]]) { domains = d }
    func read(_ domain: String) -> [String: Any]? { domains[domain] }
    func write(_ values: [String: Any], to domain: String) {
        writes.append(domain)
        var d = domains[domain] ?? [:]
        for (k, v) in values { d[k] = v }
        domains[domain] = d
    }
}

func data(_ s: String) -> Data { Data(s.utf8) }

func makeFakeResources(script: String) -> (root: URL, home: URL) {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("aistatus-tests-\(UUID().uuidString)")
    let dir = base.appendingPathComponent("Resources/Providers/Claude")
    let home = base.appendingPathComponent("home")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try! script.write(to: dir.appendingPathComponent("setup.py"), atomically: true, encoding: .utf8)
    return (base.appendingPathComponent("Resources"), home)
}

@main
struct Tests {
    static func main() {
        testEnabled()
        testPanelMode()
        testMigration()
        testSetupDecoding()
        testSetupRunner()
        print(failures == 0 ? "OK: all app logic tests passed." : "FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    static func testEnabled() {
        check(EnabledProviders.load(nil) == [], "enabled: nothing saved -> nothing enabled")
        check(EnabledProviders.load(["cursor", "bogus", "claude", "claude"]) == [.claude, .cursor],
              "enabled: junk and duplicates dropped, bar order")
        check(EnabledProviders.set(.gemini, enabled: true, in: [.codex, .claude]) == [.claude, .gemini, .codex],
              "enabled: turning one on keeps the fixed order")
        check(EnabledProviders.set(.claude, enabled: false, in: [.claude, .codex]) == [.codex],
              "enabled: turning one off")
        check(EnabledProviders.encode([.cursor, .claude]) == ["claude", "cursor"], "enabled: encoded in bar order")
        check(ProviderID.allCases.map(\.displayName) == ["Claude", "Gemini", "Codex", "Cursor"],
              "ids: display names and bar order")
        check(ProviderID.codex.defaultsSuite == "io.github.mbcfranco.aistatus.codex", "ids: defaults suite")
    }

    static func testPanelMode() {
        check(PanelMode.decide(enabled: []) == .empty, "panel: nothing enabled -> empty (setup offer)")
        check(PanelMode.decide(enabled: [.cursor]) == .single(.cursor), "panel: one provider -> no tabs")
        check(PanelMode.decide(enabled: [.codex, .claude]) == .tabs([.claude, .codex]),
              "panel: two providers -> tabs in bar order")
        check(PanelMode.decide(enabled: ProviderID.allCases) == .tabs(ProviderID.allCases),
              "panel: all four -> four tabs")
    }

    static func testMigration() {
        // Pure rule.
        check(PrefsMigration.plan(target: nil, legacy: ["barMode": "percent"]).count == 1,
              "migration: empty target gets the legacy keys")
        check(PrefsMigration.plan(target: ["NSWindow Frame x": "1"], legacy: ["a": 1]).count == 1,
              "migration: system keys alone do not count as user settings")
        check(PrefsMigration.plan(target: ["barMode": "cost"], legacy: ["barMode": "percent"]).isEmpty,
              "migration: target with its own settings is never overwritten")
        check(PrefsMigration.plan(target: nil, legacy: nil).isEmpty, "migration: no legacy domain -> nothing")
        check(PrefsMigration.plan(target: nil, legacy: ["NSStatusItem Visible": true, "k": 1]).keys.sorted() == ["k"],
              "migration: system keys are not copied")

        // Whole run against an in-memory store.
        let store = MemoryDomains([
            "local.claudebar": ["barMode": "percent", "NSStatusItem Preferred Position": 10],
            "local.geminibar": ["theme": "dark"],
            "io.github.mbcfranco.aistatus.gemini": ["theme": "light"],
            "local.aistatus": ["barSlots": ["codex", "claude"]],
        ])
        let report = PrefsMigration.run(store)
        check(report.providers == [.claude], "migration run: only the empty provider suite was filled")
        check(store.domains["io.github.mbcfranco.aistatus.claude"]?["barMode"] as? String == "percent",
              "migration run: Claude settings copied")
        check(store.domains["io.github.mbcfranco.aistatus.claude"]?["NSStatusItem Preferred Position"] == nil,
              "migration run: system keys left behind")
        check(store.domains["io.github.mbcfranco.aistatus.gemini"]?["theme"] as? String == "light",
              "migration run: existing Gemini settings kept")
        check(store.domains["io.github.mbcfranco.aistatus.codex"] == nil,
              "migration run: no legacy Codex domain -> nothing written")
        check(store.domains["io.github.mbcfranco.aistatus"]?["barSlots"] as? [String] == ["codex", "claude"],
              "migration run: legacy hub barSlots moved to the app defaults")
        check(report.barSlots, "migration run: reports barSlots")
        check(!store.writes.contains(where: { $0.hasPrefix("local.") }),
              "migration run: legacy domains are never written")
        check(store.domains["local.claudebar"]?.count == 2 && store.domains["local.aistatus"] != nil,
              "migration run: legacy domains are never deleted")

        let writesBefore = store.writes.count
        let again = PrefsMigration.run(store)
        check(again == PrefsMigration.Report() && store.writes.count == writesBefore,
              "migration run: second launch does nothing")

        let kept = MemoryDomains([
            "io.github.mbcfranco.aistatus": ["barSlots": ["gemini"]],
            "local.aistatus": ["barSlots": ["codex"]],
        ])
        PrefsMigration.run(kept)
        check(kept.domains["io.github.mbcfranco.aistatus"]?["barSlots"] as? [String] == ["gemini"],
              "migration run: app barSlots already set -> kept")
    }

    static func testSetupDecoding() {
        let detect = SetupRunner.decode(stdout: data(#"{"ok": true, "installed": true, "path": "/usr/local/bin/claude", "note": "CLI found"}"#), exitCode: 0)
        check(detect.ok && detect.installed == true && detect.path == "/usr/local/bin/claude" && detect.note == "CLI found",
              "setup: detect decoded")
        let notFound = SetupRunner.decode(stdout: data(#"{"ok": true, "installed": false, "path": null, "note": ""}"#), exitCode: 0)
        check(notFound.ok && notFound.installed == false && notFound.path == nil, "setup: detect not found, null path")

        let status = SetupRunner.decode(stdout: data(#"""
        {"ok": true, "configured": false, "items": [
          {"path": "/tmp/home/.claude/settings.json", "description": "Stop hook", "state": "ok"},
          {"path": "/tmp/home/.claude/settings.json", "description": "statusLine", "state": "foreign"},
          {"path": "/tmp/home/.claude/claude-bar/hook.py", "description": "hook script", "state": "outdated"},
          {"path": "/tmp/home/.claude/settings.json", "description": "Notification hook", "state": "missing"}]}
        """#), exitCode: 0)
        check(status.ok && status.configured == false && status.items?.count == 4, "setup: status decoded")
        check(status.items?.filter(\.isForeign).count == 1, "setup: foreign item recognized")
        check(status.items?.filter(\.isOurs).map(\.state) == ["ok", "outdated"], "setup: our items = ok + outdated")

        let plan = SetupRunner.decode(stdout: data(#"{"ok": true, "changes": [{"path": "/tmp/home/.gemini/settings.json", "action": "add", "description": "Add the agentbarOS hooks"}]}"#), exitCode: 0)
        check(plan.ok && plan.changes?.first?.action == "add" && plan.backups == nil, "setup: plan decoded")

        let install = SetupRunner.decode(stdout: data(#"{"ok": true, "changes": [], "backups": ["/tmp/home/.codex/config.toml.aistatus-backup-20260101T000000Z"]}"#), exitCode: 0)
        check(install.ok && install.backups?.count == 1 && install.changes == [], "setup: install backups decoded")

        let error = SetupRunner.decode(stdout: data(#"{"ok": false, "error": "settings.json is not valid JSON; nothing was written."}"#), exitCode: 1)
        check(!error.ok && error.error == "settings.json is not valid JSON; nothing was written.",
              "setup: error payload decoded with its message")

        let silentError = SetupRunner.decode(stdout: data(#"{"ok": false}"#), exitCode: 1)
        check(!silentError.ok && !(silentError.error ?? "").isEmpty, "setup: error without message gets one")

        let mismatch = SetupRunner.decode(stdout: data(#"{"ok": true}"#), exitCode: 1)
        check(!mismatch.ok && mismatch.error?.contains("code 1") == true, "setup: non-zero exit is a failure")

        let garbage = SetupRunner.decode(stdout: data("Traceback (most recent call last):"), exitCode: 1,
                                         stderr: "ValueError: boom")
        check(!garbage.ok && garbage.error?.contains("ValueError: boom") == true,
              "setup: no JSON -> failure carrying stderr")

        let stray = SetupRunner.decode(stdout: data("warning: something\n{\"ok\": true, \"installed\": false}"), exitCode: 0)
        check(stray.ok && stray.installed == false, "setup: stray line before the JSON tolerated")

        let empty = SetupRunner.decode(stdout: Data(), exitCode: 0)
        check(!empty.ok, "setup: empty output is a failure")
    }

    static func testSetupRunner() {
        // Missing setup.py: unavailable, not an error dialog.
        let none = FileManager.default.temporaryDirectory.appendingPathComponent("aistatus-none-\(UUID().uuidString)")
        let missing = SetupRunner.runSync(.gemini, .detect, resources: none)
        check(!missing.ok && missing.unavailable, "runner: missing setup.py -> unavailable")
        check(!SetupRunner.isAvailable(.gemini, resources: none), "runner: isAvailable false without setup.py")

        // A fake setup.py in a temp bundle, with a temp HOME.
        let (root, home) = makeFakeResources(script: """
        import json, os, sys, time
        cmd = sys.argv[1]
        if cmd == "detect":
            print(json.dumps({"ok": True, "installed": True, "path": os.environ["HOME"], "note": cmd}))
        elif cmd == "install":
            print(json.dumps({"ok": False, "error": "refusing: invalid config"}))
            sys.exit(1)
        elif cmd == "status":
            time.sleep(5)
        """)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        check(SetupRunner.isAvailable(.claude, resources: root), "runner: isAvailable with setup.py")

        let detect = SetupRunner.runSync(.claude, .detect, resources: root, environment: env)
        check(detect.ok && detect.path == home.path && detect.note == "detect",
              "runner: runs setup.py <command> with the given HOME")
        let failed = SetupRunner.runSync(.claude, .install, resources: root, environment: env)
        check(!failed.ok && failed.error == "refusing: invalid config", "runner: error payload + exit 1")
        let start = Date()
        let slow = SetupRunner.runSync(.claude, .status, resources: root, environment: env, timeout: 1)
        check(!slow.ok && slow.error?.contains("timed out") == true && Date().timeIntervalSince(start) < 4,
              "runner: timeout kills the script")
        let pycache = root.appendingPathComponent("Providers/Claude/__pycache__")
        check(!FileManager.default.fileExists(atPath: pycache.path), "runner: no __pycache__ written in the bundle")
    }
}
