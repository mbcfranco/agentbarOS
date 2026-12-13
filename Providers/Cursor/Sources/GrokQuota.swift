import Darwin
import Foundation

struct GrokQuota: Equatable {
    let period: String?
    let usedPercent: Double
    let resetsAt: Date?
    var plan: String?
    var accountName: String?
    var measuredAt = Date()

    var title: String {
        switch period {
        case "weekly": return "Weekly quota"
        case "monthly": return "Monthly quota"
        case "daily": return "Daily quota"
        default: return "Plan quota"
        }
    }

    var formattedPercent: String {
        (usedPercent / 100).formatted(.percent.precision(.fractionLength(0...1)))
    }

    private struct Response: Decodable {
        let status: String
        let period: String?
        let usedPercent: Double
        let resetsAt: String?
        let plan: String?
    }

    static func parse(_ data: Data, now: Date = Date()) -> GrokQuota? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.status == "ok", response.usedPercent.isFinite,
              (0...10_000).contains(response.usedPercent) else { return nil }
        let reset = Parse.date(response.resetsAt)
        if let reset, reset <= now { return nil }
        let plan = response.plan?.trimmingCharacters(in: .whitespacesAndNewlines)
        return GrokQuota(period: response.period, usedPercent: response.usedPercent, resetsAt: reset,
                         plan: plan?.isEmpty == false ? plan : nil, measuredAt: now)
    }
}

enum GrokQuotaState: Equatable {
    case loading, available(GrokQuota), cliMissing, signInRequired, unavailable

    var reading: GrokQuota? {
        guard case .available(let quota) = self else { return nil }
        return quota
    }
}

enum GrokQuotaClient {
    private struct AccountResponse: Decodable {
        struct User: Decodable {
            let email: String?
            let firstName: String?
        }

        let isAuthenticated: Bool
        let userInfo: User?

        var displayName: String? {
            guard isAuthenticated, let userInfo else { return nil }
            if let email = userInfo.email {
                let parts = email.split(separator: "@")
                if parts.count == 2, !parts[0].isEmpty { return String(parts[0]) }
            }
            let name = userInfo.firstName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return name?.isEmpty == false ? name : nil
        }
    }

    private struct CommandResult {
        let status: Int32
        let output: Data
        let errors: Data
    }

    static func findCLI() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let searchPath = (environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
        let fallback = [
            K.home.appendingPathComponent(".local/bin", isDirectory: true),
            K.home.appendingPathComponent(".grok/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
        ]
        return (searchPath + fallback).lazy.map { $0.appendingPathComponent("grok") }
            .first { url in
                FileManager.default.isExecutableFile(atPath: url.path)
                    && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
            }
    }

    static func fetch(from executable: URL?, timeout: TimeInterval = 20) -> GrokQuotaState {
        guard let executable else { return .cliMissing }
        guard let result = run(executable, ["usage", "--json"], timeout: timeout) else { return .unavailable }
        if result.status == 0, var quota = GrokQuota.parse(result.output) {
            if let account = run(executable, ["whoami", "--format", "json"], timeout: min(timeout, 4)),
               account.status == 0 {
                quota.accountName = (try? JSONDecoder().decode(AccountResponse.self, from: account.output))?.displayName
            }
            return .available(quota)
        }
        let message = String(decoding: result.output + result.errors, as: UTF8.self).lowercased()
        if message.contains("not signed in") || message.contains("not logged in") || message.contains("grok login") {
            return .signInRequired
        }
        return .unavailable
    }

    private static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) -> CommandResult? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            return nil
        }

        return CommandResult(status: process.terminationStatus, output: readResponse(output.fileHandleForReading),
                             errors: readResponse(errors.fileHandleForReading))
    }

    private static func readResponse(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        return count > 0 ? Data(buffer.prefix(count)) : Data()
    }
}
