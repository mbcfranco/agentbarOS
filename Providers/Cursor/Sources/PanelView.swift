// PanelView.swift
//
// The Cursor tab of AIStatus shows plan quota, local token usage, and live agent sessions.

import AppKit
import SwiftUI

enum L10n {
    static let appTitle = "Cursor"
    static let refresh = "Refresh"
    static let sessionsTitle = "Sessions"
    static let noSessions = "No active sessions."
    static let menuBar = "Menu bar"
    static let animateIcon = "Animate icon"
    static let quit = "Quit"
    static func revealHelp(_ cwd: String) -> String {
        cwd.isEmpty ? "Open Cursor" : "Open \(cwd) in Cursor"
    }
}

// MARK: - Small building blocks (matching GeminiStatus)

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

struct SurfaceBadge: View {
    let label: String

    var body: some View {
        Text(label)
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

// MARK: - Sessions

struct SessionRow: View {
    let session: Session
    let now: Date
    @State private var hovering = false

    private var modelLabel: String? {
        CursorModel.sessionDisplayName(for: session.model)
    }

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
                        SurfaceBadge(label: "IDE")
                        if session.title != nil, !session.project.isEmpty {
                            Text(session.project)
                        }
                        if let model = modelLabel {
                            Text(model).help(session.model)
                        }
                        if let ctx = session.contextPct {
                            Text("ctx \(ctx)%")
                        }
                        Text(session.label.isEmpty ? session.state.title : session.label)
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
    var compact: Bool = false
    @ObservedObject private var settings = Settings.shared
    @State private var dragOrigin: Double?

    var body: some View {
        let list = store.sessions
        Card {
            CardTitle(text: L10n.sessionsTitle, trailing: list.isEmpty ? nil : "\(list.count)")
            if list.isEmpty {
                Text(L10n.noSessions)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if compact {
                TimelineView(.periodic(from: Date(), by: 30)) { context in
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(list) { s in
                            SessionRow(session: s, now: context.date)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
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
    private let fillHeight: Bool
    @ObservedObject private var settings = Settings.shared
    @State private var refreshSpin: Double = 0
    @State private var pillHover = false

    public init(store: Store, width: CGFloat = 306, fillHeight: Bool = false) {
        self.store = store
        self.width = width
        self.fillHeight = fillHeight
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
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
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 8) {
            GrokQuotaCard(state: store.grokQuota)
            UsageCard(store: store)
            SessionsCard(store: store, compact: fillHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        .frame(height: 20)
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
        let rawName = quota?.accountName ?? "Cursor"
        let displayName = rawName.count > 13 ? String(rawName.prefix(12)) + "…" : rawName
        return HStack(spacing: 5) {
            Circle()
                .fill(quota == nil ? Color.secondary.opacity(0.45) : Color.green)
                .frame(width: 6, height: 6)
            Menu {
                Section("Models") {
                    ForEach(UsageModelScope.allCases) { scope in
                        Button { settings.usageModelScope = scope } label: {
                            if scope == settings.usageModelScope {
                                Label(scope.title, systemImage: "checkmark")
                            } else {
                                Text(scope.title)
                            }
                        }
                    }
                }
            } label: {
                Text(displayName)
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
        .help(rawName)
    }

    private var menuBarConfigMenu: some View {
        Menu {
            Section("Display") {
                ForEach(UsageBarMode.allCases) { mode in
                    Button { settings.usageBarMode = mode } label: {
                        if mode == settings.usageBarMode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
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
