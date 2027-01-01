import AppKit
import Foundation
import Observation
import SQLite3

struct HistoryVisit: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    let url: URL
    var title: String
    let date: Date

    var displayTitle: String {
        if !title.isEmpty { return title }
        return url.host().map(Bookmark.trimmedHost) ?? url.absoluteString
    }
}

/// Every visit to an address, combined, for ranking address bar suggestions.
struct HistoryPage: Equatable {
    let url: URL
    let title: String
    let visitCount: Int
    let lastVisit: Date
}

/// A page in the history view: the latest of a day's visits to an address.
struct HistoryEntry: Identifiable, Equatable {
    let url: URL
    let title: String
    let date: Date

    var id: String { "\(date.timeIntervalSinceReferenceDate) \(url.absoluteString)" }

    var displayTitle: String {
        HistoryVisit(url: url, title: title, date: date).displayTitle
    }
}

struct HistoryDay: Identifiable, Equatable {
    /// The start of the day.
    let date: Date
    /// Newest first.
    let entries: [HistoryEntry]

    var id: Date { date }
}

enum HistoryClearRange: CaseIterable, Identifiable {
    case lastHour
    case today
    case todayAndYesterday
    case all

    var id: Self { self }

    var title: String {
        switch self {
            case .lastHour: String(localized: "Last Hour")
            case .today: String(localized: "Today")
            case .todayAndYesterday: String(localized: "Today and Yesterday")
            case .all: String(localized: "All History")
        }
    }

    /// The earliest visit cleared.
    func start(now: Date = .now, calendar: Calendar = .current) -> Date {
        switch self {
            case .lastHour: now.addingTimeInterval(-60 * 60)
            case .today: calendar.startOfDay(for: now)
            case .todayAndYesterday: calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) ?? calendar.startOfDay(for: now)
            case .all: .distantPast
        }
    }
}

enum HistoryRetention: Int, CaseIterable {
    case day = 1, week = 7, month = 30, quarter = 90, halfYear = 180, year = 365, forever = 0
    static let key = "historyRetentionDays"
    static var current: Self {
        guard let value = UserDefaults.standard.object(forKey: key) as? Int else { return .year }
        return Self(rawValue: value) ?? .year
    }

    var title: String {
        switch self {
            case .day: String(localized: "One day")
            case .week: String(localized: "One week")
            case .month: String(localized: "One month")
            case .quarter: String(localized: "Three months")
            case .halfYear: String(localized: "Six months")
            case .year: String(localized: "One year")
            case .forever: String(localized: "Until manually cleared")
        }
    }

    func cutoff(at date: Date) -> Date {
        guard self != .forever else { return .distantPast }
        let months = self == .year ? 12 : rawValue / 30
        return Calendar.current.date(byAdding: months == 0 ? .day : .month,
                                     value: months == 0 ? -rawValue : -months, to: date) ?? .distantPast
    }
}

private final class HistoryDatabase {
    private let db: OpaquePointer
    enum Failure: Error { case database(String), invalidVisit }

    init(_ file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.database("Cannot open history")
        }
        db = handle
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { sqlite3_close(db) }

    private func check(_ code: Int32) throws {
        if code != SQLITE_OK { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    func transaction(_ action: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")

        do {
            try action()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func statement(_ sql: String, _ action: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt else { throw Failure.invalidVisit }
        defer { sqlite3_finalize(stmt) }
        try action(stmt)
    }

    func put(_ visits: [HistoryVisit]) throws {
        try statement("""
            INSERT INTO visits(id,url,title,visited) VALUES(?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET title=excluded.title
            """) { stmt in
            for visit in visits {
                for (index, text) in [visit.id.uuidString, visit.url.absoluteString, visit.title].enumerated() {
                    try check(sqlite3_bind_text(stmt, Int32(index + 1), text, Int32(text.utf8.count),
                                                 unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
                }
                try check(sqlite3_bind_double(stmt, 4, visit.date.timeIntervalSinceReferenceDate))
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.database(String(cString: sqlite3_errmsg(db))) }
                try check(sqlite3_reset(stmt))
            }
        }
    }

    func delete(url: URL, interval: DateInterval) throws {
        try statement("DELETE FROM visits WHERE url=? AND visited>=? AND visited<?") { stmt in
            try check(sqlite3_bind_text(stmt, 1, url.absoluteString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
            try check(sqlite3_bind_double(stmt, 2, interval.start.timeIntervalSinceReferenceDate))
            try check(sqlite3_bind_double(stmt, 3, interval.end.timeIntervalSinceReferenceDate))
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.invalidVisit }
        }
    }

    func read() throws -> [HistoryVisit] {
        var result: [HistoryVisit] = []
        try statement("SELECT id,url,title,visited FROM visits ORDER BY visited,rowid") { stmt in
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW,
                      let id = UUID(uuidString: String(cString: sqlite3_column_text(stmt, 0))),
                      let url = URL(string: String(cString: sqlite3_column_text(stmt, 1))) else { throw Failure.invalidVisit }
                let bytes = UnsafeBufferPointer(start: sqlite3_column_text(stmt, 2), count: Int(sqlite3_column_bytes(stmt, 2)))
                result.append(HistoryVisit(id: id, url: url, title: String(decoding: bytes, as: UTF8.self),
                                           date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))))
            }
        }
        return result
    }

    func load(legacy: URL, cutoff: Date) throws -> [HistoryVisit] {
        var importedLegacy = false
        let hasLegacy = FileManager.default.fileExists(atPath: legacy.path)
        try transaction {
            try execute("CREATE TABLE IF NOT EXISTS visits(id TEXT PRIMARY KEY,url TEXT NOT NULL,title TEXT NOT NULL,visited REAL NOT NULL)")
            try execute("CREATE INDEX IF NOT EXISTS byDate ON visits(visited)")
            var migrated = false
            try statement("PRAGMA user_version") { stmt in
                guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.invalidVisit }
                migrated = sqlite3_column_int(stmt, 0) > 0
            }
            if !migrated {
                if hasLegacy {
                    let old = try PropertyListDecoder().decode([HistoryVisit].self, from: Data(contentsOf: legacy))
                    try put(old)
                    importedLegacy = true
                    guard try read() == old.sorted(by: { $0.date < $1.date }) else { throw Failure.invalidVisit }
                }
                try execute("PRAGMA user_version=1")
            }
            try execute("DELETE FROM visits WHERE visited < \(cutoff.timeIntervalSinceReferenceDate)")
        }
        let visits = try read()
        if importedLegacy { try FileManager.default.removeItem(at: legacy) }
        return visits
    }
}

@MainActor
@Observable
final class HistoryStore {
    private(set) var visits: [HistoryVisit] = []
    private(set) var revision = 0
    private(set) var storageError = false
    @ObservationIgnored private let databaseURL: URL?
    @ObservationIgnored private let retentionOverride: HistoryRetention?

    private var retention: HistoryRetention { retentionOverride ?? .current }
    @ObservationIgnored private let queue = DispatchQueue(label: "dev.athas.history", qos: .utility)
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var cachedPages: [HistoryPage]?
    @ObservationIgnored private var pendingRemovals: [(HistoryVisit) -> Bool] = []
    @ObservationIgnored private var isSaving = true

    init(file: StoreFile? = .applicationSupport(named: "History.plist"), retention: HistoryRetention? = nil) {
        retentionOverride = retention
        databaseURL = file?.url.deletingPathExtension().appendingPathExtension("sqlite")
        guard let file, let databaseURL else { return }
        let cutoff = self.retention.cutoff(at: .now)
        // Queue migration before writes from navigation during launch.
        let (stream, continuation) = AsyncStream<[HistoryVisit]>.makeStream()
        queue.async {
            defer { continuation.finish() }
            do {
                let database = try HistoryDatabase(databaseURL)
                continuation.yield(try database.load(legacy: file.url, cutoff: cutoff))
            } catch {
                NSLog("History load failed: %@", String(describing: error))
            }
        }
        loading = Task { [weak self] in
            for await saved in stream {
                self?.merge(saved)
                return
            }
            self?.storageError = true
            self?.loading = nil
        }
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
    }

    func waitUntilLoaded() async {
        await loading?.value
    }

    /// Adds visits from another browser, leaving out those already in history to the second, and returns how many
    /// were added. Visits outside the retention period aren't kept.
    @discardableResult
    func importVisits(_ imported: [HistoryVisit], now: Date = .now) async -> Int {
        await waitUntilLoaded()
        let key = { (visit: HistoryVisit) in
            "\(Int(visit.date.timeIntervalSinceReferenceDate)) \(visit.url.absoluteString)"
        }
        var known = Set(visits.map(key))
        let cutoff = self.retention.cutoff(at: now)
        let added = imported.filter { $0.date >= cutoff && $0.date <= now && known.insert(key($0)).inserted }
        guard !added.isEmpty else { return 0 }
        write { db in
            try db.put(added)
            try db.execute("DELETE FROM visits WHERE visited < \(cutoff.timeIntervalSinceReferenceDate)")
        }
        update { visits in
            visits = (visits + added).sorted { $0.date < $1.date }
            Self.prune(&visits, cutoff: cutoff)
        }
        return added.count
    }

    /// Stops saving, so a deleted profile's history file isn't written again.
    func stopSaving() {
        isSaving = false
        saveNow()
    }

    /// Adds a visit, returning its ID so the title can follow the page's.
    @discardableResult
    func recordVisit(to url: URL, title: String, at date: Date = .now) -> UUID {
        let visit = HistoryVisit(url: url, title: title, date: date)
        let cutoff = retention.cutoff(at: date)
        update { visits in
            visits.append(visit)
            Self.prune(&visits, cutoff: cutoff)
        }
        write { db in
            try db.put([visit])
            try db.execute("DELETE FROM visits WHERE visited < \(cutoff.timeIntervalSinceReferenceDate)")
        }
        return visit.id
    }

    func updateTitle(of id: UUID, to title: String) {
        guard let index = visits.lastIndex(where: { $0.id == id }), visits[index].title != title else { return }
        update { $0[index].title = title }
        let visit = visits[index]
        write { try $0.put([visit]) }
    }

    /// The latest visits to different addresses, newest first.
    func recentVisits(limit: Int) -> [HistoryVisit] {
        var seen = Set<URL>()
        var recent: [HistoryVisit] = []
        for visit in visits.reversed() where seen.insert(visit.url).inserted {
            recent.append(visit)
            if recent.count == limit { break }
        }
        return recent
    }

    /// Visits combined by address.
    var pages: [HistoryPage] {
        if let cachedPages { return cachedPages }
        var pages: [URL: HistoryPage] = [:]
        for visit in visits {
            let page = pages[visit.url]
            pages[visit.url] = HistoryPage(url: visit.url,
                                           title: visit.title.isEmpty ? page?.title ?? "" : visit.title,
                                           visitCount: (page?.visitCount ?? 0) + 1,
                                           lastVisit: visit.date)
        }
        let result = Array(pages.values)
        cachedPages = result
        return result
    }

    /// Visits grouped by day, newest first, keeping each day's latest visit to an address.
    func days(matching query: String = "", calendar: Calendar = .current) -> [HistoryDay] {
        Self.group(visits, matching: query, calendar: calendar)
    }

    nonisolated static func group(_ visits: [HistoryVisit], matching query: String, calendar: Calendar) -> [HistoryDay] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var days: [HistoryDay] = []
        var entries: [HistoryEntry] = []
        var day: Date?
        var seen = Set<URL>()
        for visit in visits.reversed() {
            if Task.isCancelled { return [] }
            guard query.isEmpty || visit.title.localizedCaseInsensitiveContains(query)
                    || visit.url.absoluteString.localizedCaseInsensitiveContains(query) else { continue }
            let visitDay = calendar.startOfDay(for: visit.date)
            if visitDay != day {
                if let day, !entries.isEmpty { days.append(HistoryDay(date: day, entries: entries)) }
                day = visitDay
                entries = []
                seen = []
            }
            if seen.insert(visit.url).inserted {
                entries.append(HistoryEntry(url: visit.url, title: visit.title, date: visit.date))
            }
        }
        if let day, !entries.isEmpty { days.append(HistoryDay(date: day, entries: entries)) }
        return days
    }

    /// Removes the visits to an address on the day of `date`.
    func removeVisits(to url: URL, onDayOf date: Date, calendar: Calendar = .current) {
        removeEntries([HistoryEntry(url: url, title: "", date: date)], calendar: calendar)
    }

    /// Removes all visits represented by the selected rows in one transaction.
    func removeEntries(_ entries: [HistoryEntry], calendar: Calendar = .current) {
        let byURL = Dictionary(grouping: entries, by: \.url).mapValues { entries in
            Set(entries.compactMap { calendar.dateInterval(of: .day, for: $0.date) })
        }
        guard !byURL.isEmpty else { return }
        write { database in
            for (url, intervals) in byURL {
                for interval in intervals {
                    try database.delete(url: url, interval: interval)
                }
            }
        }
        remove { visit in
            guard let intervals = byURL[visit.url],
                  let day = calendar.dateInterval(of: .day, for: visit.date) else { return false }
            return intervals.contains(day)
        }
    }

    func clear(_ range: HistoryClearRange, now: Date = .now, calendar: Calendar = .current) {
        let start = range.start(now: now, calendar: calendar)
        write { try $0.execute("DELETE FROM visits WHERE visited >= \(start.timeIntervalSinceReferenceDate)") }
        remove { $0.date >= start }
    }

    private func remove(where shouldRemove: @escaping (HistoryVisit) -> Bool) {
        if loading != nil { pendingRemovals.append(shouldRemove) }
        update { $0.removeAll(where: shouldRemove) }
    }

    private func update(_ change: (inout [HistoryVisit]) -> Void) {
        change(&visits)
        cachedPages = nil
        revision &+= 1
    }

    /// Adds the saved history to the visits made while it loaded.
    private func merge(_ saved: [HistoryVisit]) {
        loading = nil
        var saved = saved
        for shouldRemove in pendingRemovals {
            saved.removeAll(where: shouldRemove)
        }
        pendingRemovals = []
        visits = (saved + visits).sorted { $0.date < $1.date }
        Self.prune(&visits, cutoff: retention.cutoff(at: .now))
        cachedPages = nil
        revision &+= 1
    }

    func applyRetention(_ retention: HistoryRetention) {
        let cutoff = retention.cutoff(at: .now)
        write { try $0.execute("DELETE FROM visits WHERE visited < \(cutoff.timeIntervalSinceReferenceDate)") }
        remove { $0.date < cutoff }
    }

    private static func prune(_ visits: inout [HistoryVisit], cutoff: Date) {
        let expired = visits.prefix { $0.date < cutoff }.count
        if expired > 0 { visits.removeFirst(expired) }
    }

    private func write(_ operation: @escaping @Sendable (HistoryDatabase) throws -> Void) {
        guard let databaseURL, isSaving else { return }
        queue.async { [weak self] in
            do {
                let database = try HistoryDatabase(databaseURL)
                try database.transaction {
                    try operation(database)
                }
            } catch {
                NSLog("History write failed: %@", String(describing: error))
                Task {
                    @MainActor in self?.storageError = true
                }
            }
        }
    }

    func saveNow() {
        queue.sync {}
    }
}

extension PropertyListEncoder {
    static var binary: PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }
}
