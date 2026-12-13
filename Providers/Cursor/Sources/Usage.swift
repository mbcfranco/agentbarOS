import Foundation

enum GrokBuildModel: String, CaseIterable {
    case grok47 = "Grok 4.7"
    case composer25 = "Composer 2.5"

    init?(modelID: String) {
        let name = modelID.split(separator: "/").last ?? modelID[...]
        var parts = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        if parts.first == "cursor" || parts.first == "xai" { parts.removeFirst() }
        switch Array(parts.prefix(3)) {
        case ["grok", "4", "7"]: self = .grok47
        case ["composer", "2", "5"]: self = .composer25
        default: return nil
        }
    }

    static var names: String { allCases.map(\.rawValue).joined(separator: " · ") }
}

enum UsageModelScope: String, CaseIterable, Identifiable {
    case featured, all

    var id: Self { self }
    var title: String { self == .featured ? "Grok & Composer" : "All models" }

    func reportLabel(for modelID: String) -> String? {
        switch self {
        case .featured: return GrokBuildModel(modelID: modelID)?.rawValue
        case .all: return modelID
        }
    }
}

enum UsagePeriod: Int, CaseIterable, Identifiable {
    case today = 1
    case week = 7
    case month = 30

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .today: return "Today"
        case .week: return "7d"
        case .month: return "30d"
        }
    }
}

enum UsageBarMode: String, CaseIterable, Identifiable {
    case quota, icon, tokens, cost

    var id: Self { self }

    var title: String {
        switch self {
        case .quota: return "Grok Build plan quota"
        case .icon: return "Icon only"
        case .tokens: return "Today's imported tokens"
        case .cost: return "Today's reported cost"
        }
    }

    func text(for total: UsageTotal, quota: GrokQuota? = nil) -> String {
        if self == .quota { return quota?.formattedPercent ?? "" }
        guard self != .icon, total.events > 0 else { return "" }
        if self == .cost, total.costEntries == total.events, let cost = total.reportedCost {
            return UsageFormat.dollars(cost)
        }
        return UsageFormat.tokens(total.tokens) + " tok"
    }
}

struct UsageTotal: Codable, Equatable {
    private(set) var tokens: Int64 = 0
    private(set) var events = 0
    private(set) var costEntries = 0
    private var cost: Decimal = 0

    var reportedCost: Decimal? { costEntries == 0 ? nil : cost }

    mutating func record(tokens: Int64, cost: Decimal?) {
        addTokens(tokens)
        events += 1
        if let cost {
            self.cost += cost
            costEntries += 1
        }
    }

    mutating func merge(_ other: Self) {
        addTokens(other.tokens)
        events += other.events
        costEntries += other.costEntries
        cost += other.cost
    }

    private mutating func addTokens(_ count: Int64) {
        let (sum, overflow) = tokens.addingReportingOverflow(count)
        tokens = overflow ? Int64.max : sum
    }
}

struct UsageReport {
    let total: UsageTotal
    let daily: [(date: Date, total: UsageTotal)]
    let projects: [(name: String, total: UsageTotal)]
    let models: [(name: String, total: UsageTotal)]
}

struct UsageImport: Codable {
    let importedAt: Date
    let timeZone: TimeZone
    let skippedRows: Int
    // Keep only per-day and per-model totals. The CSV can include user and agent IDs.
    let days: [Date: [String: UsageTotal]]
    // Older reports and exports without a project column have no project totals.
    let projectsByDay: [Date: [String: [String: UsageTotal]]]?

    var firstDay: Date? { days.keys.min() }
    var lastDay: Date? { days.keys.max() }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func today(scope: UsageModelScope = .all, now: Date = Date()) -> UsageTotal {
        let models = days[calendar.startOfDay(for: now)] ?? [:]
        return models.reduce(into: UsageTotal()) { total, model in
            if scope.reportLabel(for: model.key) != nil { total.merge(model.value) }
        }
    }

    func report(for period: UsagePeriod, scope: UsageModelScope = .all, now: Date = Date()) -> UsageReport {
        let calendar = calendar
        let today = calendar.startOfDay(for: now)
        var models: [String: UsageTotal] = [:]
        var projects: [String: UsageTotal] = [:]
        var total = UsageTotal()
        let daily = (0..<period.rawValue).reversed().compactMap { offset -> (Date, UsageTotal)? in
            guard let dayInWindow = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let date = calendar.startOfDay(for: dayInWindow)
            var day = UsageTotal()
            for (name, value) in days[date] ?? [:] {
                guard let displayName = scope.reportLabel(for: name) else { continue }
                models[displayName, default: UsageTotal()].merge(value)
                day.merge(value)
            }
            for (model, projectTotals) in projectsByDay?[date] ?? [:] where scope.reportLabel(for: model) != nil {
                for (project, value) in projectTotals {
                    projects[project, default: UsageTotal()].merge(value)
                }
            }
            total.merge(day)
            return (date, day)
        }
        return UsageReport(total: total, daily: daily, projects: ranked(projects), models: ranked(models))
    }

    private func ranked(_ totals: [String: UsageTotal]) -> [(name: String, total: UsageTotal)] {
        totals.sorted {
            if $0.value.tokens != $1.value.tokens { return $0.value.tokens > $1.value.tokens }
            return $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }.map { ($0.key, $0.value) }
    }
}

enum UsageFormat {
    static func tokens(_ amount: Int64) -> String {
        switch amount {
        case 1_000_000_000...: return compact(amount, unit: 1_000_000_000, suffix: "B")
        case 1_000_000...: return compact(amount, unit: 1_000_000, suffix: "M")
        case 1_000...: return compact(amount, unit: 1_000, suffix: "k")
        default: return amount.formatted()
        }
    }

    private static func compact(_ amount: Int64, unit: Double, suffix: String) -> String {
        (Double(amount) / unit).formatted(.number.precision(.fractionLength(0...1))) + suffix
    }

    static func dollars(_ amount: Decimal) -> String {
        let currency = Decimal.FormatStyle.Currency(code: "USD").precision(.fractionLength(2...4))
        let minimum = Decimal(sign: .plus, exponent: -4, significand: 1)
        if amount > 0 && amount < minimum { return "<" + minimum.formatted(currency) }
        return amount.formatted(currency)
    }
}

enum UsageImportError: LocalizedError {
    case tooLarge, unreadable, invalidCSV, missingColumns, noUsableRows, couldNotSave

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "Choose a usage export smaller than 32 MB."
        case .unreadable: return "Could not read the selected file."
        case .invalidCSV: return "The selected file is not a valid UTF-8 CSV."
        case .missingColumns: return "Choose a Cursor Usage CSV with Date, Model and Total Tokens columns."
        case .noUsableRows: return "This export has no usable usage rows."
        case .couldNotSave: return "Could not save the import. Your previous report is still available."
        }
    }
}

enum UsageFile {
    private static let maxBytes = 32 * 1024 * 1024

    static func read(from path: URL) -> UsageImport? {
        guard let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(UsageImport.self, from: data)
    }

    static func replace(with csv: URL, at path: URL) throws -> UsageImport {
        guard let values = try? csv.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else {
            throw UsageImportError.unreadable
        }
        guard size <= maxBytes else { throw UsageImportError.tooLarge }
        guard let handle = try? FileHandle(forReadingFrom: csv) else { throw UsageImportError.unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1) else { throw UsageImportError.unreadable }
        guard data.count <= maxBytes else { throw UsageImportError.tooLarge }
        let usage = try parse(data)
        do {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(usage).write(to: path, options: .atomic)
        } catch {
            throw UsageImportError.couldNotSave
        }
        return usage
    }

    static func parse(_ data: Data, now: Date = Date(), timeZone: TimeZone = .current) throws -> UsageImport {
        let bom: [UInt8] = [0xef, 0xbb, 0xbf]
        let bytes = data.starts(with: bom) ? data.dropFirst(bom.count) : data
        let dateFormat = ISO8601DateFormatter()
        dateFormat.formatOptions = [.withInternetDateTime]
        let fractionalDateFormat = ISO8601DateFormatter()
        fractionalDateFormat.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var columns: Columns?
        var days: [Date: [String: UsageTotal]] = [:]
        var projectsByDay: [Date: [String: [String: UsageTotal]]] = [:]
        var skippedRows = 0

        try CSV.scan(bytes) { fields in
            guard fields.contains(where: { !$0.isEmpty }) else { return }
            guard let header = columns else {
                columns = try Columns(fields)
                return
            }
            guard fields.count == header.count,
                  let date = fractionalDateFormat.date(from: fields[header.date])
                        ?? dateFormat.date(from: fields[header.date]),
                  let tokens = integer(fields[header.tokens]) else {
                skippedRows += 1
                return
            }
            let rawModel = fields[header.model].prefix(96)
            let cleanedModel = String(rawModel.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0)
            })
            let model = cleanedModel.isEmpty || cleanedModel == "-" ? "Unknown model" : cleanedModel
            let day = calendar.startOfDay(for: date)
            let reportedCost = header.cost.flatMap { decimal(fields[$0]) }
            days[day, default: [:]][model, default: UsageTotal()].record(tokens: tokens, cost: reportedCost)
            if let projectIndex = header.project, let project = projectLabel(fields[projectIndex]) {
                projectsByDay[day, default: [:]][model, default: [:]][project, default: UsageTotal()]
                    .record(tokens: tokens, cost: reportedCost)
            }
        }

        guard columns != nil else { throw UsageImportError.missingColumns }
        guard !days.isEmpty else { throw UsageImportError.noUsableRows }
        return UsageImport(importedAt: now, timeZone: timeZone, skippedRows: skippedRows, days: days,
                           projectsByDay: projectsByDay.isEmpty ? nil : projectsByDay)
    }

    private struct Columns {
        let count: Int
        let date: Int
        let model: Int
        let tokens: Int
        let cost: Int?
        let project: Int?

        init(_ fields: [String]) throws {
            let names = fields.map { $0.lowercased() }
            guard let date = names.firstIndex(of: "date"),
                  let model = names.firstIndex(of: "model"),
                  let tokens = names.firstIndex(of: "total tokens") else {
                throw UsageImportError.missingColumns
            }
            self.count = fields.count
            self.date = date
            self.model = model
            self.tokens = tokens
            self.cost = names.firstIndex(of: "cost")
            self.project = names.firstIndex(of: "project") ?? names.firstIndex(of: "repository")
        }
    }

    private static func projectLabel(_ field: String) -> String? {
        let location = field.replacingOccurrences(of: "\\", with: "/")
        guard let last = location.split(separator: "/").last, last != "-" else { return nil }
        let label = String(last.prefix(96).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return label.isEmpty ? nil : label
    }

    private static func integer(_ field: String) -> Int64? {
        guard field.wholeMatch(of: countPattern) != nil else { return nil }
        let cleaned = field.replacingOccurrences(of: ",", with: "")
        return Int64(cleaned)
    }

    private static let usdFormat = Locale(identifier: "en_US_POSIX")
    private static let countPattern = #/^([0-9]+|[0-9]{1,3}(,[0-9]{3})+)$/#
    private static let costPattern = #/^\$?([0-9]+|[0-9]{1,3}(,[0-9]{3})+)(\.[0-9]+)?$/#

    private static func decimal(_ field: String) -> Decimal? {
        guard field.count <= 32, field.wholeMatch(of: costPattern) != nil else { return nil }
        let cleaned = field.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "$"))
        return Decimal(string: cleaned, locale: usdFormat)
    }
}

private enum CSV {
    private enum State {
        case field, quoted, afterQuote
    }

    static func scan(_ bytes: Data, consume: ([String]) throws -> Void) throws {
        var state = State.field
        var field: [UInt8] = []
        var row: [String] = []
        var previousCR = false

        func finishField() throws {
            guard let value = String(bytes: field, encoding: .utf8) else { throw UsageImportError.invalidCSV }
            row.append(value.trimmingCharacters(in: .whitespacesAndNewlines))
            field.removeAll(keepingCapacity: true)
            state = .field
        }

        for byte in bytes {
            if previousCR {
                previousCR = false
                if byte == 10 { continue }
            }
            if state == .quoted {
                if byte == 34 { state = .afterQuote } else { field.append(byte) }
                continue
            }
            switch byte {
            case 34 where state == .afterQuote:
                field.append(byte)
                state = .quoted
            case 34 where field.isEmpty:
                state = .quoted
            case 44:
                try finishField()
            case 10, 13:
                try finishField()
                try consume(row)
                row.removeAll(keepingCapacity: true)
                previousCR = byte == 13
            default:
                guard state != .afterQuote, byte != 34 else { throw UsageImportError.invalidCSV }
                field.append(byte)
            }
        }
        guard state != .quoted else { throw UsageImportError.invalidCSV }
        if state == .afterQuote || !field.isEmpty || !row.isEmpty {
            try finishField()
            try consume(row)
        }
    }
}
