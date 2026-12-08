import Foundation
import SwiftData

/// Validates a Nefarith intent and applies `add` / `edit` through `EntryStore.save`.
/// A failed check rejects the whole file. Nothing half-written is inserted.
@MainActor
enum NefarithIntentApplier {
    private static let topLevelKeys: Set<String> = [
        "schemaVersion", "id", "op", "createdAt", "source", "entryId", "readBack", "fields"
    ]
    private static let fieldKeys: Set<String> = [
        "title", "category", "subCategory", "eventType", "start", "isAllDay",
        "durationSeconds", "notes", "locations", "expenses", "recurrence", "notifications"
    ]
    private static let locationKeys: Set<String> = ["name", "latitude", "longitude"]
    private static let expenseKeys: Set<String> = ["lines", "balances"]
    private static let lineKeys: Set<String> = ["title", "amount"]
    private static let balanceKeys: Set<String> = ["person", "amount"]
    private static let recurrenceKeys: Set<String> = ["frequency", "interval", "daysOfWeek", "end", "occurrenceCount"]
    private static let notificationKeys: Set<String> = [
        "triggerKind", "triggerDate", "triggerInterval", "messageTemplate", "isActive"
    ]

    static func process(
        file: URL,
        folder: URL,
        modelContext: ModelContext,
        entryStore: EntryStore,
        now: Date
    ) -> NefarithReceipt {
        let fallbackID = file.deletingPathExtension().lastPathComponent
        let receipt: NefarithReceipt
        do {
            let data = try Data(contentsOf: file)
            let object = try jsonObject(data)
            receipt = try apply(
                object: object,
                fallbackID: fallbackID,
                modelContext: modelContext,
                entryStore: entryStore,
                now: now
            )
        } catch let reason as IntentRejection {
            receipt = makeReceipt(
                id: reason.intentID ?? fallbackID,
                status: .rejected,
                entryId: reason.entryID,
                title: reason.title ?? "Event",
                reason: reason.reason,
                changes: [],
                lines: [reason.reason],
                now: now
            )
        } catch {
            receipt = makeReceipt(
                id: fallbackID,
                status: .rejected,
                entryId: nil,
                title: "Event",
                reason: error.localizedDescription,
                changes: [],
                lines: [error.localizedDescription],
                now: now
            )
        }

        let destination = folder
            .appendingPathComponent("intents/\(receipt.status.rawValue)", isDirectory: true)
            .appendingPathComponent("\(receipt.id).json")
        writeReceiptFile(receipt, to: destination)
        try? FileManager.default.removeItem(at: file)
        return receipt
    }

    // MARK: - Apply

    private static func apply(
        object: [String: Any],
        fallbackID: String,
        modelContext: ModelContext,
        entryStore: EntryStore,
        now: Date
    ) throws -> NefarithReceipt {
        try rejectUnknownKeys(in: object, allowed: topLevelKeys, label: "field")

        guard let version = number(object["schemaVersion"]).map({ Int($0) }), version == NefarithSync.schemaVersion else {
            let seen = object["schemaVersion"].map { "\($0)" } ?? "missing"
            throw IntentRejection(intentID: string(object["id"]) ?? fallbackID, reason: "Unsupported schema version \(seen).")
        }
        guard let intentID = string(object["id"]), !intentID.isEmpty else {
            throw IntentRejection(intentID: fallbackID, reason: "The intent is missing an id.")
        }
        guard let op = string(object["op"]) else {
            throw IntentRejection(intentID: intentID, reason: "The intent is missing an operation.")
        }
        guard op == "add" || op == "edit" else {
            throw IntentRejection(intentID: intentID, reason: "Only add and edit are supported.")
        }
        guard let fields = object["fields"] as? [String: Any] else {
            throw IntentRejection(intentID: intentID, reason: "The intent is missing fields.")
        }
        try rejectUnknownKeys(in: fields, allowed: fieldKeys, label: "event field", intentID: intentID)

        if fields.keys.contains("id") {
            throw IntentRejection(intentID: intentID, reason: "The event id cannot be changed.")
        }

        let existing: Entry?
        if op == "edit" {
            guard let rawID = string(object["entryId"]), let uuid = UUID(uuidString: rawID) else {
                throw IntentRejection(intentID: intentID, reason: "Edit needs the event id.")
            }
            let all = (try? modelContext.fetch(FetchDescriptor<Entry>())) ?? []
            guard let match = all.first(where: { $0.id == uuid }) else {
                throw IntentRejection(intentID: intentID, entryID: rawID, reason: "No event matches that id.")
            }
            existing = match
        } else {
            if object["entryId"] != nil && !(object["entryId"] is NSNull) {
                // add carries entryId: null in the contract. A real id on add is ignored as the store assigns one.
            }
            existing = nil
        }

        let proposal = try proposal(from: fields, existing: existing, intentID: intentID, op: op)
        let lines = summaryLines(for: proposal, op: op)
        let changes = changeList(from: fields, existing: existing, proposal: proposal, op: op)

        let entry = try write(proposal, existing: existing, modelContext: modelContext, entryStore: entryStore)

        return makeReceipt(
            id: intentID,
            status: .applied,
            entryId: entry.id.uuidString,
            title: entry.title,
            reason: "",
            changes: changes,
            lines: lines,
            now: now
        )
    }

    private static func proposal(
        from fields: [String: Any],
        existing: Entry?,
        intentID: String,
        op: String
    ) throws -> Proposal {
        var proposal = Proposal(existing: existing)

        if fields.keys.contains("title") {
            proposal.title = string(fields["title"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if op == "add", proposal.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw IntentRejection(intentID: intentID, reason: "A title is required.")
        }
        if fields.keys.contains("title"), proposal.title.isEmpty {
            throw IntentRejection(intentID: intentID, title: existing?.title, reason: "A title is required.")
        }

        if fields.keys.contains("category") {
            guard let raw = string(fields["category"]), let category = EntryCategory(rawValue: raw) else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Category must be irl, game, or entertainment.")
            }
            proposal.category = category
        } else if op == "add" {
            throw IntentRejection(intentID: intentID, title: proposal.title, reason: "A category is required.")
        }

        if fields.keys.contains("subCategory") {
            proposal.subCategory = string(fields["subCategory"])
        }
        if fields.keys.contains("eventType") {
            if fields["eventType"] is NSNull {
                proposal.eventTypeRaw = nil
            } else if let raw = string(fields["eventType"]) {
                proposal.eventTypeRaw = raw
            } else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Event type is not a known value.")
            }
        }

        if fields.keys.contains("start") {
            guard let raw = string(fields["start"]), let date = NefarithJSON.date(from: raw) else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Start is missing or is not a date.")
            }
            proposal.start = date
            proposal.startProvided = true
        } else if op == "add" {
            throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Start is missing or is not a date.")
        }

        if fields.keys.contains("isAllDay") {
            guard let flag = fields["isAllDay"] as? Bool else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "isAllDay must be true or false.")
            }
            proposal.isAllDay = flag
        }
        if proposal.isAllDay, fields.keys.contains("start") || fields.keys.contains("isAllDay") {
            proposal.start = Calendar.current.startOfDay(for: proposal.start)
        }

        if fields.keys.contains("durationSeconds") {
            if fields["durationSeconds"] is NSNull {
                proposal.duration = nil
            } else if let seconds = number(fields["durationSeconds"]) {
                if seconds < 0 {
                    throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Duration cannot be negative.")
                }
                proposal.duration = seconds
            } else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Duration has to be a number of seconds.")
            }
        }

        if fields.keys.contains("notes") {
            if fields["notes"] is NSNull {
                proposal.notes = nil
            } else if let notes = string(fields["notes"]) {
                proposal.notes = notes
            } else {
                throw IntentRejection(intentID: intentID, title: proposal.title, reason: "Notes must be text.")
            }
        }

        if fields.keys.contains("locations") {
            proposal.locations = try locations(fields["locations"], intentID: intentID, title: proposal.title)
            proposal.locationsProvided = true
        }
        if fields.keys.contains("expenses") {
            proposal.expenses = try expenses(fields["expenses"], intentID: intentID, title: proposal.title)
            proposal.expensesProvided = true
        }
        if fields.keys.contains("recurrence") {
            proposal.recurrence = try recurrence(fields["recurrence"], intentID: intentID, title: proposal.title)
            proposal.recurrenceProvided = true
        }
        if fields.keys.contains("notifications") {
            proposal.notifications = try notifications(fields["notifications"], intentID: intentID, title: proposal.title)
            proposal.notificationsProvided = true
        }

        try validate(proposal, intentID: intentID)
        return proposal
    }

    private static func validate(_ proposal: Proposal, intentID: String) throws {
        let title = proposal.title
        switch proposal.category {
        case .game:
            guard let raw = proposal.subCategory, GameSubCategory(rawValue: raw) != nil else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Pick a game: Genshin Impact, Honkai Star Rail, Wuthering Waves, or Other.")
            }
        case .entertainment:
            guard let raw = proposal.subCategory, EntertainmentSubCategory(rawValue: raw) != nil else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Pick an entertainment type: Anime, Manga, Manhwa, Book, or Show.")
            }
        case .irl:
            break
        }

        let game = proposal.category == .game ? proposal.subCategory.flatMap(GameSubCategory.init(rawValue:)) : nil
        let allowsEventType = proposal.category == .game && (game?.supportsEventType ?? false)
        if let eventType = proposal.eventTypeRaw {
            guard GameEventType(rawValue: eventType) != nil else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Event type is not a known value.")
            }
            guard allowsEventType else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Event type only applies to Genshin Impact, Honkai Star Rail, and Wuthering Waves.")
            }
        }

        let hasRecurrence = proposal.recurrence != nil
        let allowsExpense = proposal.category == .irl && !hasRecurrence
        if proposal.expenses != nil, !allowsExpense {
            throw IntentRejection(intentID: intentID, title: title, reason: "Expenses only belong on one-time IRL plans.")
        }

        if !proposal.locations.isEmpty, proposal.category != .irl {
            throw IntentRejection(intentID: intentID, title: title, reason: "A place only belongs on an IRL plan.")
        }

        if let duration = proposal.duration, duration < 0 {
            throw IntentRejection(intentID: intentID, title: title, reason: "Duration cannot be negative.")
        }
        let isWindow = proposal.recurrence == nil && (proposal.duration ?? 0) >= EventWindowPolicy.minimumDuration
        if proposal.duration == nil, proposal.notifications.contains(where: { $0.triggerKind == .relativeToEnd }) {
            throw IntentRejection(intentID: intentID, title: title, reason: "A reminder relative to the end needs an event window duration.")
        }

        let allowsNotifications = proposal.category == .irl || (game?.supportsNotifications ?? false)
        if !proposal.notifications.isEmpty, !allowsNotifications {
            throw IntentRejection(intentID: intentID, title: title, reason: "Reminders are only for IRL plans and Genshin, Star Rail, or Wuthering Waves.")
        }
        if proposal.notifications.contains(where: { $0.triggerKind == .relativeToEnd }), !isWindow {
            throw IntentRejection(intentID: intentID, title: title, reason: "A reminder relative to the end needs an event window longer than a day, without a repeat.")
        }
    }

    private static func write(
        _ proposal: Proposal,
        existing: Entry?,
        modelContext: ModelContext,
        entryStore: EntryStore
    ) throws -> Entry {
        let entry: Entry
        if let existing {
            entry = existing
            entry.title = proposal.title
            entry.category = proposal.category
            entry.subCategory = proposal.subCategory
            entry.eventTypeRaw = proposal.eventTypeRaw
            entry.startDate = proposal.start
            entry.isAllDay = proposal.isAllDay
            entry.duration = proposal.duration
            entry.notes = proposal.notes
        } else {
            entry = Entry(
                title: proposal.title,
                category: proposal.category,
                subCategory: proposal.subCategory,
                startDate: proposal.start,
                isAllDay: proposal.isAllDay,
                duration: proposal.duration,
                notes: proposal.notes,
                isCompletable: proposal.category == .game && (proposal.subCategory.flatMap(GameSubCategory.init(rawValue:))?.defaultCompletable ?? false),
                eventTypeRaw: proposal.eventTypeRaw
            )
            modelContext.insert(entry)
        }

        if proposal.locationsProvided || existing == nil {
            replaceLocations(proposal.locations, on: entry, modelContext: modelContext)
        }
        if proposal.expensesProvided || existing == nil {
            replaceExpenses(proposal.expenses, on: entry, modelContext: modelContext)
        }
        if proposal.recurrenceProvided || existing == nil {
            replaceRecurrence(proposal.recurrence, on: entry, modelContext: modelContext)
        }
        if proposal.notificationsProvided || existing == nil {
            replaceNotifications(proposal.notifications, on: entry, modelContext: modelContext)
        }

        try modelContext.save()
        let all = (try? modelContext.fetch(FetchDescriptor<Entry>())) ?? [entry]
        entryStore.save(entry: entry, modelContext: modelContext, allEntries: all)
        return entry
    }

    // MARK: - Nested parsers

    private static func locations(_ value: Any?, intentID: String, title: String) throws -> [Place] {
        if value is NSNull { return [] }
        guard let rows = value as? [[String: Any]] else {
            throw IntentRejection(intentID: intentID, title: title, reason: "Locations must be a list.")
        }
        return try rows.map { row in
            try rejectUnknownKeys(in: row, allowed: locationKeys, label: "location field", intentID: intentID, title: title)
            guard let name = string(row["name"]), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Each place needs a name.")
            }
            let latitude = row.keys.contains("latitude") && !(row["latitude"] is NSNull) ? number(row["latitude"]) : nil
            let longitude = row.keys.contains("longitude") && !(row["longitude"] is NSNull) ? number(row["longitude"]) : nil
            if (latitude == nil) != (longitude == nil) {
                throw IntentRejection(intentID: intentID, title: title, reason: "A place needs both coordinates, or neither.")
            }
            return Place(name: name, latitude: latitude, longitude: longitude)
        }
    }

    private static func expenses(_ value: Any?, intentID: String, title: String) throws -> ExpensePlan? {
        if value is NSNull || value == nil { return nil }
        guard let object = value as? [String: Any] else {
            throw IntentRejection(intentID: intentID, title: title, reason: "Expenses must be an object.")
        }
        try rejectUnknownKeys(in: object, allowed: expenseKeys, label: "expense field", intentID: intentID, title: title)
        let lineRows = object["lines"] as? [[String: Any]] ?? []
        let balanceRows = object["balances"] as? [[String: Any]] ?? []
        if object["lines"] != nil && !(object["lines"] is [[String: Any]]) && !(object["lines"] is NSNull) {
            throw IntentRejection(intentID: intentID, title: title, reason: "Expense lines must be a list.")
        }
        let lines = try lineRows.map { row -> ExpenseItem in
            try rejectUnknownKeys(in: row, allowed: lineKeys, label: "expense line field", intentID: intentID, title: title)
            guard let amount = decimal(row["amount"]) else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Each expense line needs an amount.")
            }
            return ExpenseItem(title: string(row["title"]) ?? "", amount: amount)
        }
        let balances = try balanceRows.map { row -> BalanceItem in
            try rejectUnknownKeys(in: row, allowed: balanceKeys, label: "balance field", intentID: intentID, title: title)
            guard let person = string(row["person"]), !person.isEmpty else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Each balance needs a person.")
            }
            guard let amount = decimal(row["amount"]) else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Each balance needs an amount.")
            }
            return BalanceItem(person: person, amount: amount)
        }
        return ExpensePlan(lines: lines, balances: balances)
    }

    private static func recurrence(_ value: Any?, intentID: String, title: String) throws -> RepeatPlan? {
        if value is NSNull || value == nil { return nil }
        guard let object = value as? [String: Any] else {
            throw IntentRejection(intentID: intentID, title: title, reason: "Recurrence must be an object.")
        }
        try rejectUnknownKeys(in: object, allowed: recurrenceKeys, label: "recurrence field", intentID: intentID, title: title)
        guard let raw = string(object["frequency"]), let frequency = RecurrenceFrequency(rawValue: raw) else {
            throw IntentRejection(intentID: intentID, title: title, reason: "Recurrence frequency is not a known value.")
        }
        let interval: Int
        if object.keys.contains("interval") {
            guard let value = number(object["interval"]).map({ Int($0) }) else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Recurrence interval must be a whole number.")
            }
            if value < 1 {
                throw IntentRejection(intentID: intentID, title: title, reason: "Recurrence interval must be at least 1.")
            }
            interval = value
        } else {
            interval = 1
        }
        var days: Set<Weekday>?
        if object.keys.contains("daysOfWeek"), !(object["daysOfWeek"] is NSNull) {
            guard let rawDays = object["daysOfWeek"] as? [Any] else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Weekdays must be numbers from 1 to 7.")
            }
            let weekdayNumbers = rawDays.compactMap { number($0).map { Int($0) } }
            guard weekdayNumbers.count == rawDays.count else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Weekdays must be numbers from 1 to 7.")
            }
            if weekdayNumbers.contains(where: { !(1...7).contains($0) }) {
                throw IntentRejection(intentID: intentID, title: title, reason: "Weekdays must be numbers from 1 to 7.")
            }
            days = Set(weekdayNumbers.compactMap(Weekday.init(rawValue:)))
        }
        var end: Date?
        if let rawEnd = string(object["end"]) {
            guard let date = NefarithJSON.date(from: rawEnd) else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Recurrence end is not a date.")
            }
            end = date
        }
        let count = number(object["occurrenceCount"]).map { Int($0) }
        return RepeatPlan(frequency: frequency, interval: interval, daysOfWeek: days, end: end, occurrenceCount: count)
    }

    private static func notifications(_ value: Any?, intentID: String, title: String) throws -> [Reminder] {
        if value is NSNull { return [] }
        guard let rows = value as? [[String: Any]] else {
            throw IntentRejection(intentID: intentID, title: title, reason: "Notifications must be a list.")
        }
        return try rows.map { row in
            try rejectUnknownKeys(in: row, allowed: notificationKeys, label: "notification field", intentID: intentID, title: title)
            guard let raw = string(row["triggerKind"]), let kind = NotificationTriggerKind(rawValue: raw) else {
                throw IntentRejection(intentID: intentID, title: title, reason: "Notification trigger is not a known value.")
            }
            let triggerDate = string(row["triggerDate"]).flatMap(NefarithJSON.date(from:))
            if row.keys.contains("triggerDate"), !(row["triggerDate"] is NSNull), triggerDate == nil {
                throw IntentRejection(intentID: intentID, title: title, reason: "Notification time is not a date.")
            }
            let interval = row.keys.contains("triggerInterval") ? number(row["triggerInterval"]) : nil
            return Reminder(
                triggerKind: kind,
                triggerDate: triggerDate,
                triggerInterval: interval,
                messageTemplate: string(row["messageTemplate"]) ?? "Reminder: {title}",
                isActive: (row["isActive"] as? Bool) ?? true
            )
        }
    }

    // MARK: - Model writes

    private static func replaceLocations(_ places: [Place], on entry: Entry, modelContext: ModelContext) {
        for place in entry.locations {
            modelContext.delete(place)
        }
        entry.locations.removeAll()
        for place in places {
            let location = LocationEntry(name: place.name, latitude: place.latitude, longitude: place.longitude)
            location.entry = entry
            entry.locations.append(location)
            modelContext.insert(location)
        }
    }

    private static func replaceExpenses(_ plan: ExpensePlan?, on entry: Entry, modelContext: ModelContext) {
        for line in entry.expenseLines { modelContext.delete(line) }
        for balance in entry.expenseBalances { modelContext.delete(balance) }
        entry.expenseLines.removeAll()
        entry.expenseBalances.removeAll()
        guard let plan else {
            entry.trackExpense = false
            return
        }
        entry.trackExpense = true
        for item in plan.lines {
            let line = ExpenseLine(title: item.title, amount: item.amount)
            line.entry = entry
            entry.expenseLines.append(line)
            modelContext.insert(line)
        }
        for item in plan.balances {
            let balance = ExpenseBalance(personName: item.person, amount: item.amount)
            balance.entry = entry
            entry.expenseBalances.append(balance)
            modelContext.insert(balance)
        }
    }

    private static func replaceRecurrence(_ plan: RepeatPlan?, on entry: Entry, modelContext: ModelContext) {
        if let existing = entry.recurrence {
            modelContext.delete(existing)
            entry.recurrence = nil
        }
        guard let plan else { return }
        let rule = RecurrenceRule(
            frequency: plan.frequency,
            interval: plan.interval,
            daysOfWeek: plan.daysOfWeek,
            endDate: plan.end,
            occurrenceCount: plan.occurrenceCount
        )
        rule.entry = entry
        entry.recurrence = rule
        modelContext.insert(rule)
    }

    private static func replaceNotifications(_ reminders: [Reminder], on entry: Entry, modelContext: ModelContext) {
        for rule in entry.notificationRules { modelContext.delete(rule) }
        entry.notificationRules.removeAll()
        for reminder in reminders {
            let rule = NotificationRule(
                triggerKind: reminder.triggerKind,
                triggerDate: reminder.triggerDate,
                triggerInterval: reminder.triggerInterval,
                messageTemplate: reminder.messageTemplate,
                isActive: reminder.isActive
            )
            rule.entry = entry
            entry.notificationRules.append(rule)
            modelContext.insert(rule)
        }
    }

    // MARK: - Receipt text

    private static func changeList(
        from fields: [String: Any],
        existing: Entry?,
        proposal: Proposal,
        op: String
    ) -> [NefarithFieldChange] {
        if op == "add" {
            return fields.keys.sorted().map { key in
                NefarithFieldChange(field: key, from: nil, to: display(key, proposal: proposal))
            }
        }
        guard let existing else { return [] }
        return fields.keys.sorted().compactMap { key in
            let before = display(key, entry: existing)
            let after = display(key, proposal: proposal)
            guard before != after else { return nil }
            return NefarithFieldChange(field: key, from: before, to: after)
        }
    }

    private static func summaryLines(for proposal: Proposal, op: String) -> [String] {
        var lines = [
            proposal.category.displayName,
            proposal.subCategory,
            proposal.eventTypeRaw.flatMap { GameEventType(rawValue: $0)?.displayName }
        ].compactMap { $0 }
        lines.append(formatted(proposal.start, allDay: proposal.isAllDay))
        if let duration = proposal.duration {
            lines.append(durationText(duration))
        }
        if let place = proposal.locations.first?.name {
            lines.append(place)
        }
        if let expenses = proposal.expenses, !expenses.lines.isEmpty {
            let total = expenses.lines.reduce(Decimal(0)) { $0 + $1.amount }
            lines.append("Spent \(NefarithJSON.decimalString(total))")
        }
        if let recurrence = proposal.recurrence {
            lines.append(recurrence.frequency.rawValue)
        }
        if let hint = proposal.notifications.first {
            lines.append(hint.triggerKind.displayName)
        }
        if op == "edit" { return lines }
        return lines
    }

    private static func display(_ key: String, entry: Entry) -> String? {
        switch key {
        case "title": return entry.title
        case "category": return entry.category.rawValue
        case "subCategory": return entry.subCategory
        case "eventType": return entry.eventTypeRaw
        case "start": return NefarithJSON.string(from: entry.startDate)
        case "isAllDay": return entry.isAllDay ? "true" : "false"
        case "durationSeconds": return entry.duration.map { String(Int($0.rounded())) }
        case "notes": return entry.notes
        case "locations": return entry.locations.map(\.name).joined(separator: ", ")
        case "expenses":
            return entry.hasExpense ? NefarithJSON.decimalString(entry.expenseTotal) : nil
        case "recurrence": return entry.recurrence?.frequency.rawValue
        case "notifications": return entry.notificationRules.first?.triggerKind.rawValue
        default: return nil
        }
    }

    private static func display(_ key: String, proposal: Proposal) -> String? {
        switch key {
        case "title": return proposal.title
        case "category": return proposal.category.rawValue
        case "subCategory": return proposal.subCategory
        case "eventType": return proposal.eventTypeRaw
        case "start": return NefarithJSON.string(from: proposal.start)
        case "isAllDay": return proposal.isAllDay ? "true" : "false"
        case "durationSeconds": return proposal.duration.map { String(Int($0.rounded())) }
        case "notes": return proposal.notes
        case "locations": return proposal.locations.map(\.name).joined(separator: ", ")
        case "expenses":
            return proposal.expenses.map { NefarithJSON.decimalString($0.lines.reduce(Decimal(0)) { $0 + $1.amount }) }
        case "recurrence": return proposal.recurrence?.frequency.rawValue
        case "notifications": return proposal.notifications.first?.triggerKind.rawValue
        default: return nil
        }
    }

    private static func formatted(_ date: Date, allDay: Bool) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = allDay ? .none : .short
        return formatter.string(from: date)
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        if duration >= 86_400 {
            let days = Int((duration / 86_400).rounded())
            return "\(days) day\(days == 1 ? "" : "s")"
        }
        let minutes = Int((duration / 60).rounded())
        return "\(minutes) min"
    }

    private static func makeReceipt(
        id: String,
        status: NefarithReceipt.Status,
        entryId: String?,
        title: String,
        reason: String,
        changes: [NefarithFieldChange],
        lines: [String],
        now: Date
    ) -> NefarithReceipt {
        NefarithReceipt(
            id: id,
            status: status,
            entryId: entryId,
            entryTitle: title,
            reason: reason,
            changes: changes,
            summaryLines: lines,
            createdAt: now,
            dismissed: false
        )
    }

    private static func writeReceiptFile(_ receipt: NefarithReceipt, to url: URL) {
        let file = ReceiptFile(
            intentId: receipt.id,
            status: receipt.status.rawValue,
            entryId: receipt.entryId,
            reason: receipt.reason,
            changes: receipt.changes
        )
        guard let data = try? NefarithJSON.encoder.encode(file) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - JSON helpers

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IntentRejection(reason: "The intent is not a JSON object.")
        }
        return object
    }

    private static func rejectUnknownKeys(
        in object: [String: Any],
        allowed: Set<String>,
        label: String,
        intentID: String? = nil,
        title: String? = nil
    ) throws {
        let unknown = object.keys.filter { !allowed.contains($0) }.sorted()
        if let key = unknown.first {
            throw IntentRejection(intentID: intentID, title: title, reason: "Unknown \(label) “\(key)”.")
        }
    }

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    private static func decimal(_ value: Any?) -> Decimal? {
        if let string = value as? String { return Decimal(string: string) }
        if let number = value as? NSNumber { return number.decimalValue }
        return nil
    }

    private struct IntentRejection: Error {
        var intentID: String?
        var entryID: String?
        var title: String?
        var reason: String
    }

    private struct ReceiptFile: Codable {
        var intentId: String
        var status: String
        var entryId: String?
        var reason: String
        var changes: [NefarithFieldChange]
    }

    private struct Proposal {
        var title: String
        var category: EntryCategory
        var subCategory: String?
        var eventTypeRaw: String?
        var start: Date
        var startProvided: Bool
        var isAllDay: Bool
        var duration: TimeInterval?
        var notes: String?
        var locations: [Place]
        var locationsProvided: Bool
        var expenses: ExpensePlan?
        var expensesProvided: Bool
        var recurrence: RepeatPlan?
        var recurrenceProvided: Bool
        var notifications: [Reminder]
        var notificationsProvided: Bool

        init(existing: Entry?) {
            if let existing {
                title = existing.title
                category = existing.category
                subCategory = existing.subCategory
                eventTypeRaw = existing.eventTypeRaw
                start = existing.startDate
                startProvided = true
                isAllDay = existing.isAllDay
                duration = existing.duration
                notes = existing.notes
                locations = existing.locations.map {
                    Place(name: $0.name, latitude: $0.latitude, longitude: $0.longitude)
                }
                expenses = existing.hasExpense
                    ? ExpensePlan(
                        lines: existing.expenseLines.map { ExpenseItem(title: $0.title, amount: $0.amount) },
                        balances: existing.expenseBalances.map { BalanceItem(person: $0.personName, amount: $0.amount) }
                    )
                    : nil
                recurrence = existing.recurrence.map {
                    RepeatPlan(
                        frequency: $0.frequency,
                        interval: $0.interval,
                        daysOfWeek: $0.daysOfWeek,
                        end: $0.endDate,
                        occurrenceCount: $0.occurrenceCount
                    )
                }
                notifications = existing.notificationRules.map {
                    Reminder(
                        triggerKind: $0.triggerKind,
                        triggerDate: $0.triggerDate,
                        triggerInterval: $0.triggerInterval,
                        messageTemplate: $0.messageTemplate,
                        isActive: $0.isActive
                    )
                }
            } else {
                title = ""
                category = .irl
                subCategory = nil
                eventTypeRaw = nil
                start = .now
                startProvided = false
                isAllDay = false
                duration = nil
                notes = nil
                locations = []
                expenses = nil
                recurrence = nil
                notifications = []
            }
            locationsProvided = false
            expensesProvided = false
            recurrenceProvided = false
            notificationsProvided = false
        }
    }

    private struct Place {
        var name: String
        var latitude: Double?
        var longitude: Double?
    }

    private struct ExpensePlan {
        var lines: [ExpenseItem]
        var balances: [BalanceItem]
    }

    private struct ExpenseItem {
        var title: String
        var amount: Decimal
    }

    private struct BalanceItem {
        var person: String
        var amount: Decimal
    }

    private struct RepeatPlan {
        var frequency: RecurrenceFrequency
        var interval: Int
        var daysOfWeek: Set<Weekday>?
        var end: Date?
        var occurrenceCount: Int?
    }

    private struct Reminder {
        var triggerKind: NotificationTriggerKind
        var triggerDate: Date?
        var triggerInterval: TimeInterval?
        var messageTemplate: String
        var isActive: Bool
    }
}
