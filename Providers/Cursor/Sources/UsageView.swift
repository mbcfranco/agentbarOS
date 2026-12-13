import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GrokQuotaCard: View {
    let state: GrokQuotaState

    var body: some View {
        Card {
            HStack {
                Text(state.reading?.title ?? "Plan quota").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Link("Grok Build", destination: K.grokUsageDashboard)
                    .font(.caption2)
                    .help("Open the Grok usage dashboard")
            }
            switch state {
            case .available(let quota):
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(quota.formattedPercent)
                        .font(.title3.monospacedDigit().weight(.semibold))
                    Text("used").font(.caption2).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let reset = quota.resetsAt {
                        Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: min(quota.usedPercent, 100), total: 100)
                    .progressViewStyle(.linear)
                    .tint(quota.usedPercent >= 85 ? .red : quota.usedPercent >= 60 ? .orange : .accentColor)
                    .accessibilityLabel("Grok Build plan quota")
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
        Card {
            HStack {
                Text("Usage history").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if store.usage != nil {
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

            if let usage = store.usage {
                report(usage.report(for: settings.usagePeriod), timeZone: usage.timeZone)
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
            Text("No imported usage in this period.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(UsageFormat.tokens(total.tokens))
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .help(total.tokens.formatted() + " tokens")
                Text("tokens").font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let cost = total.reportedCost {
                    Text(UsageFormat.dollars(cost) + " reported")
                        .font(.caption.monospacedDigit())
                        .help("Reported cost for \(total.costEntries) of \(total.events) entries")
                }
            }
            if report.daily.count > 1, total.tokens > 0 {
                sparkline(report.daily, timeZone: timeZone)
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

    private func sparkline(_ days: [(date: Date, total: UsageTotal)], timeZone: TimeZone) -> some View {
        let peak = Double(max(days.map { $0.total.tokens }.max() ?? 0, 1))
        let dateFormat = Date.FormatStyle(timeZone: timeZone).month(.abbreviated).day()
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(days.indices, id: \.self) { index in
                let day = days[index]
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(index == days.count - 1 ? Color.accentColor : Color.secondary.opacity(0.42))
                    .frame(height: max(1, 23 * Double(day.total.tokens) / peak))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .help("\(day.date.formatted(dateFormat)) · \(day.total.tokens.formatted()) tokens")
            }
        }
        .frame(height: 23)
        .accessibilityHidden(true)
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
