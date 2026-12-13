// Reveal.swift
//
// Focuses the window hosting a clicked session without requiring Accessibility
// (TCC) permissions — uses read-only ps/lsof only on user click.

import AppKit
import Foundation

enum Reveal {
    static func session(_ session: Session) {
        DispatchQueue.global(qos: .userInitiated).async {
            switch session.surface {
            case .ide:
                revealDesktopApp(
                    appNames: ["Antigravity IDE", "Antigravity"],
                    cwd: session.cwd
                )
            case .app:
                revealDesktopApp(
                    appNames: ["Antigravity"],
                    cwd: ""
                )
            case .cli:
                if let hostBundle = findHostAppBundle(for: session) {
                    DispatchQueue.main.async {
                        NSWorkspace.shared.openApplication(
                            at: hostBundle,
                            configuration: NSWorkspace.OpenConfiguration()
                        ) { _, _ in }
                    }
                    return
                }
                if !session.cwd.isEmpty, FileManager.default.fileExists(atPath: session.cwd) {
                    let url = URL(fileURLWithPath: session.cwd)
                    DispatchQueue.main.async {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
        }
    }

    private static func revealDesktopApp(appNames: [String], cwd: String) {
        let fm = FileManager.default
        for name in appNames {
            let appURL = URL(fileURLWithPath: "/Applications/\(name).app")
            if fm.fileExists(atPath: appURL.path) {
                if !cwd.isEmpty, fm.fileExists(atPath: cwd) {
                    let folderURL = URL(fileURLWithPath: cwd)
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(
                            [folderURL],
                            withApplicationAt: appURL,
                            configuration: NSWorkspace.OpenConfiguration()
                        ) { _, _ in }
                    }
                } else {
                    DispatchQueue.main.async {
                        NSWorkspace.shared.openApplication(
                            at: appURL,
                            configuration: NSWorkspace.OpenConfiguration()
                        ) { _, _ in }
                    }
                }
                return
            }
        }
        if !cwd.isEmpty, fm.fileExists(atPath: cwd) {
            let url = URL(fileURLWithPath: cwd)
            DispatchQueue.main.async {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    /// Walks from a running `agy` process up its parent chain to the containing `.app` bundle
    /// (Ghostty, iTerm2, Warp, WezTerm, Terminal, VS Code, Cursor, etc.).
    private static func findHostAppBundle(for session: Session) -> URL? {
        guard let psOut = Subprocess.run(
            executable: "/bin/ps",
            arguments: ["-eo", "pid=,ppid=,command="],
            timeout: 3
        ), psOut.exitCode == 0,
              let text = String(data: psOut.stdout, encoding: .utf8) else {
            return nil
        }

        var parents: [Int32: Int32] = [:]
        var commands: [Int32: String] = [:]
        var agyPids: [Int32] = []

        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3,
                  let pid = Int32(parts[0]),
                  let ppid = Int32(parts[1]) else { continue }
            let cmd = String(parts[2])
            parents[pid] = ppid
            commands[pid] = cmd
            if isAgyExecutable(cmd) {
                agyPids.append(pid)
            }
        }

        // Prefer exact conversation ID match on command line; fall back to matching cwd via lsof.
        var matchedPid: Int32?
        for pid in agyPids {
            if let cmd = commands[pid], cmd.contains(session.id) {
                matchedPid = pid
                break
            }
        }
        if matchedPid == nil, !session.cwd.isEmpty {
            for pid in agyPids {
                if processCwd(pid) == session.cwd {
                    matchedPid = pid
                    break
                }
            }
        }
        guard var cur = matchedPid else { return nil }

        for _ in 0..<12 {
            if let cmd = commands[cur], let bundle = extractAppBundlePath(from: cmd) {
                return URL(fileURLWithPath: bundle)
            }
            guard let next = parents[cur], next > 1, next != cur else { break }
            cur = next
        }
        return nil
    }

    private static func processCwd(_ pid: Int32) -> String? {
        guard let out = Subprocess.run(
            executable: "/usr/sbin/lsof",
            arguments: ["-a", "-p", "\(pid)", "-d", "cwd", "-Fn"],
            timeout: 2
        ), out.exitCode == 0,
              let text = String(data: out.stdout, encoding: .utf8) else {
            return nil
        }
        for line in text.split(separator: "\n") where line.hasPrefix("n/") {
            return String(line.dropFirst())
        }
        return nil
    }

    /// Checks whether the process command launches the `agy` binary (exact basename match).
    static func isAgyExecutable(_ command: String) -> Bool {
        let firstToken = command.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        return firstToken == "agy" || firstToken.hasSuffix("/agy")
    }

    /// Extracts and validates an existing `.app` bundle path from a process command string.
    static func extractAppBundlePath(from command: String) -> String? {
        guard let range = command.range(of: ".app/") else { return nil }
        let prefix = String(command[..<range.upperBound].dropLast()) // ends with ".app"
        guard prefix.hasPrefix("/") else { return nil }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let plistPath = prefix + "/Contents/Info.plist"
        guard fm.fileExists(atPath: prefix, isDirectory: &isDir),
              isDir.boolValue,
              fm.fileExists(atPath: plistPath) else {
            return nil
        }
        return prefix
    }
}
