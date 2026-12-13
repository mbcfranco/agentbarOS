// PanelView.swift
//
// The Cursor tab of AIStatus shows imported usage alongside live agent sessions.

import AppKit
import SwiftUI

enum L10n {
    static let appTitle = "Cursor"
    static let refresh = "Refresh"
    static let sessionsTitle = "Sessions"
    static let noSessions = "No recent Cursor agent sessions."
    static let noSessionsHint = "They show up here after your next prompt in Cursor's agent."
    static let menuBar = "Menu bar"
    static let animateIcon = "Animate icon"
    static let quit = "Quit"
    static func revealHelp(_ cwd: String) -> String {
        cwd.isEmpty ? "Open Cursor" : "Open \(cwd) in Cursor"
    }
}

// MARK: - Small building blocks (same look as the other providers)

private func setPointer(_ inside: Bool) {
    (inside ? NSCursor.pointingHand : NSCursor.arrow).set()
}

struct HoverButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 5

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, cornerRadius: cornerRadius)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        @State private var hovering = false

        var body: some View {
            let fill = configuration.isPressed ? 0.16 : (hovering ? 0.09 : 0)
            configuration.label
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(fill))
                )
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

struct HoverHighlight: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.09 : 0))
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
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

// MARK: - Sessions

struct SessionRow: View {
    let session: Session
    let now: Date
    @State private var hovering = false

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
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text(session.label.isEmpty ? session.state.title : session.label)
                        if !session.model.isEmpty {
                            Text(GrokBuildModel(modelID: session.model)?.rawValue ?? session.model)
                                .help(session.model)
                        }
                        Text(relativeAge(session.updatedAt, now: now))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                if hovering {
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
                    .fill(hovering ? Color.primary.opacity(0.07) : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            setPointer(inside)
        }
        .help(L10n.revealHelp(session.cwd))
    }
}

struct SessionsCard: View {
    @ObservedObject var store: Store
    @ObservedObject private var settings = Settings.shared
    @State private var dragOrigin: Double?

    var body: some View {
        let list = store.sessions
        Card {
            CardTitle(text: L10n.sessionsTitle, trailing: list.isEmpty ? nil : "\(list.count)")
            if list.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.noSessions)
                    Text(L10n.noSessionsHint)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                // Relative times stay right while the panel is open.
                TimelineView(.periodic(from: Date(), by: 30)) { context in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(list) { s in
                                SessionRow(session: s, now: context.date)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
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

// MARK: - Main panel

public struct PanelView: View {
    @ObservedObject var store: Store
    private let width: CGFloat
    @ObservedObject private var settings = Settings.shared
    @State private var refreshSpin: Double = 0

    public init(store: Store, width: CGFloat = 306) {
        self.store = store
        self.width = width
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            GrokQuotaCard(state: store.grokQuota)
            UsageCard(store: store)
            SessionsCard(store: store)
            footer
        }
        .padding(12)
        .frame(width: width)
        .onAppear { store.panelDidOpen() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(nsImage: MenuIcon.image(state: .idle, tint: .labelColor, phase: 0))
                .renderingMode(.original)
                .accessibilityHidden(true)
            Text(L10n.appTitle)
                .font(.headline)
                .foregroundStyle(.primary)
            Spacer()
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
            if let quota = store.grokQuota.reading {
                TimelineView(.periodic(from: quota.measuredAt, by: 30)) { context in
                    Text("grok CLI · \(relativeAge(quota.measuredAt, now: context.date))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 10) {
                accountMenu
                Divider().frame(height: 12)
                menuBarConfigMenu
                Spacer(minLength: 6)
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

    private var accountMenu: some View {
        let quota = store.grokQuota.reading
        let name = quota?.accountName ?? "Cursor"
        return Menu {
            Picker("Models", selection: $settings.usageModelScope) {
                ForEach(UsageModelScope.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            }
            Divider()
            Button(store.usage == nil ? "Import CSV…" : "Replace CSV…") {
                selectCursorUsageFile(for: store)
            }
            .disabled(store.isImportingUsage)
            Link("Open Cursor usage", destination: K.usageDashboard)
            Link("Open Grok Build limits", destination: K.grokUsageDashboard)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(quota == nil ? Color.secondary.opacity(0.45) : Color.green)
                    .frame(width: 6, height: 6)
                Text(name).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 84)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false))
        .help("Account, model filter and usage import")
    }

    private var menuBarConfigMenu: some View {
        Menu {
            Picker("Display", selection: $settings.usageBarMode) {
                ForEach(UsageBarMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Divider()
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
        .modifier(HoverHighlight())
    }
}
