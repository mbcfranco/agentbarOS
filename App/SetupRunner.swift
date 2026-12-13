// SetupRunner.swift
//
// Runs a provider's setup.py (docs/ARCHITECTURE.md, section 2) and decodes
// its one JSON object:
//
//   /usr/bin/python3 -B <Resources>/Providers/<Name>/setup.py <command>
//
// Off the main thread, 20 s timeout, HOME inherited from the app's
// environment. A missing setup.py is not an error: the provider is reported
// as unavailable. Plain Foundation, so the unit tests compile it alone.

import Foundation

enum SetupCommand: String, CaseIterable {
    case detect, status, plan, install, uninstall
}

/// One file agentbarOS manages for a provider (`status` items).
struct SetupItem: Decodable, Equatable, Identifiable {
    var path: String
    var description: String
    /// ok, missing, outdated or foreign (a user's own hook / statusLine).
    var state: String

    var id: String { path + "|" + description }
    var isForeign: Bool { state == "foreign" }
    /// Something agentbarOS added and `uninstall` would remove.
    var isOurs: Bool { state == "ok" || state == "outdated" }
}

/// One change `plan` / `install` / `uninstall` reports.
struct SetupChange: Decodable, Equatable, Identifiable {
    var path: String
    var action: String
    var description: String

    var id: String { path + "|" + action + "|" + description }
}

/// Any setup.py answer. Fields a command does not return stay nil.
struct SetupResult: Decodable, Equatable {
    var ok: Bool
    var error: String?
    // detect
    var installed: Bool?
    var path: String?
    var note: String?
    // status
    var configured: Bool?
    var items: [SetupItem]?
    // plan / install / uninstall
    var changes: [SetupChange]?
    var backups: [String]?
    /// Set by the runner (not by setup.py): no setup.py in this build.
    var unavailable = false

    enum CodingKeys: String, CodingKey {
        case ok, error, installed, path, note, configured, items, changes, backups
    }

    init(ok: Bool, error: String? = nil, installed: Bool? = nil, path: String? = nil,
         note: String? = nil, configured: Bool? = nil, items: [SetupItem]? = nil,
         changes: [SetupChange]? = nil, backups: [String]? = nil, unavailable: Bool = false) {
        self.ok = ok; self.error = error; self.installed = installed; self.path = path
        self.note = note; self.configured = configured; self.items = items
        self.changes = changes; self.backups = backups; self.unavailable = unavailable
    }

    static func failure(_ message: String) -> SetupResult { SetupResult(ok: false, error: message) }
    static let notAvailable = SetupResult(ok: false, error: "Setup is not available for this provider in this build.",
                                          unavailable: true)
}

enum SetupRunner {
    static let python = "/usr/bin/python3"
    static let timeout: TimeInterval = 20

    /// Where the bundle keeps Providers/<Name>/ (overridable for tests).
    static var resourcesURL: URL? = Bundle.main.resourceURL

    static func scriptURL(for id: ProviderID, resources: URL? = resourcesURL) -> URL? {
        resources?.appendingPathComponent("Providers/\(id.folderName)/setup.py")
    }

    static func isAvailable(_ id: ProviderID, resources: URL? = resourcesURL) -> Bool {
        guard let url = scriptURL(for: id, resources: resources) else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    /// Turns setup.py's stdout + exit code into a result. Pure, unit tested.
    static func decode(stdout: Data, exitCode: Int32, stderr: String = "") -> SetupResult {
        let text = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // The contract is exactly one JSON object; tolerate stray lines before it.
        let jsonText = text.hasPrefix("{") ? text
            : (text.range(of: "\n{").map { String(text[text.index(after: $0.lowerBound)...]) } ?? text)
        if let data = jsonText.data(using: .utf8),
           var result = try? JSONDecoder().decode(SetupResult.self, from: data) {
            if exitCode != 0 && result.ok {
                result.ok = false
                result.error = result.error ?? "setup.py exited with code \(exitCode)."
            }
            if !result.ok && (result.error ?? "").isEmpty {
                result.error = "setup.py reported a failure without a message."
            }
            return result
        }
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = "setup.py returned no valid JSON (exit code \(exitCode))."
        if !detail.isEmpty { message += "\n" + String(detail.suffix(600)) }
        return .failure(message)
    }

    /// Runs the command synchronously. Never call on the main thread.
    static func runSync(_ id: ProviderID, _ command: SetupCommand,
                        resources: URL? = resourcesURL,
                        environment: [String: String]? = nil,
                        timeout: TimeInterval = timeout) -> SetupResult {
        guard let script = scriptURL(for: id, resources: resources),
              FileManager.default.isReadableFile(atPath: script.path) else {
            return .notAvailable
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        // -B: no __pycache__ inside the signed app bundle.
        proc.arguments = ["-B", script.path, command.rawValue]
        proc.currentDirectoryURL = script.deletingLastPathComponent()
        var env = environment ?? ProcessInfo.processInfo.environment // HOME inherited
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        proc.environment = env
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = FileHandle.nullDevice

        // Read both pipes while the process runs, so a chatty script never
        // blocks on a full pipe.
        let group = DispatchGroup()
        var outData = Data(), errData = Data()
        let readers = DispatchQueue(label: "aistatus.setup.read", attributes: .concurrent)
        group.enter()
        readers.async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        readers.async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do {
            try proc.run()
        } catch {
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            return .failure("Could not run \(python): \(error.localizedDescription)")
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = done.wait(timeout: .now() + 2)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 2)
            return .failure("setup.py \(command.rawValue) timed out after \(Int(timeout)) s.")
        }
        _ = group.wait(timeout: .now() + 5)
        return decode(stdout: outData, exitCode: proc.terminationStatus,
                      stderr: String(decoding: errData, as: UTF8.self))
    }

    /// Runs the command on a background queue.
    static func run(_ id: ProviderID, _ command: SetupCommand) async -> SetupResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runSync(id, command))
            }
        }
    }
}
