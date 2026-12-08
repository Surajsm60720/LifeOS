import SwiftUI

/// Review of what Nefarith asked LifeOS to change. Shown after the app is already open.
struct NefarithChangesView: View {
    let receipts: [NefarithReceipt]
    var onDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(receipts.count == 1 ? "1 change" : "\(receipts.count) changes")
                        .font(.subheadline)
                        .foregroundStyle(LifeOSTheme.softText)

                    ForEach(receipts) { receipt in
                        changeRow(receipt)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(LifeOSTheme.canvas)
            .navigationTitle("From Nefarith")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        .tint(LifeOSTheme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func changeRow(_ receipt: NefarithReceipt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(statusLabel(receipt))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(receipt.status == .applied ? LifeOSTheme.accent : .orange)
                Spacer(minLength: 8)
            }

            Text(receipt.entryTitle)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)

            if receipt.status == .rejected {
                Text(receipt.reason)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if receipt.changes.allSatisfy({ $0.from == nil }) {
                ForEach(receipt.summaryLines, id: \.self) { line in
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(LifeOSTheme.softText)
                        .lineLimit(2)
                }
            } else {
                ForEach(receipt.changes) { change in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fieldLabel(change.field))
                            .font(.caption)
                            .foregroundStyle(LifeOSTheme.softText)
                        Text("\(shown(change.field, change.from))  →  \(shown(change.field, change.to))")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(3)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LifeOSTheme.elevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func statusLabel(_ receipt: NefarithReceipt) -> String {
        if receipt.status == .rejected { return "Not saved" }
        if receipt.changes.allSatisfy({ $0.from == nil }) { return "Added" }
        return "Updated"
    }

    private func fieldLabel(_ field: String) -> String {
        switch field {
        case "title": "Title"
        case "category": "Category"
        case "subCategory": "Type"
        case "eventType": "Event"
        case "start": "When"
        case "isAllDay": "All day"
        case "durationSeconds": "Length"
        case "notes": "Notes"
        case "locations": "Place"
        case "expenses": "Spent"
        case "recurrence": "Repeats"
        case "notifications": "Reminder"
        default: field
        }
    }

    private func shown(_ field: String, _ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "None" }
        if field == "start" || field == "end", let date = NefarithJSON.date(from: raw) {
            return "\(DateFormatting.recapLine.string(from: date)), \(DateFormatting.timeOfDay.string(from: date))"
        }
        if field == "isAllDay" {
            return raw == "true" ? "Yes" : "No"
        }
        if field == "durationSeconds", let seconds = Double(raw) {
            if seconds >= 86_400 {
                let days = Int((seconds / 86_400).rounded())
                return "\(days) day\(days == 1 ? "" : "s")"
            }
            let minutes = max(1, Int((seconds / 60).rounded()))
            return "\(minutes) min"
        }
        if field == "category", let category = EntryCategory(rawValue: raw) {
            return category.displayName
        }
        if field == "eventType", let eventType = GameEventType(rawValue: raw) {
            return eventType.displayName
        }
        return raw
    }
}
