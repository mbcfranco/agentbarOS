// Windows.swift
//
// AIStatus is a menu bar app (LSUIElement): it has no Dock icon and no main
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

    func showOnboarding() {
        show(.onboarding, title: "Welcome to AIStatus") {
            OnboardingView(model: OnboardingModel(hub: .shared))
        }
    }

    func closeOnboarding() { windows[Key.onboarding.rawValue]?.close() }

    func showSettings() {
        show(.settings, title: "AIStatus Settings") {
            SettingsView(hub: .shared)
        }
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
