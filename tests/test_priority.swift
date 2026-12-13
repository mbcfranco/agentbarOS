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

        // 3. Several in use: the least limit left wins, NOT the most recent.
        check(Priority.pick([.claude: snap(working: true, last: ago(8), pct: 34),
                             .gemini: snap(working: true, last: ago(0), pct: 29),
                             .codex: snap(working: true, last: ago(2), pct: 62)],
                            pinned: nil, now: now) == .codex,
              "three working: highest 5h % wins, not the chattiest hook")
        check(Priority.pick([.claude: snap(working: true, last: ago(8), pct: 34),
                             .gemini: snap(working: true, last: ago(0), pct: 29)],
                            pinned: nil, now: now) == .claude,
              "two working: Claude 34% beats Gemini 29% updated just now")
        // Idle providers do not compete with the ones in use.
        check(Priority.pick([.claude: snap(working: true, last: ago(0), pct: 20),
                             .codex: snap(last: ago(120), pct: 99)],
                            pinned: nil, now: now) == .claude,
              "idle provider at 99% does not steal the item from the one in use")
        check(Priority.pick([.claude: snap(last: ago(20), pct: 10),
                             .gemini: snap(pct: 80)],
                            pinned: nil, now: now) == .claude,
              "recent activity (20 min) counts as in use")
        // A stale reading loses to a fresh one; equal % keeps Claude > Gemini > Codex.
        check(Priority.pick([.claude: snap(working: true, pct: 30),
                             .codex: snap(working: true, pct: 99, stale: true)],
                            pinned: nil, now: now) == .claude,
              "in use: fresh reading beats a stale higher one")
        check(Priority.pick([.gemini: snap(working: true, pct: 50),
                             .codex: snap(working: true, pct: 50)],
                            pinned: nil, now: now) == .gemini,
              "tie: fixed order, no flicker")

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
        let cursor = Snapshot(stale: false, planQuotaPct: 100, planQuotaTitle: "Weekly quota")
        check(cursor.tabQuotaPct == 100, "Cursor tab can display its plan quota")
        check(snap(pct: 40).tabQuotaPct == 40, "five-hour readings are still displayed on other tabs")
        check(Priority.pick([.cursor: cursor, .codex: snap(pct: 40)], pinned: nil, now: now) == .codex,
              "Cursor's plan quota does not participate in five-hour ranking")

        // 6. No data at all: Claude.
        check(Priority.pick([.claude: snap(), .gemini: snap(), .codex: snap()],
                            pinned: nil, now: now) == .claude,
              "no data: Claude")

        // No data, Claude not enabled: the first provider given, never a disabled one.
        check(Priority.pick([.codex: snap(), .cursor: snap()], pinned: nil, now: now) == .codex,
              "no data, Claude disabled: first enabled provider in bar order")

        // Bar slots: the pinned providers, only among the enabled ones.
        let all4: [ProviderID] = [.claude, .gemini, .codex, .cursor]
        check(BarSlots.load(nil, enabled: all4) == all4, "slots: default pins every enabled provider")
        check(BarSlots.load(nil, enabled: [.codex, .claude]) == [.claude, .codex],
              "slots: default pins in bar order")
        check(BarSlots.load(nil, enabled: []) == [], "slots: nothing enabled, nothing pinned")
        check(BarSlots.load(["codex", "bogus", "codex", "claude"], enabled: all4) == [.codex, .claude],
              "slots: saved order kept, junk and duplicates dropped")
        check(BarSlots.load(["codex", "gemini"], enabled: [.claude, .gemini]) == [.gemini],
              "slots: a disabled provider is never pinned")
        check(BarSlots.load(["codex"], enabled: [.claude, .gemini]) == [.claude, .gemini],
              "slots: only disabled pins saved -> every enabled provider")
        check(BarSlots.reconcile([.claude], from: [.claude, .gemini], to: [.claude, .gemini, .codex])
                == [.claude, .codex],
              "slots: newly enabled provider is pinned, an unpinned one stays unpinned")
        check(BarSlots.reconcile([.claude, .gemini], from: [.claude, .gemini], to: [.gemini])
                == [.gemini],
              "slots: disabling drops the pin")
        check(BarSlots.reconcile([.claude], from: [.claude, .gemini], to: [.gemini]) == [.gemini],
              "slots: last pin disabled -> remaining enabled provider pinned")
        check(BarSlots.reconcile([.claude], from: [.claude], to: []) == [],
              "slots: nothing enabled -> empty bar")
        check(BarSlots.reconcile([], from: [], to: [.cursor, .claude]) == [.claude, .cursor],
              "slots: first enable pins everything, in bar order")
        check(BarSlots.toggle(.gemini, in: [.claude, .gemini, .codex]) == [.claude, .codex],
              "slots: unpin one of three")
        check(BarSlots.toggle(.gemini, in: [.claude, .codex]) == [.claude, .codex, .gemini],
              "slots: pin it back, nobody leaves")
        check(BarSlots.toggle(.codex, in: [.codex]) == [.codex],
              "slots: the last one can't be removed")
        check(BarSlots.toggle(.claude, in: [.codex]) == [.codex, .claude],
              "slots: any combination the user wants")
        check(BarSlots.display([.cursor, .codex, .claude]) == [.claude, .codex, .cursor],
              "slots: bar order is always Claude, Gemini, Codex, Cursor")
        check(BarSlots.toggle(.cursor, in: [.claude, .gemini, .codex]) == all4,
              "slots: all four can be pinned")
        check(BarSlots.hiddenWaiting([.codex: snap(waiting: true)], slots: [.claude, .gemini]),
              "slots: provider off the bar waiting -> dot")
        check(!BarSlots.hiddenWaiting([.claude: snap(waiting: true)], slots: [.claude, .gemini]),
              "slots: provider on the bar waiting -> no dot (its own icon pulses)")
        check(BarSlots.initialTab([.claude: snap(working: true, pct: 30),
                                   .gemini: snap(working: true, pct: 70),
                                   .codex: snap(working: true, pct: 95)],
                                  slots: [.claude, .gemini], now: now) == .gemini,
              "panel opens on the bar provider with the least limit left")
        check(BarSlots.initialTab([.claude: snap(pct: 30),
                                   .codex: snap(waiting: true, last: ago(1))],
                                  slots: [.claude, .gemini], now: now) == .codex,
              "panel opens on a waiting provider even off the bar")

        print(failures == 0 ? "OK: all priority tests passed." : "FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
