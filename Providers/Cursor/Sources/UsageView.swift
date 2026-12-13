import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GrokQuotaCard: View {
    let state: GrokQuotaState

    var body: some View {
        Card {
            HStack {
                Text("Usage limits").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Link("Dashboard", destination: K.grokUsageDashboard)
                    .font(.caption2)
                    .help("Open the Grok usage dashboard")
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
                Text(quota.title).font(.caption).foregroundStyle(.secondary)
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
                Text("Resets in \(reset, style: .relative)")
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
                Text(history?.total.reportedCost == nil ? "Token history" : "Cost & tokens")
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
                Picker("Models", selection: $settings.usageModelScope) {
                    ForEach(UsageModelScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                report(history, timeZone: usage.timeZone)
                importDetails(usage)
            } else {
                Text("Export a CSV from Cursor’s Usage dashboard to see tokens and any reported costs here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let message = store.usageError {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Link("Open dashboard", destination: K.usageDashboard)
                Spacer()
                if store.isImportingUsage {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Importing usage")
                }
                Button(store.usage == nil ? "Import CSV…" : "Replace CSV…", action: selectFile)
                    .disabled(store.isImportingUsage)
            }
            .font(.caption)
        }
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
            models(report)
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

    private func models(_ report: UsageReport) -> some View {
        let peak = Double(max(report.models.first?.total.tokens ?? 0, 1))
        return VStack(alignment: .leading, spacing: 2) {
            Text("By model").font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(report.models, id: \.name) { model in
                        let share = Double(model.total.tokens) / peak
                        HStack(spacing: 6) {
                            Text(model.name).lineLimit(1).truncationMode(.middle)
                                .help(model.name)
                            Spacer(minLength: 4)
                            Text(UsageFormat.tokens(model.total.tokens))
                                .monospacedDigit()
                                .help(model.total.tokens.formatted() + " tokens")
                            if report.total.reportedCost != nil {
                                Text(model.total.reportedCost.map(UsageFormat.dollars) ?? "—")
                                    .monospacedDigit()
                                    .frame(minWidth: 48, alignment: .trailing)
                            }
                        }
                        .font(.caption)
                        .padding(.horizontal, 4)
                        .frame(height: 18)
                        .background(alignment: .leading) {
                            GeometryReader { geometry in
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.accentColor.opacity(0.12))
                                    .frame(width: geometry.size.width * share)
                            }
                        }
                    }
                }
            }
            .frame(height: CGFloat(min(report.models.count, 5) * 20 - 2))
        }
    }

    private func importDetails(_ usage: UsageImport) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let first = usage.firstDay, let last = usage.lastDay {
                let date = Date.FormatStyle(timeZone: usage.timeZone).month(.abbreviated).day().year()
                Text("Export entries: \(first.formatted(date)) – \(last.formatted(date))")
            }
            if usage.skippedRows > 0 {
                Text("\(usage.skippedRows) unreadable rows skipped.")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .help("Imported \(usage.importedAt.formatted(date: .abbreviated, time: .shortened))")
    }

    private func selectFile() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.commaSeparatedText]
        picker.message = "Select a CSV exported from the Cursor Usage dashboard."
        picker.prompt = "Import"
        picker.begin { response in
            if response == .OK, let url = picker.url { store.importUsage(from: url) }
        }
    }
}
