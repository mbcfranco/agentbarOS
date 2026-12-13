import Darwin
import Foundation

struct GrokQuota: Equatable {
    let period: String?
    let usedPercent: Double
    let resetsAt: Date?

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
    }

    static func parse(_ data: Data, now: Date = Date()) -> GrokQuota? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.status == "ok", response.usedPercent.isFinite,
              response.usedPercent >= 0 else { return nil }
        let reset = Parse.date(response.resetsAt)
        if let reset, reset <= now { return nil }
        return GrokQuota(period: response.period, usedPercent: response.usedPercent, resetsAt: reset)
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
        let process = Process()
        process.executableURL = executable
        process.arguments = ["usage", "--json"]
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
            return .unavailable
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            return .unavailable
        }

        let data = readResponse(output.fileHandleForReading)
        if process.terminationStatus == 0, let quota = GrokQuota.parse(data) {
            return .available(quota)
        }
        let message = String(decoding: data + readResponse(errors.fileHandleForReading), as: UTF8.self)
            .lowercased()
        if message.contains("not signed in") || message.contains("not logged in") || message.contains("grok login") {
            return .signInRequired
        }
        return .unavailable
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
