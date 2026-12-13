// PanelView.swift
//
// SwiftUI menu bar popover and @main app entrypoint (standalone build only; AIStatus embeds PanelView).

import AppKit
import SwiftUI

// MARK: - Reusable UI primitives

// MARK: - Hover affordances

/// Pointer cursor for link-like targets (rows, inline links). Regular buttons
/// keep the arrow, as everywhere else on macOS.
private func setPointer(_ inside: Bool) {
    (inside ? NSCursor.pointingHand : NSCursor.arrow).set()
}

/// One style for every custom clickable element in the panel:
/// a soft rounded background on hover, icons that brighten from secondary to
/// primary, a darker press state, and (optionally) a pointer cursor and a
/// trailing chevron that only shows on hover.
struct HoverButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 5
    var dimsAtRest = true
    var pointer = false
    var chevron = false

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, style: self)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let style: HoverButtonStyle
        @State private var hovering = false

        var body: some View {
            let fill = configuration.isPressed ? 0.16 : (hovering ? 0.09 : 0)
            configuration.label
                .foregroundStyle(style.dimsAtRest && !hovering ? Color.secondary : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(fill))
                )
                .overlay(alignment: .bottomTrailing) {
                    if style.chevron && hovering {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .transition(.opacity)
                    }
                }
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Rectangle())
                .onHover { inside in
                    hovering = inside
                    if style.pointer { setPointer(inside) }
                }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
        }
    }
}

/// Hover background for controls we can't restyle (native menus).
struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 5
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.09 : 0))
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = 5) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
}

struct Card<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09))
            )
    }
}

struct CardTitle: View {
    let text: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing = trailing {
                Text(trailing).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct SurfaceBadge: View {
    let surface: Surface

    var body: some View {
        Text(surface.badge)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.16))
            )
            .foregroundStyle(.secondary)
    }
}

// MARK: - Account Selector & Inline Alias Editor

/// Account dropdown, first control of the footer. It always offers
/// "All" first, then the visible accounts;
/// its pill shows only the selected scope and that scope's status dot.
/// Account management (rename / hide / show) lives at the bottom of the same menu.
struct AccountSelectorBar: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @Binding var renamingEmail: String?
    @Binding var aliasDraft: String
    @State private var pillHover = false

    /// Capped so a long alias or e-mail never pushes the footer onto two lines.
    private var selectedTitle: String {
        guard let acc = store.selectedAccount else { return L10n.allAccounts }
        let name = acc.displayName(aliases: settings.accountAliases)
        return name.count > 13 ? String(name.prefix(12)) + "…" : name
    }

    private var selectedIsLive: Bool {
        if let acc = store.selectedAccount { return acc.isSignedInNow }
        return store.visibleAccounts.contains { $0.isSignedInNow }
    }

    var body: some View {
        if !store.accounts.isEmpty {
            accountDropdown
        }
    }

    private var accountDropdown: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(selectedIsLive ? Color.green : Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
            Menu {
                Button { settings.selectedAccountEmail = nil } label: {
                    if store.selectedAccount == nil {
                        Label(L10n.allAccounts, systemImage: "checkmark")
                    } else {
                        Text(L10n.allAccounts)
                    }
                }
                if !store.visibleAccounts.isEmpty { Divider() }
                ForEach(store.visibleAccounts) { acc in
                    let name = acc.displayName(aliases: settings.accountAliases)
                    Button { settings.selectedAccountEmail = acc.email } label: {
                        if store.selectedAccount?.email == acc.email {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
                Divider()
                Menu(L10n.manageAccounts) {
                    ForEach(store.accounts) { acc in
                        let hidden = settings.isHidden(acc.email)
                        let name = acc.displayName(aliases: settings.accountAliases)
                        Menu(hidden ? "\(name) (\(L10n.hiddenTag))" : name) {
                            Text(acc.email)
                            Divider()
                            Button(L10n.renameAccount) {
                                // Renaming happens inline in the account's card.
                                settings.selectedAccountEmail = acc.email
                                aliasDraft = settings.accountAliases[acc.email] ?? ""
                                renamingEmail = acc.email
                            }
                            .disabled(hidden)
                            Button(hidden ? L10n.showAccount : L10n.hideAccount) {
                                settings.setHidden(!hidden, for: acc.email)
                            }
                        }
                    }
                }
            } label: {
                Text(selectedTitle)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(pillHover ? 0.13 : 0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(pillHover ? 0.22 : 0.12)))
        .onHover { pillHover = $0 }
        .animation(.easeOut(duration: 0.12), value: pillHover)
        .help(store.selectedAccount?.email ?? L10n.allAccounts)
    }
}

// MARK: - Quota Limits Card

struct LimitBar: View {
    let title: String
    let limit: Limit?
    let dimmed: Bool

    private var color: Color {
        guard let l = limit, !l.rolledOver else { return .secondary }
        return l.severity.color
    }

    private var fill: CGFloat {
        guard let l = limit, !l.rolledOver else { return 0 }
        return min(max(l.usedPct / 100, 0), 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let l = limit, !l.rolledOver {
                    Text("\(Int(l.usedPct.rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(color)
                } else {
                    Text("—").font(.caption).foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(color)
                        .frame(width: geo.size.width * fill)
                }
            }
            .frame(height: 5)

            if let l = limit {
                if l.rolledOver {
                    Text(L10n.windowReset).font(.caption2).foregroundStyle(.secondary)
                } else if l.notStarted {
                    Text(L10n.windowStartsOnNextUse).font(.caption2).foregroundStyle(.secondary)
                } else if let r = l.resetsAt {
                    Text("\(L10n.resetsPrefix)\(r, style: .relative)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .opacity(dimmed ? 0.55 : 1)
    }
}

struct QuotaCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @Binding var renamingEmail: String?
    @Binding var aliasDraft: String
    @State private var headerHover = false
    @FocusState private var aliasFocused: Bool

    private func startRename(_ acc: AccountState) {
        aliasDraft = settings.accountAliases[acc.email] ?? ""
        renamingEmail = acc.email
    }

    private func commitRename(_ acc: AccountState) {
        settings.setAlias(aliasDraft, for: acc.email)
        renamingEmail = nil
    }

    var body: some View {
        Card {
            if store.visibleAccounts.isEmpty {
                CardTitle(text: L10n.usageLimits)
                Text(L10n.noAccountYet).font(.caption2).foregroundStyle(.secondary)
            } else if let acc = store.selectedAccount {
                singleAccountView(acc)
            } else {
                allAccountsOverview
            }

            if let note = store.cliStatus.note {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
            if store.hiddenAccountCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                    Text(L10n.hiddenAccountsNote(store.hiddenAccountCount))
                    Button(L10n.showHidden) { settings.hiddenAccounts = [] }
                        .buttonStyle(.link)
                        .onHover { setPointer($0) }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func singleAccountView(_ acc: AccountState) -> some View {
        // One fixed-height row. Renaming swaps the name for a field in place
        // (Enter saves, Esc cancels), so the panel never changes size. The
        // e-mail is only in the tooltip, never printed in the panel.
        HStack(spacing: 5) {
            if renamingEmail == acc.email {
                TextField(acc.displayName(aliases: settings.accountAliases), text: $aliasDraft)
                    .textFieldStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .focused($aliasFocused)
                    .onSubmit { commitRename(acc) }
                    .onExitCommand { renamingEmail = nil }
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.7))
                    )
                    .onAppear { DispatchQueue.main.async { aliasFocused = true } }
                Button { commitRename(acc) } label: {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help(L10n.save)
                Button { renamingEmail = nil } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help(L10n.cancel)
            } else {
                Text(acc.displayName(aliases: settings.accountAliases))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .help(acc.email)
                    .onTapGesture(count: 2) { startRename(acc) }
                if !acc.planTier.isEmpty {
                    Text(acc.planTier)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // Always laid out (no shift), only visible while hovering the row.
                Button { startRename(acc) } label: {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help(L10n.renameAccount)
                .opacity(headerHover ? 1 : 0)
                .allowsHitTesting(headerHover)
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    ForEach(Array(acc.activeSurfaces).sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { s in
                        SurfaceBadge(surface: s)
                    }
                }
            }
        }
        .frame(height: 20)
        .contentShape(Rectangle())
        .onHover { headerHover = $0 }
        .animation(.easeOut(duration: 0.12), value: headerHover)

        if acc.groups.hasData {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.geminiModels)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                LimitBar(title: L10n.fiveHourSession, limit: acc.groups.gemini.fiveHour, dimmed: acc.isStale)
                LimitBar(title: L10n.weeklyWindow, limit: acc.groups.gemini.weekly, dimmed: acc.isStale)

                Divider().opacity(0.5)

                Text(L10n.thirdPartyModels)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                LimitBar(title: L10n.fiveHourSession, limit: acc.groups.thirdParty.fiveHour, dimmed: acc.isStale)
                LimitBar(title: L10n.weeklyWindow, limit: acc.groups.thirdParty.weekly, dimmed: acc.isStale)
            }
        } else {
            Text(L10n.noQuotaDataYet).font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        if !acc.isSignedInNow {
            Text(L10n.signedOutNote).font(.caption2).foregroundStyle(.secondary)
        }
    }

    /// When "All" is selected, show a clean per-account comparison (click any row to drill in).
    private var allAccountsOverview: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardTitle(text: L10n.usageLimits, trailing: "\(store.visibleAccounts.count)")
            ForEach(store.visibleAccounts) { acc in
                Button {
                    settings.selectedAccountEmail = acc.email
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(acc.isSignedInNow ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            Text(acc.displayName(aliases: settings.accountAliases))
                                .font(.caption.weight(.medium))
                            if !acc.planTier.isEmpty {
                                Text("· \(acc.planTier)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            ForEach(Array(acc.activeSurfaces).sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { s in
                                SurfaceBadge(surface: s)
                            }
                        }

                        if acc.groups.hasData {
                            HStack(spacing: 10) {
                                compactMetric("Gem 5h", acc.groups.gemini.fiveHour)
                                compactMetric("Gem 7d", acc.groups.gemini.weekly)
                                compactMetric("3P 5h", acc.groups.thirdParty.fiveHour)
                                compactMetric("3P 7d", acc.groups.thirdParty.weekly)
                            }
                        } else {
                            Text(L10n.noQuotaDataYet).font(.caption2).foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.03))
                    )
                }
                .buttonStyle(HoverButtonStyle(cornerRadius: 6, dimsAtRest: false,
                                              pointer: true, chevron: true))
            }
        }
    }

    private func compactMetric(_ label: String, _ limit: Limit?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(.tertiary)
            if let l = limit, !l.rolledOver {
                Text("\(Int(l.usedPct.rounded()))%")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(l.severity.color)
            } else {
                Text("—").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Cost & Tokens Card

struct Sparkline: View {
    let values: [Double]
    @Binding var hoveredIndex: Int?

    private func barColor(for index: Int) -> Color {
        if let hovered = hoveredIndex {
            if index == hovered { return Color.accentColor }
            return index == values.count - 1
                ? Color.accentColor.opacity(0.38)
                : Color.secondary.opacity(0.24)
        }
        return index == values.count - 1 ? Color.accentColor : Color.secondary.opacity(0.4)
    }

    var body: some View {
        GeometryReader { geo in
            let peak = max(values.max() ?? 0, 0.000_001)
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(values.indices, id: \.self) { i in
                    ZStack(alignment: .bottom) {
                        Color.clear
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(barColor(for: i))
                            .frame(height: max(geo.size.height * CGFloat(values[i] / peak), 1))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            hoveredIndex = i
                        } else if hoveredIndex == i {
                            hoveredIndex = nil
                        }
                    }
                }
            }
            .frame(height: geo.size.height, alignment: .bottom)
        }
        .frame(height: 26)
        .animation(.easeOut(duration: 0.1), value: hoveredIndex)
    }
}

struct BreakdownRow: View {
    let name: String
    let bucket: Bucket
    let share: Double
    var showCost: Bool = true

    private var costDisplay: String {
        if bucket.tokens > 0 && !bucket.hasPricedCost {
            return "—"
        }
        return Money.full(bucket.cost)
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(Tokens.short(bucket.tokens))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            if showCost {
                Text(costDisplay)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(bucket.tokens > 0 && !bucket.hasPricedCost ? .secondary : .primary)
                    .frame(width: 52, alignment: .trailing)
            }
        }
        .padding(.vertical, 1)
        .background(alignment: .leading) {
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.accentColor.opacity(0.13))
                    .frame(width: geo.size.width * CGFloat(min(max(share, 0), 1)))
            }
        }
    }
}

struct CostCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @State private var hoveredBar: Int?

    private func hoveredSummary(for report: CostReport) -> String? {
        guard let i = hoveredBar,
              i >= 0,
              i < report.dailyTokens.count,
              i < report.dailyDates.count else {
            return nil
        }
        let day = L10n.shortDay(report.dailyDates[i])
        let toks = Tokens.short(Int(report.dailyTokens[i].rounded()))
        if report.unpricedOnly {
            return "\(day) · \(toks) tok"
        }
        let cost = i < report.daily.count ? Money.full(report.daily[i]) : "$0.00"
        return "\(day) · \(cost) · \(toks)"
    }

    var body: some View {
        let _ = store.costTick
        let report = store.cost.report(
            days: settings.costWindow,
            accountFilter: settings.selectedAccountEmail,
            excludedAccounts: settings.hiddenAccounts,
            aliases: settings.accountAliases
        )

        Card {
            HStack {
                Text(report.unpricedOnly ? L10n.tokensTitle : L10n.costAndTokens)
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $settings.costWindow) {
                    Text(L10n.today).tag(1)
                    Text("7d").tag(7)
                    Text("30d").tag(30)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 132)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if report.unpricedOnly {
                    // No public price for these models: tokens are the headline,
                    // never a "$" figure that would look real but isn't.
                    Text(Tokens.short(report.total.tokens))
                        .font(.title3.monospacedDigit().weight(.semibold))
                    Text(L10n.tokensUnit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text(Money.full(report.total.cost))
                        .font(.title3.monospacedDigit().weight(.semibold))
                    Text("· \(Tokens.short(report.total.tokens)) tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let detail = hoveredSummary(for: report) {
                    Text(detail)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.primary.opacity(0.08))
                        )
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.1), value: hoveredBar)

            let sparkValues = report.unpricedOnly ? report.dailyTokens : report.daily
            if sparkValues.count > 1 {
                Sparkline(values: sparkValues, hoveredIndex: $hoveredBar)
            }

            if settings.selectedAccountEmail == nil && report.byAccount.count > 1 {
                breakdown(
                    L10n.byAccount,
                    report.byAccount.map { ($0.name, $0.bucket) },
                    totalCost: report.total.cost,
                    totalTokens: report.total.tokens,
                    showCost: !report.unpricedOnly
                )
            }

            breakdown(
                L10n.byProject,
                report.byProject,
                totalCost: report.total.cost,
                totalTokens: report.total.tokens,
                showCost: !report.unpricedOnly
            )
            breakdown(
                L10n.byModel,
                report.byModel,
                totalCost: report.total.cost,
                totalTokens: report.total.tokens,
                showCost: !report.unpricedOnly
            )

            if !store.cost.scanned {
                Text(L10n.scanningTranscripts).font(.caption2).foregroundStyle(.secondary)
            } else if report.total.tokens == 0 {
                Text(L10n.noUsageInWindow).font(.caption2).foregroundStyle(.secondary)
            }
            // Unpriced-only windows need no note: the card title already says
            // "Tokens" and no "$" is shown.
            if report.partial && !report.unpricedOnly {
                Text(L10n.partialPricingWarning).font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: settings.costWindow) { _ in hoveredBar = nil }
    }

    @ViewBuilder
    private func breakdown(
        _ title: String,
        _ rows: [(name: String, bucket: Bucket)],
        totalCost: Double,
        totalTokens: Int,
        showCost: Bool
    ) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.tertiary)
                ForEach(rows.prefix(5), id: \.name) { row in
                    let share = totalCost > 0
                        ? row.bucket.cost / totalCost
                        : (totalTokens > 0 ? Double(row.bucket.tokens) / Double(totalTokens) : 0)
                    BreakdownRow(name: row.name, bucket: row.bucket, share: share, showCost: showCost)
                }
                if rows.count > 5 {
                    Text(L10n.moreCount(rows.count - 5))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Active Sessions Card

struct SessionRow: View {
    let session: Session
    let showAccountBadge: Bool
    @ObservedObject private var settings = Settings.shared
    @State private var hovering = false

    private var canOpen: Bool { !session.cwd.isEmpty || session.surface != .cli }

    var body: some View {
        Button {
            Reveal.session(session)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: session.state.symbol)
                    .foregroundStyle(session.state.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.headline)
                        .font(.callout.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 5) {
                        SurfaceBadge(surface: session.surface)
                        if showAccountBadge, let email = session.account {
                            let tag = settings.accountAliases[email] ?? K.defaultShortTag(for: email)
                            Text("@\(tag)")
                        }
                        if session.title != nil, !session.project.isEmpty {
                            Text(session.project)
                        }
                        if !session.model.isEmpty { Text(session.model) }
                        if let ctx = session.contextPct { Text("ctx \(ctx)%") }
                        if !session.label.isEmpty { Text(session.label) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                if hovering && canOpen {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hovering && canOpen ? Color.primary.opacity(0.07) : .clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canOpen)
        .onHover { inside in
            hovering = inside
            if canOpen { setPointer(inside) }
        }
        .help(canOpen ? L10n.revealHelp(session.cwd) : "")
    }
}

struct SessionsCard: View {
    @ObservedObject var store: Store
    var compact: Bool = false
    @ObservedObject private var settings = Settings.shared
    @State private var dragOrigin: Double?

    var body: some View {
        let list = store.filteredSessions
        Card {
            CardTitle(text: L10n.sessionsTitle, trailing: list.isEmpty ? nil : "\(list.count)")
            if list.isEmpty {
                Text(L10n.noActiveSessions).font(.caption).foregroundStyle(.secondary)
            } else if compact {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(list) { s in
                        SessionRow(
                            session: s,
                            showAccountBadge: settings.selectedAccountEmail == nil
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(list) { s in
                            SessionRow(
                                session: s,
                                showAccountBadge: settings.selectedAccountEmail == nil
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: settings.listHeight)
                grip
            }
        }
    }

    private var grip: some View {
        ZStack {
            Color.clear
            Capsule().fill(Color.secondary.opacity(0.4))
                .frame(width: 30, height: 4)
        }
        .frame(height: 13)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let origin = dragOrigin ?? settings.listHeight
                    dragOrigin = origin
                    settings.listHeight = min(
                        max(origin + value.translation.height, Settings.minListHeight),
                        Settings.maxListHeight
                    )
                }
                .onEnded { _ in dragOrigin = nil }
        )
        .onHover { inside in
            if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
        }
    }
}

// MARK: - Main Panel

public struct PanelView: View {
    @ObservedObject var store: Store
    private let width: CGFloat
    private let fillHeight: Bool

    public init(store: Store, width: CGFloat = 306, fillHeight: Bool = false) {
        self.store = store
        self.width = width
        self.fillHeight = fillHeight
    }
    @ObservedObject private var settings = Settings.shared

    @State private var renamingEmail: String?
    @State private var aliasDraft: String = ""
    @State private var refreshSpin: Double = 0

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                // Static monochrome brand mark + title inside the popover header.
                Image(nsImage: MenuIcon.image(
                    state: .idle,
                    text: "",
                    tint: .labelColor,
                    phase: 0
                ))
                .renderingMode(.original)
                Text(L10n.appTitle)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                // Refresh sits right next to the freshness it updates.
                Button {
                    withAnimation(.easeInOut(duration: 0.6)) { refreshSpin += 360 }
                    store.refreshNow()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .rotationEffect(.degrees(refreshSpin))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help(L10n.refresh)
                Text(sourceLabel).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(height: 20)

            if fillHeight {
                ScrollView(.vertical) {
                    cards
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                cards
            }

            footer
        }
        .padding(12)
        .frame(width: width)
        .frame(maxHeight: fillHeight ? .infinity : nil, alignment: .top)
        .onAppear { store.panelDidOpen() }
        .onDisappear { store.panelDidClose() }
        .background(PanelWindowObserver(
            onOpen: { store.panelBecameVisible() },
            onClose: { store.panelDidClose() }
        ))
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 8) {
            QuotaCard(
                store: store,
                renamingEmail: $renamingEmail,
                aliasDraft: $aliasDraft
            )
            CostCard(store: store)
            SessionsCard(store: store, compact: fillHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Footer, left to right: the account scope (what the panel shows), a
    /// divider, the settings menus, then Quit on the far right. Refresh stays
    /// in the title row, next to the freshness label it updates.
    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 10) {
                AccountSelectorBar(
                    store: store,
                    renamingEmail: $renamingEmail,
                    aliasDraft: $aliasDraft
                )
                if !store.accounts.isEmpty {
                    Divider().frame(height: 12)
                }
                menuBarConfigMenu
                Spacer(minLength: 6)
                // Icon only (tooltip "Quit"): with a real account name the label
                // was truncated to "…" next to the icon.
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "power")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(HoverButtonStyle())
                .help(L10n.quit)
                .fixedSize()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.system(size: 11))
            .lineLimit(1)
        }
    }

    private var menuBarConfigMenu: some View {
        Menu {
            Section(L10n.sectionDisplayMode) {
                ForEach(BarMode.allCases) { mode in
                    Button { settings.barMode = mode } label: {
                        if mode == settings.barMode {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
            }
            Divider()
            Section(L10n.sectionAccountSource) {
                ForEach(BarAccountPolicy.allCases) { policy in
                    Button { settings.barAccountPolicy = policy } label: {
                        if policy == settings.barAccountPolicy {
                            Label(policy.label, systemImage: "checkmark")
                        } else {
                            Text(policy.label)
                        }
                    }
                }
            }
            Divider()
            Section(L10n.sectionGroupSource) {
                ForEach(BarGroupPolicy.allCases) { group in
                    Button { settings.barGroupPolicy = group } label: {
                        if group == settings.barGroupPolicy {
                            Label(group.label, systemImage: "checkmark")
                        } else {
                            Text(group.label)
                        }
                    }
                }
            }
            Divider()
            Button { settings.showAccountTag.toggle() } label: {
                if settings.showAccountTag {
                    Label(L10n.showAccountTag, systemImage: "checkmark")
                } else {
                    Text(L10n.showAccountTag)
                }
            }
            Button {
                settings.animateIcon.toggle()
                store.pulse.sync(with: store.headline)
            } label: {
                if settings.animateIcon {
                    Label(L10n.animateIcon, systemImage: "checkmark")
                } else {
                    Text(L10n.animateIcon)
                }
            }
        } label: {
            Text(L10n.menuBar)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .hoverHighlight()
    }

    private var sourceLabel: String {
        guard let acc = store.selectedAccount ?? store.menuBarAccount else {
            return L10n.sourceNone
        }
        guard let at = acc.at else { return acc.source.label }
        let secs = max(0, Int(Date().timeIntervalSince(at)))
        let age: String
        if secs < 60 { age = L10n.now }
        else if secs < 3600 { age = L10n.ageMinutes(secs / 60) }
        else if secs < 86400 { age = L10n.ageHours(secs / 3600) }
        else { age = L10n.ageDays(secs / 86400) }
        return "\(acc.source.label) · \(age)"
    }
}

// MARK: - App Entrypoint

/// Tracks the panel window: key = open, resigned key = closed (a `.window`
/// style MenuBarExtra closes as soon as it loses focus, and `onAppear` /
/// `onDisappear` are not guaranteed to fire on every open/close).
struct PanelWindowObserver: NSViewRepresentable {
    let onOpen: () -> Void
    let onClose: () -> Void

    final class Coordinator {
        var tokens: [NSObjectProtocol] = []
        deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let center = NotificationCenter.default
            context.coordinator.tokens = [
                center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                   object: window, queue: .main) { _ in onOpen() },
                center.addObserver(forName: NSWindow.didResignKeyNotification,
                                   object: window, queue: .main) { _ in onClose() },
            ]
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MenuBarLabel: View {
    @ObservedObject var store: Store
    @ObservedObject var pulse: Pulse
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        let image = MenuIcon.image(
            state: store.headline,
            text: store.menuText,
            tint: store.menuBarTint,
            phase: pulse.phase,
            minWidth: store.isPanelOpen ? store.barWidthFloor : 0
        )
        // Plain (non-published) bookkeeping: remember the widest item while open.
        let _ = store.isPanelOpen ? (store.barWidthFloor = max(store.barWidthFloor, image.size.width)) : ()
        Image(nsImage: image)
            .renderingMode(.original)
    }
}

#if !EMBEDDED
@main
struct GeminiStandaloneApp: App {
    @StateObject private var store = Store()

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            MenuBarLabel(store: store, pulse: store.pulse)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif
