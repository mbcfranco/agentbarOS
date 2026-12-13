import AppKit
import SwiftUI

struct GrokQuotaCard: View {
    let state: GrokQuotaState

    var body: some View {
        Card {
            HStack(spacing: 5) {
                Text(state.reading?.accountName ?? (state.reading == nil ? "Usage limits" : "Grok Build"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let plan = state.reading?.plan {
                    Text(plan)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if state.reading != nil {
                    SurfaceBadge(label: "CLI")
                }
            }
            .frame(height: 20)

            switch state {
            case .available(let quota):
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
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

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

struct UsageCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @State private var hoveredBar: Int?

    private func hoveredSummary(for report: UsageReport) -> String? {
        guard let i = hoveredBar, i >= 0, i < report.daily.count else { return nil }
        let entry = report.daily[i]
        return "\(UsageFormat.shortDay(entry.date)) · \(UsageFormat.tokens(entry.tokens)) tok"
    }

    var body: some View {
        let _ = store.usageTick
        let report = store.usageStore.report(for: settings.usagePeriod, scope: settings.usageModelScope)

        Card {
            HStack {
                Text("Tokens")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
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

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(UsageFormat.tokens(report.totalTokens))
                    .font(.title3.monospacedDigit().weight(.semibold))
                Text("tokens")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let detail = hoveredSummary(for: report) {
                    Text(detail)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.1), value: hoveredBar)

            if report.daily.count > 1 {
                Sparkline(values: report.daily.map { Double($0.tokens) }, hoveredIndex: $hoveredBar)
            }

            breakdown("By project", entries: report.projects, totalTokens: report.totalTokens)
            breakdown("By model", entries: report.models, totalTokens: report.totalTokens)

            if !store.usageStore.scanned {
                Text("Scanning local usage…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if report.totalTokens == 0 {
                Text(settings.usageModelScope == .featured
                     ? "No Grok 4.7 or Composer usage in this period."
                     : "No usage in this period.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: settings.usagePeriod) { _ in hoveredBar = nil }
        .onChange(of: settings.usageModelScope) { _ in hoveredBar = nil }
    }

    @ViewBuilder
    private func breakdown(_ title: String, entries: [(name: String, tokens: Int64)], totalTokens: Int64) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(.tertiary)
                ForEach(entries.prefix(5), id: \.name) { entry in
                    let share = totalTokens > 0 ? min(Double(entry.tokens) / Double(totalTokens), 1) : 0
                    HStack(spacing: 6) {
                        Text(entry.name)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(entry.name)
                        Spacer(minLength: 4)
                        Text(UsageFormat.tokens(entry.tokens))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help(entry.tokens.formatted() + " tokens")
                    }
                    .padding(.vertical, 1)
                    .background(alignment: .leading) {
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.accentColor.opacity(0.13))
                                .frame(width: geometry.size.width * CGFloat(share))
                        }
                    }
                }
                if entries.count > 5 {
                    Text("+ \(entries.count - 5) more")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}
