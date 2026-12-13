import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GrokQuotaCard: View {
    let state: GrokQuotaState

    var body: some View {
        Card {
            HStack {
                Text(state.reading?.accountName ?? (state.reading == nil ? "Usage limits" : "Grok Build"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let plan = state.reading?.plan {
                    Text(plan).font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if state.reading != nil {
                    Text("CLI")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.16)))
                        .foregroundStyle(.secondary)
                }
            }
            switch state {
            case .available(let quota):
                Text(GrokBuildModel.names).font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .help("These models draw from the same plan quota.")
                limitBar(quota)
            case .loading:
                status("Checking plan quota…")
            case .cliMissing:
                status("Install the Grok Build CLI to show your plan quota.")
            case .signInRequired:
                status("Run grok login in Terminal, then refresh.")
            case .unavailable:
                status("The Grok Build CLI could not read your plan quota.")
            }
        }
    }

    private func limitBar(_ quota: GrokQuota) -> some View {
        let color: Color = quota.usedPercent >= 85 ? .red : quota.usedPercent >= 60 ? .orange : .green
        let fill = min(quota.usedPercent / 100, 1)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(quota.period == "weekly" ? "Weekly (7d)" : quota.title)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(quota.formattedPercent)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(color)
            }
            GeometryReader { area in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(color).frame(width: area.size.width * fill)
                }
            }
            .frame(height: 5)
            .accessibilityHidden(true)
            if let reset = quota.resetsAt {
                Text("resets \(reset, style: .relative)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help(reset.formatted(date: .abbreviated, time: .shortened))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func status(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct UsageCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared

    var body: some View {
        let history = store.usage?.report(for: settings.usagePeriod, scope: settings.usageModelScope)
        Card {
            HStack {
                Text(history?.total.reportedCost == nil ? "Tokens" : "Cost & tokens")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if history != nil {
                    Picker("Usage period", selection: $settings.usagePeriod) {
                        ForEach(UsagePeriod.allCases) { period in
                            Text(period.title).tag(period)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.mini)
                    .frame(width: 132)
                }
            }

            if let usage = store.usage, let history {
                report(history, timeZone: usage.timeZone)
                if usage.skippedRows > 0 {
                    Text("\(usage.skippedRows) unreadable rows skipped.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button("Import usage history…") { selectCursorUsageFile(for: store) }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(store.isImportingUsage)
            }

            if store.isImportingUsage {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Importing usage")
            }
            if let message = store.usageError {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

        }
        .help(importDateRange)
    }

    @ViewBuilder
    private func report(_ report: UsageReport, timeZone: TimeZone) -> some View {
        let total = report.total
        if total.events == 0 {
            Text(settings.usageModelScope == .featured
                 ? "No Grok 4.7 or Composer 2.5 usage in this period."
                 : "No imported usage in this period.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let cost = total.reportedCost {
                    Text(UsageFormat.dollars(cost))
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .help("Reported cost for \(total.costEntries) of \(total.events) entries")
                    Text("· \(UsageFormat.tokens(total.tokens)) tokens")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(UsageFormat.tokens(total.tokens))
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .help(total.tokens.formatted() + " tokens")
                    Text("tokens").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            if report.daily.count > 1 {
                sparkline(report, timeZone: timeZone)
            }
            if total.costEntries < total.events {
                Text(total.costEntries == 0
                     ? "No numeric costs in this period’s export."
                     : "Reported cost covers \(total.costEntries) of \(total.events) entries.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            breakdown("By project", entries: report.projects, total: total)
            breakdown("By model", entries: report.models, total: total)
        }
    }

    @ViewBuilder
    private func sparkline(_ report: UsageReport, timeZone: TimeZone) -> some View {
        let days = report.daily
        let showCosts = report.total.costEntries == report.total.events && (report.total.reportedCost ?? 0) > 0
        let values = days.map { day in
            showCosts ? NSDecimalNumber(decimal: day.total.reportedCost ?? 0).doubleValue : Double(day.total.tokens)
        }
        let dateFormat = Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day()
        if let peak = values.max(), peak > 0 {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(days.indices, id: \.self) { index in
                    let day = days[index]
                    let metric = showCosts ? UsageFormat.dollars(day.total.reportedCost ?? 0)
                                           : "\(day.total.tokens.formatted()) tokens"
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(index == days.count - 1 ? Color.accentColor : Color.secondary.opacity(0.42))
                        .frame(height: max(1, 26 * values[index] / peak))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .contentShape(Rectangle())
                        .help("\(day.date.formatted(dateFormat)) · \(metric)")
                }
            }
            .frame(height: 26)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func breakdown(_ title: String, entries: [(name: String, total: UsageTotal)], total: UsageTotal) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.tertiary)
                ForEach(entries.prefix(5), id: \.name) { entry in
                    let share = min(Double(entry.total.tokens) / Double(max(total.tokens, 1)), 1)
                    HStack(spacing: 6) {
                        Text(entry.name).lineLimit(1).truncationMode(.middle)
                            .help(entry.name)
                        Spacer(minLength: 4)
                        Text(UsageFormat.tokens(entry.total.tokens))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help(entry.total.tokens.formatted() + " tokens")
                        if total.reportedCost != nil {
                            Text(entry.total.reportedCost.map(UsageFormat.dollars) ?? "—")
                                .monospacedDigit()
                                .frame(minWidth: 48, alignment: .trailing)
                        }
                    }
                    .font(.caption)
                    .padding(.vertical, 1)
                    .background(alignment: .leading) {
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.accentColor.opacity(0.13))
                                .frame(width: geometry.size.width * share)
                        }
                    }
                }
                if entries.count > 5 {
                    Text("+ \(entries.count - 5) more").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var importDateRange: String {
        guard let usage = store.usage, let first = usage.firstDay, let last = usage.lastDay else {
            return "Usage exported from Cursor"
        }
        let date = Date.FormatStyle(timeZone: usage.timeZone).month(.abbreviated).day().year()
        return "Export entries \(first.formatted(date)) – \(last.formatted(date))"
    }
}

func selectCursorUsageFile(for store: Store) {
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.commaSeparatedText]
    picker.message = "Select a CSV exported from the Cursor Usage dashboard."
    picker.prompt = "Import"
    picker.begin { response in
        if response == .OK, let url = picker.url { store.importUsage(from: url) }
    }
}
