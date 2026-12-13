// Unit tests for the menu bar priority rule. Run: ./tests/run_tests.sh
import Foundation

var failures = 0
func check(_ ok: Bool, _ msg: String) {
    if ok { print("  ok  \(msg)") } else { failures += 1; print("FAIL  \(msg)") }
}

let now = Date()
func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
func snap(waiting: Bool = false, working: Bool = false, last: Date? = nil,
          pct: Double? = nil, stale: Bool = false) -> Snapshot {
    Snapshot(waiting: waiting, working: working, lastActivity: last, fiveHourPct: pct, stale: stale)
}

@main
struct Tests {
    static func main() {
        // 1. Waiting beats everything, even a pin and a critical limit.
        check(Priority.pick([.claude: snap(last: ago(1), pct: 95),
                             .gemini: snap(waiting: true, last: ago(5), pct: 10),
                             .codex: snap(working: true, last: ago(0))],
                            pinned: .codex, now: now) == .gemini,
              "waiting session wins over pin, critical and working")
        // Two waiting: the most recent one.
        check(Priority.pick([.claude: snap(waiting: true, last: ago(10)),
                             .codex: snap(waiting: true, last: ago(2))],
                            pinned: nil, now: now) == .codex,
              "two waiting: most recent wins")

        // 2. Pin beats critical, working and in-use.
        check(Priority.pick([.claude: snap(working: true, last: ago(0), pct: 90),
                             .gemini: snap(pct: 5)],
                            pinned: .gemini, now: now) == .gemini,
              "pin wins when nothing is waiting")

        // 3. Critical in use beats the provider you are working in.
        check(Priority.pick([.claude: snap(working: true, last: ago(0), pct: 20),
                             .codex: snap(last: ago(10), pct: 88)],
                            pinned: nil, now: now) == .codex,
              "in-use provider at >=85% wins over the working one")
        // ...but not if it is idle for long, or its reading is stale.
        check(Priority.pick([.claude: snap(working: true, last: ago(0), pct: 20),
                             .codex: snap(last: ago(120), pct: 99)],
                            pinned: nil, now: now) == .claude,
              "critical but not in use (2h idle) does not steal the item")
        check(Priority.pick([.claude: snap(working: true, last: ago(0), pct: 20),
                             .codex: snap(last: ago(5), pct: 99, stale: true)],
                            pinned: nil, now: now) == .claude,
              "critical but stale reading does not steal the item")

        // 4. Working first, then most recent activity.
        check(Priority.pick([.claude: snap(last: ago(1), pct: 50),
                             .gemini: snap(working: true, last: ago(3), pct: 10)],
                            pinned: nil, now: now) == .gemini,
              "working beats merely recent")
        check(Priority.pick([.claude: snap(last: ago(20), pct: 50),
                             .gemini: snap(last: ago(3), pct: 10)],
                            pinned: nil, now: now) == .gemini,
              "most recent activity wins among in-use")

        // 5. Nothing in use: least limit left (highest used %), fresh first.
        check(Priority.pick([.claude: snap(last: ago(300), pct: 30),
                             .gemini: snap(pct: 70),
                             .codex: snap(pct: 40)],
                            pinned: nil, now: now) == .gemini,
              "idle: highest 5h usage wins")
        check(Priority.pick([.claude: snap(pct: 30),
                             .gemini: snap(pct: 90, stale: true)],
                            pinned: nil, now: now) == .claude,
              "idle: fresh reading preferred over a stale higher one")

        // 6. No data at all: Claude.
        check(Priority.pick([.claude: snap(), .gemini: snap(), .codex: snap()],
                            pinned: nil, now: now) == .claude,
              "no data: Claude")

        print(failures == 0 ? "OK: all priority tests passed." : "FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
