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
    check(NSImage(systemSymbolName: MenuIcon.symbolName, accessibilityDescription: nil) != nil,
          "SF Symbol exists")
    for state in [SessionState.waiting, .working, .done, .idle] {
        let img = MenuIcon.image(state: state, tint: .labelColor, phase: 1)
        check(img.size.height == 18 && img.size.width > 0, "icon size for \(state)")
    }
    check(relativeAge(now.addingTimeInterval(-30), now: now) == "now", "age now")
    check(relativeAge(now.addingTimeInterval(-300), now: now) == "5m ago", "age minutes")
    check(relativeAge(now.addingTimeInterval(-7200), now: now) == "2h ago", "age hours")
    check(relativeAge(now.addingTimeInterval(-172_800), now: now) == "2d ago", "age days")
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
