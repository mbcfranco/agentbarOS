// Windows.swift
//
// agentbarOS is a menu bar app (LSUIElement): it has no Dock icon and no main
// window. Onboarding and Settings are plain NSWindows hosting SwiftUI; the app
// is activated so they come to the front. A closed window is released (with
// its models), so the next open starts fresh.

import AppKit
import SwiftUI

@MainActor
final class AppWindows: NSObject, NSWindowDelegate {
    static let shared = AppWindows()

    private enum Key: String { case onboarding, settings }
    private var windows: [String: NSWindow] = [:]

    /// The menu bar panel stays open on top of a window it opened unless it
    /// is told to close; native status menus always dismiss first.
    private func dismissPanel() {
        for w in NSApp.windows where w.className.contains("MenuBarExtra") && w.isVisible {
            w.close()
        }
    }

    func showOnboarding() {
        dismissPanel()
        show(.onboarding, title: "Welcome to agentbarOS") {
            OnboardingView(model: OnboardingModel(hub: .shared))
        }
    }

    func closeOnboarding() { windows[Key.onboarding.rawValue]?.close() }

    /// Native Settings layout: tabs as toolbar items, the window resizing to
    /// each tab (an NSTabViewController with `.toolbar` style, as System
    /// Settings-era apps still do for their own preferences).
    func showSettings() {
        dismissPanel()
        NSApp.activate(ignoringOtherApps: true)
        if let w = windows[Key.settings.rawValue] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let model = SettingsModel()
        let tabs = SettingsTabsController()
        tabs.tabStyle = .toolbar
        for tab in SettingsTab.allCases {
            let host = NSHostingController(rootView: tab.view(hub: .shared, model: model)
                .frame(width: tab.size.width, height: tab.size.height))
            host.title = tab.title
            host.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        windows[Key.settings.rawValue] = w
        w.makeKeyAndOrderFront(nil)
    }

    private func show<V: View>(_ key: Key, title: String, content: () -> V) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = windows[key.rawValue] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: content())
        let w = NSWindow(contentViewController: host)
        w.title = title
        w.styleMask = [.titled, .closable, .miniaturizable]
        // The assistant's header already says the title; native assistants
        // leave the title bar empty.
        if key == .onboarding { w.titleVisibility = .hidden }
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        windows[key.rawValue] = w
        w.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        for (k, v) in windows where v === w {
            windows[k] = nil
        }
    }
}

/// Keeps the window title on the selected tab's name, like native Settings.
final class SettingsTabsController: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        view.window?.title = item?.label ?? "Settings"
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.title = tabViewItems[selectedTabViewItemIndex].label
    }
}
