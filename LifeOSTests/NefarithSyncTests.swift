import XCTest
import SwiftData
@testable import LifeOS

@MainActor
final class NefarithSyncTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var store: EntryStore!
    private var folder: URL!

    override func setUp() {
        super.setUp()
        NefarithSync.resetForTests()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: LifeOSSharedStore.schema, configurations: [config])
        context = ModelContext(container)
        store = EntryStore()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NefarithSyncTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: folder.appendingPathComponent("intents/pending"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        NefarithSync.resetForTests()
        try? FileManager.default.removeItem(at: folder)
        context = nil
        container = nil
        super.tearDown()
    }

    func testSnapshotRoundTripUsesRawValues() throws {
        NefarithSync.isEnabled = true
        let irl = Entry(
            title: "Coffee",
            category: .irl,
            startDate: date(2026, 12, 8, 10, 30),
            duration: 3600,
            notes: String(repeating: "n", count: 600),
            trackExpense: true
        )
        let place = LocationEntry(name: "Cafe", latitude: 12.5, longitude: 77.5)
        place.entry = irl
        irl.locations = [place]
        let line = ExpenseLine(title: "Coffee", amount: 180)
        line.entry = irl
        irl.expenseLines = [line]
        context.insert(irl)
        context.insert(place)
        context.insert(line)

        let genshin = Entry(
            title: "Ley line",
            category: .game,
            subCategory: GameSubCategory.genshinImpact.rawValue,
            startDate: date(2026, 12, 9, 12, 30),
            duration: 3600,
            isCompletable: true,
            eventTypeRaw: GameEventType.inGameEvents.rawValue
        )
        let rule = NotificationRule(triggerKind: .fixedTime, triggerDate: date(2026, 12, 9, 21, 0), messageTemplate: "Reminder: {title}")
        rule.entry = genshin
        genshin.notificationRules = [rule]
        context.insert(genshin)
        context.insert(rule)

        let pity = PityTracker(
            game: .genshinImpact,
            name: "Character",
            presetKey: "character",
            hardPity: 90,
            softPity: 74,
            guaranteeKind: .fiftyFifty,
            currentPity: 42,
            lifetimePulls: 120
        )
        context.insert(pity)
        try context.save()

        XCTAssertTrue(NefarithSync.exportNow(modelContext: context, folder: folder, now: date(2026, 12, 8, 5, 0)))

        let snapshotURL = folder.appendingPathComponent("snapshot.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("snapshot.json.tmp").path))
        let document = try NefarithJSON.decoder.decode(NefarithSnapshotDocument.self, from: Data(contentsOf: snapshotURL))
        XCTAssertEqual(document.schemaVersion, 1)

        let coffee = try XCTUnwrap(document.events.first { $0.title == "Coffee" })
        XCTAssertEqual(coffee.category, "irl")
        XCTAssertEqual(coffee.locations.first?.name, "Cafe")
        XCTAssertEqual(coffee.expenses?.lines.first?.amount, "180")
        XCTAssertEqual(coffee.notes.count, 500)

        let ley = try XCTUnwrap(document.events.first { $0.title == "Ley line" })
        XCTAssertEqual(ley.category, "game")
        XCTAssertEqual(ley.subCategory, "Genshin Impact")
        XCTAssertEqual(ley.eventType, "inGameEvents")

        XCTAssertEqual(document.pity.first?.guaranteeKind, "fiftyFifty")
        XCTAssertEqual(document.pity.first?.currentPity, 42)
        XCTAssertEqual(document.notifications.first?.triggerKind, "fixedTime")
        XCTAssertEqual(document.notifications.first?.title, "Ley line")
        XCTAssertTrue(document.enums.categories.contains("irl"))
    }

    func testSyncOffWritesNothing() {
        let entry = Entry(title: "Walk", category: .irl, startDate: date(2026, 12, 8, 9, 0))
        context.insert(entry)
        try? context.save()

        XCTAssertFalse(NefarithSync.exportNow(modelContext: context, folder: folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("snapshot.json").path))
        XCTAssertTrue(NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder).isEmpty)
    }

    func testAddIntentSavesAndAppearsInNextSnapshot() throws {
        NefarithSync.isEnabled = true
        writePending(id: "11111111-1111-1111-1111-111111111111", json: """
        {
          "schemaVersion": 1,
          "id": "11111111-1111-1111-1111-111111111111",
          "op": "add",
          "entryId": null,
          "fields": {
            "title": "Ley line",
            "category": "game",
            "subCategory": "Genshin Impact",
            "eventType": "inGameEvents",
            "start": "2026-12-09T12:30:00Z",
            "isAllDay": false,
            "durationSeconds": 3600
          }
        }
        """)

        let receipts = NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder)
        XCTAssertEqual(receipts.first?.status, .applied)
        let entries = try context.fetch(FetchDescriptor<Entry>())
        let created = try XCTUnwrap(entries.first { $0.title == "Ley line" })
        XCTAssertEqual(created.eventTypeRaw, "inGameEvents")

        let document = try NefarithJSON.decoder.decode(
            NefarithSnapshotDocument.self,
            from: Data(contentsOf: folder.appendingPathComponent("snapshot.json"))
        )
        XCTAssertTrue(document.events.contains { $0.id == created.id.uuidString })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("intents/pending/11111111-1111-1111-1111-111111111111.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("intents/applied/11111111-1111-1111-1111-111111111111.json").path))

        let receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("intents/applied/11111111-1111-1111-1111-111111111111.json"))) as? [String: Any]
        let changes = receipt?["changes"] as? [[String: Any]]
        XCTAssertTrue(changes?.contains { $0["field"] as? String == "title" && $0["from"] is NSNull } == true)
    }

    func testEditChangesOnlyStart() throws {
        NefarithSync.isEnabled = true
        let entry = Entry(
            title: "Ley line",
            category: .game,
            subCategory: "Genshin Impact",
            startDate: date(2026, 12, 9, 12, 30),
            duration: 3600,
            eventTypeRaw: GameEventType.inGameEvents.rawValue
        )
        context.insert(entry)
        try context.save()
        let originalTitle = entry.title
        let id = entry.id.uuidString

        writePending(id: "22222222-2222-2222-2222-222222222222", json: """
        {
          "schemaVersion": 1,
          "id": "22222222-2222-2222-2222-222222222222",
          "op": "edit",
          "entryId": "\(id)",
          "fields": { "start": "2026-12-09T13:00:00Z" }
        }
        """)

        let receipts = NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.status, .applied)
        XCTAssertEqual(receipt.changes.map(\.field), ["start"])
        XCTAssertEqual(receipt.changes.first?.from, "2026-12-09T12:30:00Z")
        XCTAssertEqual(receipt.changes.first?.to, "2026-12-09T13:00:00Z")
        XCTAssertEqual(entry.title, originalTitle)
        XCTAssertEqual(entry.eventTypeRaw, "inGameEvents")
    }

    func testRejectChecksLeaveTheStoreUnchanged() throws {
        NefarithSync.isEnabled = true
        let cases: [(String, String)] = [
            ("blank-title", #"{"title":"","category":"irl","start":"2026-12-09T12:30:00Z"}"#),
            ("bad-start", #"{"title":"Walk","category":"irl","start":"tomorrow"}"#),
            ("bad-category", #"{"title":"Walk","category":"work","start":"2026-12-09T12:30:00Z"}"#),
            ("bad-game", #"{"title":"Walk","category":"game","subCategory":"Fortnite","start":"2026-12-09T12:30:00Z"}"#),
            ("bad-event", #"{"title":"Walk","category":"game","subCategory":"Genshin Impact","eventType":"notAType","start":"2026-12-09T12:30:00Z"}"#),
            ("event-on-irl", #"{"title":"Walk","category":"irl","eventType":"dailies","start":"2026-12-09T12:30:00Z"}"#),
            ("bad-show", #"{"title":"Watch","category":"entertainment","subCategory":"Movie","start":"2026-12-09T12:30:00Z"}"#),
            ("expense-on-game", #"{"title":"Pull","category":"game","subCategory":"Genshin Impact","start":"2026-12-09T12:30:00Z","expenses":{"lines":[{"title":"x","amount":"1"}],"balances":[]}}"#),
            ("place-on-game", #"{"title":"Pull","category":"game","subCategory":"Genshin Impact","start":"2026-12-09T12:30:00Z","locations":[{"name":"Cafe"}]}"#),
            ("negative-duration", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","durationSeconds":-10}"#),
            ("bad-frequency", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","recurrence":{"frequency":"hourly"}}"#),
            ("bad-interval", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","recurrence":{"frequency":"daily","interval":0}}"#),
            ("bad-weekday", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","recurrence":{"frequency":"weekly","daysOfWeek":[8]}}"#),
            ("bad-trigger", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","notifications":[{"triggerKind":"whenever"}]}"#),
            ("end-without-window", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","durationSeconds":3600,"notifications":[{"triggerKind":"relativeToEnd"}]}"#),
            ("unknown-field", #"{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z","mood":"fine"}"#),
            ("unknown-version", #"{"schemaVersion":2,"id":"ID","op":"add","fields":{"title":"Walk","category":"irl","start":"2026-12-09T12:30:00Z"}}"#)
        ]

        for (name, body) in cases {
            let before = try context.fetch(FetchDescriptor<Entry>()).count
            let id = UUID().uuidString
            let json = body.replacingOccurrences(of: "ID", with: id)
            writePending(id: id, json: json.contains("\"id\"") ? json : wrapping(id: id, fields: json))
            let receipts = NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder)
            XCTAssertEqual(receipts.first?.status, .rejected, name)
            XCTAssertFalse(receipts.first?.reason.isEmpty == true, name)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Entry>()).count, before, name)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: folder.appendingPathComponent("intents/rejected/\(id).json").path),
                name
            )
        }
    }

    func testEditUnknownIdAndIdChangeAreRejected() throws {
        NefarithSync.isEnabled = true
        let entry = Entry(title: "Walk", category: .irl, startDate: date(2026, 12, 8, 9, 0))
        context.insert(entry)
        try context.save()

        let missing = UUID().uuidString
        writePending(id: missing, json: """
        {"schemaVersion":1,"id":"\(missing)","op":"edit","entryId":"\(UUID().uuidString)","fields":{"start":"2026-12-09T13:00:00Z"}}
        """)
        var receipts = NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder)
        XCTAssertEqual(receipts.first?.status, .rejected)
        XCTAssertEqual(entry.title, "Walk")

        let changeID = UUID().uuidString
        writePending(id: changeID, json: """
        {"schemaVersion":1,"id":"\(changeID)","op":"edit","entryId":"\(entry.id.uuidString)","fields":{"id":"\(UUID().uuidString)","title":"Nope"}}
        """)
        receipts = NefarithSync.scanIntents(modelContext: context, entryStore: store, folder: folder)
        XCTAssertEqual(receipts.first?.status, .rejected)
        XCTAssertEqual(entry.title, "Walk")
        XCTAssertEqual(try context.fetch(FetchDescriptor<Entry>()).count, 1)
    }

    private func writePending(id: String, json: String) {
        let url = folder.appendingPathComponent("intents/pending/\(id).json")
        try! Data(json.utf8).write(to: url)
    }

    private func wrapping(id: String, fields: String) -> String {
        """
        {"schemaVersion":1,"id":"\(id)","op":"add","entryId":null,"fields":\(fields)}
        """
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
}
