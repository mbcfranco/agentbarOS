// SetupViews.swift
//
// Building blocks shared by Onboarding and Settings > Tools: the current
// setup state, the exact plan (file + what changes), and the outcome of an
// install / uninstall with its backups. Errors are shown as they came.

import SwiftUI

/// Rounded box in the same style as the provider panels' cards.
struct SetupCard<Content: View>: View {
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

/// A file path, small and selectable.
struct PathText: View {
    let path: String
    var body: some View {
        Text(path)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(2)
            .truncationMode(.middle)
    }
}

/// `status` items: what is set up, missing, outdated or the user's own.
struct StatusItemsView: View {
    let items: [SetupItem]

    private func badge(_ state: String) -> (String, Color, String) {
        switch state {
        case "ok":       return ("checkmark.circle.fill", .green, "Set up")
        case "missing":  return ("circle", .secondary, "Missing")
        case "outdated": return ("arrow.triangle.2.circlepath", .orange, "Outdated")
        case "foreign":  return ("person.crop.circle", .blue, "Yours, left untouched")
        default:         return ("questionmark.circle", .secondary, state)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(items) { item in
                let (icon, color, label) = badge(item.state)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: icon).foregroundStyle(color).font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(item.description) — \(label)").font(.caption)
                        PathText(path: item.path)
                    }
                }
            }
        }
    }
}

/// `plan` / `install` / `uninstall` changes.
struct ChangesView: View {
    let changes: [SetupChange]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(changes) { c in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(c.action)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.16)))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.description).font(.caption)
                        PathText(path: c.path)
                    }
                }
            }
        }
    }
}

/// A setup.py error, in plain words.
struct ErrorText: View {
    let message: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Outcome of the last install / uninstall: what changed and where the
/// backups are.
struct ActionResultView: View {
    let action: SetupActionResult

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if action.result.ok {
                Label(action.command == .install ? "Set up done." : "Hooks removed.",
                      systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                let changes = action.result.changes ?? []
                if changes.isEmpty {
                    Text("Nothing needed to change.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ChangesView(changes: changes)
                }
                let backups = action.result.backups ?? []
                if !backups.isEmpty {
                    Text("Backups").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(backups, id: \.self) { PathText(path: $0) }
                }
            } else {
                ErrorText(message: action.result.error ?? "Something went wrong.")
            }
        }
    }
}

/// Current state + the exact plan, before anything is written.
struct PlanDetailsView: View {
    @ObservedObject var setup: ProviderSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !setup.available {
                Text("This build does not include the setup script for \(setup.id.displayName).")
                    .font(.caption).foregroundStyle(.secondary)
            } else if setup.status == nil || setup.plan == nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Reading the current setup…").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                if let s = setup.status {
                    if !s.ok {
                        ErrorText(message: s.error ?? "Could not read the setup state.")
                    } else if let items = s.items, !items.isEmpty {
                        Text("Current state").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        StatusItemsView(items: items)
                    }
                }
                if let p = setup.plan {
                    if !p.ok {
                        ErrorText(message: p.error ?? "Could not prepare the plan.")
                    } else if setup.plannedChanges.isEmpty {
                        Text("Nothing to change: already set up.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Set up will make these changes")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ChangesView(changes: setup.plannedChanges)
                        Text("Each file is backed up before it is changed.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let a = setup.lastAction {
                Divider()
                ActionResultView(action: a)
            }
        }
    }
}
