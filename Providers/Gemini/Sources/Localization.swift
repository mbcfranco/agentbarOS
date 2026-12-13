// Localization.swift
//
// User-facing strings, in one place (English only).

import Foundation

enum L10n {
    static var appTitle: String { "Antigravity" }
    static var allAccounts: String { "All" }
    static var unassignedAccount: String { "Unassigned / Prior history" }
    static var noAccountYet: String {
        "No accounts detected yet — sign in to Antigravity CLI or IDE."
    }

    // Sources & freshness
    static var sourceCLI: String { "agy CLI" }
    static var sourceStatusline: String { "statusline" }
    static var sourceIDE: String { "IDE state" }
    static var sourceApp: String { "App state" }
    static var sourceSaved: String { "saved snapshot" }
    static var sourceNone: String { "no data" }
    static var now: String { "now" }

    static func ageMinutes(_ m: Int) -> String { "\(m)m ago" }
    static func ageHours(_ h: Int) -> String { "\(h)h ago" }
    static func ageDays(_ d: Int) -> String { "\(d)d ago" }

    // Quota card
    static var usageLimits: String { "Usage limits" }
    static var geminiModels: String { "Gemini Models" }
    static var thirdPartyModels: String { "Claude & GPT" }
    static var fiveHourSession: String { "5-hour session" }
    static var weeklyWindow: String { "Weekly (7d)" }
    static var windowReset: String { "window reset" }
    static var resetsPrefix: String { "resets " }
    static var windowStartsOnNextUse: String {
        "window starts on next use"
    }
    static var onNextUse: String { "on use" }
    static var signedOutNote: String {
        "Signed out right now — showing last saved snapshot."
    }
    static var noQuotaDataYet: String {
        "No quota data yet — click Refresh or run a session in agy CLI."
    }
    static var cliNotFoundNote: String {
        "`agy` binary not found in PATH — using local sources only."
    }
    static func cliBackoffNote(_ minutes: Int) -> String {
        "`agy` query paused — retrying in ~\(minutes)m."
    }
    static func cliFailedNote(_ detail: String) -> String {
        "`agy` query failed: \(detail)"
    }

    // Account rename
    static var renameAccount: String { "Rename account" }
    static var save: String { "Save" }
    static var hideAccount: String { "Hide account" }
    static var showAccount: String { "Show account" }
    static var manageAccounts: String { "Manage accounts" }
    static var hiddenTag: String { "hidden" }
    static func hiddenAccountsNote(_ n: Int) -> String {
        return n == 1 ? "1 hidden account" : "\(n) hidden accounts"
    }
    static var showHidden: String { "Show" }
    static var clear: String { "Clear" }
    static var cancel: String { "Cancel" }

    // Cost & tokens
    static var costAndTokens: String { "Cost & tokens" }
    static var today: String { "Today" }
    static var byAccount: String { "By account" }
    static var byProject: String { "By project" }
    static var byModel: String { "By model" }
    static var scanningTranscripts: String { "scanning transcripts…" }
    static var noUsageInWindow: String {
        "No usage recorded in this window."
    }
    static var tokensTitle: String { "Tokens" }
    static var tokensUnit: String { "tokens" }
    static func shortDay(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return today }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return f.string(from: date)
    }
    static var partialPricingWarning: String {
        "Model without list price — cost is underestimated (override via pricing.json)."
    }
    static func moreCount(_ n: Int) -> String { "+ \(n) more" }

    // Sessions
    static var sessionsTitle: String { "Sessions" }
    static var noActiveSessions: String { "No active sessions" }
    static func revealHelp(_ cwd: String) -> String {
        "Reveal session — \(cwd)"
    }

    // Footer & menus
    static var refresh: String { "Refresh" }
    static var menuBar: String { "Menu bar" }
    static var quit: String { "Quit agentbarOS" }

    // Menu bar modes
    static var modeIconOnly: String { "Icon only" }
    static var modeFiveHour: String { "5h session usage" }
    static var modeWeekly: String { "Weekly usage (7d)" }
    static var modeReset: String { "Time until reset" }
    static var modeUsageAndReset: String { "Usage + reset timer" }
    static var modeTodayCost: String { "Today's cost" }

    static var sectionDisplayMode: String { "Display" }
    static var sectionAccountSource: String { "Bar account" }
    static var sectionGroupSource: String { "Bar quota group" }
    static var accountPolicySelected: String { "Selected / active account" }
    static var accountPolicyHighest: String { "Highest usage across accounts" }
    static var groupPolicyGemini: String { "Gemini Models" }
    static var groupPolicyThirdParty: String { "Claude & GPT" }
    static var groupPolicyHighest: String { "Highest across groups" }
    static var showAccountTag: String { "Show account tag" }
    static var animateIcon: String { "Animate icon" }
}
