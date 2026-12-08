import Foundation
import SwiftData

/// Folder bookmark, atomic `snapshot.json` export, and intent scan for the Nefarith companion.
///
/// Nefarith never opens the SwiftData store. It only reads this folder. LifeOS never
/// imports `snapshot.json` back.
@MainActor
enum NefarithSync {
    static let enabledKey = "lifeos.nefarith.enabled"
    static let schemaVersion = 1

    private static let bookmarkKey = "lifeos.nefarith.bookmark"
    private static let nameKey = "lifeos.nefarith.folderName"
    private static let pathKey = "lifeos.nefarith.folderPath"
    private static let lastExportKey = "lifeos.nefarith.lastExport"
    private static let lastApplyKey = "lifeos.nefarith.lastApply"
    private static let lastErrorKey = "lifeos.nefarith.lastError"
    private static let receiptsKey = "lifeos.nefarith.receipts"

    private static var exportTask: Task<Void, Never>?
    private static var catchUpRunning = false

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var folderName: String? {
        UserDefaults.standard.string(forKey: nameKey)
    }

    static var folderPath: String? {
        UserDefaults.standard.string(forKey: pathKey)
    }

    static var isConfigured: Bool {
        UserDefaults.standard.data(forKey: bookmarkKey) != nil
    }

    static var lastExport: Date? {
        UserDefaults.standard.object(forKey: lastExportKey) as? Date
    }

    static var lastApply: Date? {
        UserDefaults.standard.object(forKey: lastApplyKey) as? Date
    }

    static var lastError: String? {
        UserDefaults.standard.string(forKey: lastErrorKey)
    }

    static var receipts: [NefarithReceipt] {
        guard let data = UserDefaults.standard.data(forKey: receiptsKey),
              let decoded = try? JSONDecoder().decode([NefarithReceipt].self, from: data) else {
            return []
        }
        return decoded
    }

    // MARK: - Folder

    static func store(url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let bookmark = try url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
        UserDefaults.standard.set(url.lastPathComponent, forKey: nameKey)
        UserDefaults.standard.set(displayPath(for: url), forKey: pathKey)
        setError(nil)
    }

    static func clearFolder() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.removeObject(forKey: nameKey)
        UserDefaults.standard.removeObject(forKey: pathKey)
        isEnabled = false
    }

    static func resolve() throws -> URL {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else {
            throw FolderError.notConfigured
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            throw FolderError.notReachable
        }
        if isStale, let refreshed = try? url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        }
        return url
    }

    // MARK: - Export

    /// Coalesce a burst of edits into one snapshot write.
    static func scheduleExport(modelContext: ModelContext) {
        guard isEnabled else { return }
        exportTask?.cancel()
        exportTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_500))
            guard !Task.isCancelled else { return }
            exportNow(modelContext: modelContext)
        }
    }

    @discardableResult
    static func exportNow(
        modelContext: ModelContext,
        folder override: URL? = nil,
        now: Date = .now
    ) -> Bool {
        exportTask?.cancel()
        guard isEnabled else { return false }

        let folder: URL
        if let override {
            folder = override
        } else {
            do {
                folder = try resolve()
            } catch {
                setError(error.localizedDescription)
                return false
            }
        }

        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ensureIntentFolders(in: folder)
            let snapshot = makeSnapshot(modelContext: modelContext, now: now)
            try writeAtomic(snapshot, in: folder, named: "snapshot.json")
            let meta = NefarithMeta(schemaVersion: schemaVersion, exportedAt: NefarithJSON.string(from: now), device: "iPhone")
            let metaData = try NefarithJSON.encoder.encode(meta)
            try writeAtomic(metaData, in: folder, named: "meta.json")
            UserDefaults.standard.set(now, forKey: lastExportKey)
            setError(nil)
            return true
        } catch {
            setError(error.localizedDescription)
            return false
        }
    }

    // MARK: - Intents

    /// One foreground pass. Applies pending intents first, then writes the snapshot once.
    /// A second call while this is running does nothing, so launch does not do the work twice.
    static func catchUp(modelContext: ModelContext, entryStore: EntryStore) {
        guard isEnabled, !catchUpRunning else { return }
        catchUpRunning = true
        defer { catchUpRunning = false }

        let receipts = scanIntents(modelContext: modelContext, entryStore: entryStore)
        if receipts.isEmpty {
            scheduleExport(modelContext: modelContext)
        }
    }

    /// Reads `intents/pending`, applies or rejects each file, and rewrites the snapshot after a success.
    @discardableResult
    static func scanIntents(
        modelContext: ModelContext,
        entryStore: EntryStore,
        folder override: URL? = nil,
        now: Date = .now
    ) -> [NefarithReceipt] {
        guard isEnabled else { return [] }

        let folder: URL
        if let override {
            folder = override
        } else {
            do {
                folder = try resolve()
            } catch {
                setError(error.localizedDescription)
                return []
            }
        }

        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }

        let pending = folder.appendingPathComponent("intents/pending", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: pending,
            includingPropertiesForKeys: nil
        )) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !files.isEmpty else {
            NefarithSyncCenter.shared.refreshCard()
            return []
        }

        try? ensureIntentFolders(in: folder)

        var produced: [NefarithReceipt] = []
        var appliedAny = false
        for file in files {
            let receipt = NefarithIntentApplier.process(
                file: file,
                folder: folder,
                modelContext: modelContext,
                entryStore: entryStore,
                now: now
            )
            produced.append(receipt)
            if receipt.status == .applied { appliedAny = true }
        }

        store(produced)
        if appliedAny {
            UserDefaults.standard.set(now, forKey: lastApplyKey)
            _ = exportNow(modelContext: modelContext, folder: folder, now: now)
        }
        NefarithSyncCenter.shared.refreshCard()
        return produced
    }

    static func dismiss(receiptIDs: [String]) {
        guard !receiptIDs.isEmpty else { return }
        var current = receipts
        var changed = false
        for index in current.indices where receiptIDs.contains(current[index].id) && !current[index].dismissed {
            current[index].dismissed = true
            changed = true
        }
        guard changed else { return }
        save(current)
        NefarithSyncCenter.shared.refreshCard()
    }

    static func resetForTests() {
        exportTask?.cancel()
        catchUpRunning = false
        for key in [
            enabledKey, bookmarkKey, nameKey, pathKey,
            lastExportKey, lastApplyKey, lastErrorKey, receiptsKey
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        NefarithSyncCenter.shared.refreshCard()
    }

    // MARK: - Snapshot

    static func makeSnapshot(modelContext: ModelContext, now: Date = .now) -> Data {
        let entries = (try? modelContext.fetch(FetchDescriptor<Entry>())) ?? []
        let trackers = (try? modelContext.fetch(FetchDescriptor<PityTracker>(
            sortBy: [SortDescriptor(\.sortOrder)]
        ))) ?? []

        let document = NefarithSnapshotDocument(
            schemaVersion: schemaVersion,
            exportedAt: NefarithJSON.string(from: now),
            events: entries.map(NefarithEventRecord.init(entry:)).sorted { $0.title < $1.title },
            ongoing: ongoingRecords(from: entries, now: now),
            pity: trackers.map(NefarithPityRecord.init(tracker:)),
            notifications: notificationRecords(from: entries),
            enums: .current
        )
        return (try? NefarithJSON.encoder.encode(document)) ?? Data("{}".utf8)
    }

    private static func ongoingRecords(from entries: [Entry], now: Date) -> [NefarithOngoingRecord] {
        let grouped = EventWindowEngine.groupedWindows(from: entries, now: now)
        return (grouped.active + grouped.upcoming).map { window in
            let entry = window.entry
            return NefarithOngoingRecord(
                id: entry.id.uuidString,
                title: entry.title,
                game: entry.gameSubCategory?.rawValue,
                eventType: entry.eventType?.rawValue,
                start: NefarithJSON.string(from: window.startDate),
                end: NefarithJSON.string(from: entry.endDate() ?? window.endDate),
                daysLeft: window.daysRemaining
            )
        }
    }

    private static func notificationRecords(from entries: [Entry]) -> [NefarithNotificationRecord] {
        entries.flatMap { entry in
            entry.notificationRules.filter(\.isActive).map { rule in
                NefarithNotificationRecord(
                    ruleId: rule.ruleID.uuidString,
                    entryId: entry.id.uuidString,
                    title: entry.title,
                    triggerKind: rule.triggerKind.rawValue,
                    fireHint: rule.triggerSummary,
                    isActive: true
                )
            }
        }
    }

    // MARK: - Receipts

    private static func store(_ newReceipts: [NefarithReceipt]) {
        var current = receipts
        current.insert(contentsOf: newReceipts, at: 0)
        save(Array(current.prefix(20)))
    }

    private static func save(_ receipts: [NefarithReceipt]) {
        if let data = try? JSONEncoder().encode(receipts) {
            UserDefaults.standard.set(data, forKey: receiptsKey)
        }
    }

    // MARK: - Files

    private static func ensureIntentFolders(in folder: URL) throws {
        let manager = FileManager.default
        for name in ["pending", "applied", "rejected"] {
            try manager.createDirectory(
                at: folder.appendingPathComponent("intents/\(name)", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
    }

    /// Write `name.tmp`, flush, then rename over `name`, so a reader never sees a half file.
    static func writeAtomic(_ data: Data, in folder: URL, named name: String) throws {
        let destination = folder.appendingPathComponent(name)
        let temporary = folder.appendingPathComponent(name + ".tmp")
        try data.write(to: temporary, options: .atomic)
        if FileManager.default.fileExists(atPath: temporary.path) {
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.synchronize()
            try handle.close()
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    private static func setError(_ message: String?) {
        if let message {
            UserDefaults.standard.set(message, forKey: lastErrorKey)
        } else {
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
        }
    }

    private static func displayPath(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        if let range = path.range(of: "Mobile Documents/com~apple~CloudDocs") {
            let tail = path[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return tail.isEmpty ? "iCloud Drive" : "iCloud Drive › " + tail.replacingOccurrences(of: "/", with: " › ")
        }
        return url.deletingLastPathComponent().lastPathComponent + " › " + url.lastPathComponent
    }

    enum FolderError: LocalizedError {
        case notConfigured
        case notReachable

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "Choose a Nefarith folder in Settings first."
            case .notReachable:
                return "The Nefarith folder can't be reached. Pick it again in Settings."
            }
        }
    }
}

@MainActor
final class NefarithSyncCenter: ObservableObject {
    static let shared = NefarithSyncCenter()

    @Published private(set) var review: [NefarithReceipt] = []

    func refreshCard() {
        review = NefarithSync.receipts
            .filter { !$0.dismissed }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func dismissReview() {
        NefarithSync.dismiss(receiptIDs: review.map(\.id))
    }
}

// MARK: - Snapshot types

struct NefarithMeta: Codable, Equatable {
    var schemaVersion: Int
    var exportedAt: String
    var device: String
}

struct NefarithSnapshotDocument: Codable, Equatable {
    var schemaVersion: Int
    var exportedAt: String
    var events: [NefarithEventRecord]
    var ongoing: [NefarithOngoingRecord]
    var pity: [NefarithPityRecord]
    var notifications: [NefarithNotificationRecord]
    var enums: NefarithEnumCatalog
}

struct NefarithEventRecord: Codable, Equatable {
    var id: String
    var title: String
    var category: String
    var subCategory: String?
    var eventType: String?
    var start: String
    var isAllDay: Bool
    var durationSeconds: Int?
    var end: String?
    var notes: String
    var locations: [NefarithLocationRecord]
    var expenses: NefarithExpenseRecord?
    var recurrence: NefarithRecurrenceRecord?
    var isEventWindow: Bool

    init(entry: Entry) {
        id = entry.id.uuidString
        title = entry.title
        category = entry.category.rawValue
        subCategory = entry.subCategory
        eventType = entry.eventType?.rawValue
        start = NefarithJSON.string(from: entry.startDate)
        isAllDay = entry.isAllDay
        if let duration = entry.duration {
            durationSeconds = Int(duration.rounded())
            end = entry.endDate().map(NefarithJSON.string(from:))
        } else {
            durationSeconds = nil
            end = nil
        }
        let rawNotes = entry.notes ?? ""
        notes = rawNotes.count > 500 ? String(rawNotes.prefix(500)) : rawNotes
        locations = entry.locations.map {
            NefarithLocationRecord(name: $0.name, latitude: $0.latitude, longitude: $0.longitude)
        }
        if entry.hasExpense {
            expenses = NefarithExpenseRecord(
                lines: entry.expenseLines.map {
                    NefarithExpenseLineRecord(title: $0.title, amount: NefarithJSON.decimalString($0.amount))
                },
                balances: entry.expenseBalances.map {
                    NefarithBalanceRecord(person: $0.personName, amount: NefarithJSON.decimalString($0.amount))
                }
            )
        } else {
            expenses = nil
        }
        if let rule = entry.recurrence {
            recurrence = NefarithRecurrenceRecord(
                frequency: rule.frequency.rawValue,
                interval: rule.interval,
                daysOfWeek: rule.daysOfWeek?.map(\.rawValue).sorted(),
                end: rule.endDate.map(NefarithJSON.string(from:)),
                occurrenceCount: rule.occurrenceCount
            )
        } else {
            recurrence = nil
        }
        isEventWindow = entry.isEventWindow
    }
}

struct NefarithLocationRecord: Codable, Equatable {
    var name: String
    var latitude: Double?
    var longitude: Double?
}

struct NefarithExpenseRecord: Codable, Equatable {
    var lines: [NefarithExpenseLineRecord]
    var balances: [NefarithBalanceRecord]
}

struct NefarithExpenseLineRecord: Codable, Equatable {
    var title: String
    var amount: String
}

struct NefarithBalanceRecord: Codable, Equatable {
    var person: String
    var amount: String
}

struct NefarithRecurrenceRecord: Codable, Equatable {
    var frequency: String
    var interval: Int
    var daysOfWeek: [Int]?
    var end: String?
    var occurrenceCount: Int?
}

struct NefarithOngoingRecord: Codable, Equatable {
    var id: String
    var title: String
    var game: String?
    var eventType: String?
    var start: String
    var end: String
    var daysLeft: Int
}

struct NefarithPityRecord: Codable, Equatable {
    var id: String
    var game: String
    var name: String
    var presetKey: String?
    var currentPity: Int
    var hardPity: Int
    var softPity: Int?
    var isGuaranteed: Bool
    var guaranteeKind: String
    var lifetimePulls: Int
    var updatedAt: String

    init(tracker: PityTracker) {
        id = tracker.id.uuidString
        game = tracker.game.rawValue
        name = tracker.name
        presetKey = tracker.presetKey
        currentPity = tracker.currentPity
        hardPity = tracker.hardPity
        softPity = tracker.softPity
        isGuaranteed = tracker.isGuaranteed
        guaranteeKind = tracker.guaranteeKind.rawValue
        lifetimePulls = tracker.lifetimePulls
        updatedAt = NefarithJSON.string(from: tracker.updatedAt)
    }
}

struct NefarithNotificationRecord: Codable, Equatable {
    var ruleId: String
    var entryId: String
    var title: String
    var triggerKind: String
    var fireHint: String
    var isActive: Bool
}

struct NefarithEnumCatalog: Codable, Equatable {
    var categories: [String]
    var games: [String]
    var entertainment: [String]
    var gameEventTypes: [String]
    var recurrence: [String]
    var notificationTriggers: [String]

    static let current = NefarithEnumCatalog(
        categories: EntryCategory.allCases.map(\.rawValue),
        games: GameSubCategory.allCases.map(\.rawValue),
        entertainment: EntertainmentSubCategory.allCases.map(\.rawValue),
        gameEventTypes: GameEventType.allCases.map(\.rawValue),
        recurrence: RecurrenceFrequency.allCases.map(\.rawValue),
        notificationTriggers: NotificationTriggerKind.allCases.map(\.rawValue)
    )
}

struct NefarithFieldChange: Codable, Equatable, Identifiable {
    var field: String
    var from: String?
    var to: String?
    var id: String { field }

    enum CodingKeys: String, CodingKey {
        case field, from, to
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(field, forKey: .field)
        try container.encode(from, forKey: .from)
        try container.encode(to, forKey: .to)
    }
}

struct NefarithReceipt: Codable, Equatable, Identifiable {
    var id: String
    var status: Status
    var entryId: String?
    var entryTitle: String
    var reason: String
    var changes: [NefarithFieldChange]
    var summaryLines: [String]
    var createdAt: Date
    var dismissed: Bool

    enum Status: String, Codable {
        case applied
        case rejected
    }
}

enum NefarithJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder = JSONDecoder()

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    static func string(from date: Date) -> String {
        iso.string(from: date)
    }

    static func date(from string: String) -> Date? {
        iso.date(from: string)
    }

    static func decimalString(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }
}
