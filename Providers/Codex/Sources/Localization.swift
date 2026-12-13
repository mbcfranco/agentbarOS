// Localization.swift
//
// Bilingual UI support (English + Brazilian Portuguese) with system auto-detection
// and live in-menu switching.

import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case ptBR

    var id: String { rawValue }

    var resolvedIsPortuguese: Bool {
        switch self {
        case .en: return false
        case .ptBR: return true
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("pt")
        }
    }

    var menuTitle: String {
        switch self {
        case .system: return "System / Sistema"
        case .en: return "English"
        case .ptBR: return "Português (BR)"
        }
    }
}

enum L10n {
    private static var pt: Bool { Settings.shared.language.resolvedIsPortuguese }

    static var appTitle: String { "Codex" }
    static var allAccounts: String { pt ? "Todas" : "All" }
    static var unassignedAccount: String { pt ? "Sem conta / histórico anterior" : "Unassigned / Prior history" }
    static var noAccountYet: String {
        pt ? "Nenhuma conta detectada — faça login no Codex CLI (`codex login`)."
           : "No accounts detected yet — sign in via Codex CLI (`codex login`)."
    }

    // Sources & freshness
    static var sourceCodexRPC: String { "codex CLI" }
    static var sourceRollout: String { pt ? "sessão local" : "session log" }
    static var sourceStateDB: String { pt ? "estado local" : "local state" }
    static var sourceSaved: String { pt ? "histórico salvo" : "saved snapshot" }
    static var sourceNone: String { pt ? "sem dado" : "no data" }
    static var now: String { pt ? "agora" : "now" }

    static func ageMinutes(_ m: Int) -> String { pt ? "há \(m)min" : "\(m)m ago" }
    static func ageHours(_ h: Int) -> String { pt ? "há \(h)h" : "\(h)h ago" }
    static func ageDays(_ d: Int) -> String { pt ? "há \(d)d" : "\(d)d ago" }

    // Quota card
    static var usageLimits: String { pt ? "Limites de uso" : "Usage limits" }
    static var codexModels: String { "Codex" }
    static var fiveHourSession: String { pt ? "Sessão de 5h" : "5-hour session" }
    static var weeklyWindow: String { pt ? "Semana (7d)" : "Weekly (7d)" }
    static var windowReset: String { pt ? "janela reiniciada" : "window reset" }
    static var resetsPrefix: String { pt ? "reinicia " : "resets " }
    static var windowStartsOnNextUse: String {
        pt ? "janela começa no próximo uso" : "window starts on next use"
    }
    static var onNextUse: String { pt ? "ao usar" : "on use" }
    static var creditsUnlimited: String { pt ? "Créditos: ilimitado" : "Credits: unlimited" }
    static func creditsBalance(_ bal: String) -> String {
        pt ? "Créditos: \(bal)" : "Credits: \(bal)"
    }
    static func resetCreditsNote(_ count: Int) -> String {
        if pt {
            return count == 1 ? "1 reset gratuito disponível" : "\(count) resets gratuitos disponíveis"
        }
        return count == 1 ? "1 free reset available" : "\(count) free resets available"
    }
    static var signedOutNote: String {
        pt ? "Conta deslogada agora — exibindo último snapshot salvo."
           : "Signed out right now — showing last saved snapshot."
    }
    static var noQuotaDataYet: String {
        pt ? "Sem dados de cota ainda — clique em Atualizar ou faça login no Codex."
           : "No quota data yet — click Refresh or sign in to Codex."
    }
    static var cliNotFoundNote: String {
        pt ? "Binário `codex` não encontrado no PATH — usando apenas fontes locais."
           : "`codex` binary not found in PATH — using local sources only."
    }
    static func cliBackoffNote(_ minutes: Int) -> String {
        pt ? "Consulta ao `codex` em pausa — nova tentativa em ~\(minutes)min."
           : "`codex` query paused — retrying in ~\(minutes)m."
    }
    static func cliFailedNote(_ detail: String) -> String {
        pt ? "Falha ao consultar `codex`: \(detail)"
           : "`codex` query failed: \(detail)"
    }

    // Account rename
    static var renameAccount: String { pt ? "Renomear conta" : "Rename account" }
    static var save: String { pt ? "Salvar" : "Save" }
    static var hideAccount: String { pt ? "Ocultar conta" : "Hide account" }
    static var showAccount: String { pt ? "Mostrar conta" : "Show account" }
    static var manageAccounts: String { pt ? "Gerenciar contas" : "Manage accounts" }
    static var hiddenTag: String { pt ? "oculta" : "hidden" }
    static func hiddenAccountsNote(_ n: Int) -> String {
        if pt { return n == 1 ? "1 conta oculta" : "\(n) contas ocultas" }
        return n == 1 ? "1 hidden account" : "\(n) hidden accounts"
    }
    static var showHidden: String { pt ? "Mostrar" : "Show" }
    static var cancel: String { pt ? "Cancelar" : "Cancel" }

    // Cost & tokens
    static var costAndTokens: String { pt ? "Custo e tokens" : "Cost & tokens" }
    static var today: String { pt ? "Hoje" : "Today" }
    static var byAccount: String { pt ? "Por conta" : "By account" }
    static var byProject: String { pt ? "Por projeto" : "By project" }
    static var byModel: String { pt ? "Por modelo" : "By model" }
    static var scanningTranscripts: String { pt ? "lendo os rollouts…" : "scanning sessions…" }
    static var noUsageInWindow: String {
        pt ? "Nenhum uso registrado nesta janela."
           : "No usage recorded in this window."
    }
    static var tokensTitle: String { "Tokens" }
    static var tokensUnit: String { "tokens" }
    static func shortDay(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return today }
        let f = DateFormatter()
        f.locale = Locale(identifier: pt ? "pt_BR" : "en_US_POSIX")
        f.dateFormat = pt ? "d MMM" : "MMM d"
        return f.string(from: date)
    }
    static var partialPricingWarning: String {
        pt ? "Modelo sem preço de tabela — custo abaixo do real (customize em pricing.json)."
           : "Model without list price — cost is underestimated (override via pricing.json)."
    }
    static func moreCount(_ n: Int) -> String { pt ? "+ \(n) outros" : "+ \(n) more" }

    // Sessions
    static var sessionsTitle: String { pt ? "Sessões" : "Sessions" }
    static var noActiveSessions: String { pt ? "Nenhuma sessão ativa" : "No active sessions" }
    static func revealHelp(_ cwd: String) -> String {
        pt ? "Ir para a sessão — \(cwd)" : "Reveal session — \(cwd)"
    }

    // Footer & menus
    static var refresh: String { pt ? "Atualizar" : "Refresh" }
    static var menuBar: String { "Menu bar" }
    static var language: String { pt ? "Idioma" : "Language" }
    static var quit: String { pt ? "Sair" : "Quit" }

    // Menu bar modes
    static var modeIconOnly: String { pt ? "Só o ícone" : "Icon only" }
    static var modeFiveHour: String { pt ? "Uso da sessão (5h)" : "5h session usage" }
    static var modeWeekly: String { pt ? "Uso semanal (7d)" : "Weekly usage (7d)" }
    static var modeReset: String { pt ? "Tempo até reiniciar" : "Time until reset" }
    static var modeUsageAndReset: String { pt ? "Uso + tempo até reiniciar" : "Usage + reset timer" }
    static var modeTodayCost: String { pt ? "Custo de hoje" : "Today's cost" }

    static var sectionDisplayMode: String { pt ? "Exibição" : "Display" }
    static var sectionAccountSource: String { pt ? "Conta na barra" : "Bar account" }
    static var sectionGroupSource: String { pt ? "Grupo na barra" : "Bar quota group" }
    static var accountPolicySelected: String { pt ? "Conta selecionada / ativa" : "Selected / active account" }
    static var accountPolicyHighest: String { pt ? "Maior uso entre contas" : "Highest usage across accounts" }
    static var groupPolicyCodex: String { "Codex" }
    static var groupPolicyHighest: String { pt ? "Maior uso entre grupos" : "Highest across groups" }
    static var showAccountTag: String { pt ? "Mostrar tag da conta" : "Show account tag" }
    static var animateIcon: String { pt ? "Animar ícone" : "Animate icon" }
}
