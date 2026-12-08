# LifeOS: Nefarith sync

Implement this in the LifeOS repo. The shared contract is Nefarith’s [lifeos.md](file:///Users/surajmenon/codes/nefarith/docs/connectors/lifeos.md). Do not open a network server. Do not let any other app touch the SwiftData store.

## Outcome

- Settings can turn sync on and point at `iCloud Drive/LifeOS` (or any security-scoped folder).
- Every save of an entry, pity tracker, or notification rule rewrites `snapshot.json` in that folder.
- On launch and when the app becomes active, pending intents are checked, applied or rejected, and the user sees an **in-app** card with the exact change. Not a system notification.
- After apply, `snapshot.json` is written again so Nefarith sees the new rows.

## Files to add

| File | Role |
| --- | --- |
| `LifeOS/Services/NefarithSync.swift` | Folder bookmark, atomic snapshot write, intent scan |
| `LifeOS/Services/NefarithIntentApplier.swift` | Validate and apply `add` / `edit` through `EntryStore.save` |
| `LifeOS/Views/Settings/NefarithSyncSettingsView.swift` | Toggle, folder picker, last export time, last error |
| `LifeOS/Views/Nefarith/NefarithChangeCard.swift` | In-app review of what just changed |

Hook export from `EntryStore.markChanged()` (or the save paths that already call it), pity edits, and notification-rule saves. Debounce about 1–2 seconds so a burst of edits becomes one file. Also export on `scenePhase == .active`.

Store the folder with the same security-scoped bookmark pattern as `AutomaticBackup` / `BackupDestination`.

## Snapshot

Write `snapshot.json.tmp`, then rename to `snapshot.json`. Shape and `schemaVersion: 1` are in the contract. Use ISO-8601 instants in UTC. Enum values are the Swift `rawValue` strings (`irl`, `game`, `inGameEvents`, `Genshin Impact`, `fiftyFifty`, …), never the display name alone.

Ongoing: entries where `isEventWindow` is true and `endDate()` is still in the future, with `daysLeft` from `EventWindowPolicy`. Include the same rows the Ongoing tab would list for the current cycle.

Pity: every `PityTracker`. Do not invent pulls.

Notifications: every `NotificationRule` with `isActive == true`, plus `triggerSummary` as `fireHint` and the parent entry title.

Clip `notes` to 500 characters in the file.

If the folder bookmark is stale, set the settings error and skip the write. Do not crash.

## Intent apply

Scan `intents/pending/*.json` on launch and on becoming active.

For each file:

1. Decode `schemaVersion`, `id`, `op`, `entryId`, `fields`. Reject unknown versions and unknown keys you do not understand rather than dropping them silently: move the file to `intents/rejected/` with `reason`.
2. Run the checks below. Any failure rejects. Do not insert a half-valid entry.
3. On success, build or update the `Entry` and call `EntryStore.save(entry:modelContext:allEntries:)`. Move the intent to `intents/applied/` with a `changes` array.
4. Show `NefarithChangeCard` for that receipt. Keep the last 20 receipts in memory (and on the settings screen) until the user dismisses them.
5. Rewrite `snapshot.json`.

### Checks before an event is added or edited

Reject, with a plain `reason`, when:

- `title` is missing or blank on `add`.
- `start` is missing or not a date.
- `category` is not `irl`, `game`, or `entertainment`.
- `category` is `game` and `subCategory` is not one of `GameSubCategory.rawValue`.
- `eventType` is set and is not a `GameEventType.rawValue`, or it is set when `supportsEventType` would be false (entertainment, IRL, or game Other).
- `category` is `entertainment` and `subCategory` is not an `EntertainmentSubCategory.rawValue`.
- Expenses are present when `supportsExpense` would be false (not IRL, or the entry recurs).
- A location is present when `category` is not `irl`.
- `durationSeconds` is negative, or an event window is requested (`durationSeconds` ≥ `EventWindowPolicy.minimumDuration`) without a duration.
- Recurrence `frequency` is not a `RecurrenceFrequency.rawValue`, or `interval` is < 1.
- Weekly recurrence has weekday numbers outside 1–7.
- Notification `triggerKind` is not a `NotificationTriggerKind.rawValue`.
- `relativeToEnd` is set and the entry is not an event window.
- `edit` has an `entryId` that does not match an existing `Entry.id`.
- `edit` tries to change `id`.

Do not apply fields the contract does not list. Leave every other property of an edited entry as it is.

### In-app confirmation

`NefarithChangeCard` is a view inside LifeOS (sheet or banner on the root `ContentView`), not `UNUserNotificationCenter`.

It shows:

- Source line: “From Nefarith”.
- Applied or rejected.
- For a new event: title, category, game or entertainment type, event type, start, duration, place, expense lines, recurrence, notification hint.
- For an edit: one row per changed field, **from** value and **to** value, plus the event title and id so the user can see it was the right event.
- Rejected: the `reason` string.

Dismiss hides the card. It does not undo. Undo stays the normal LifeOS edit screen. The settings page lists recent receipts so a card dismissed by mistake can still be read.

## Settings

**Settings › Nefarith**

- Sync on/off. Off means no snapshot writes and no intent reads.
- Folder picker. Show the last path component.
- Last export time, last apply time, last error.
- Recent receipts (title, applied/rejected, time).

## Tests

- Snapshot round-trip: one IRL entry with a place and an expense, one Genshin in-game event, one pity tracker, one notification rule. Decode the JSON and check raw values.
- Atomic write: a reader never sees a truncated file (rename).
- Intent add happy path calls `EntryStore.save` and the new id is in the next snapshot.
- Intent edit changes only `start` and the receipt `changes` list from/to.
- Each reject check above leaves SwiftData unchanged and writes `rejected/`.
- Sync off writes nothing.

## Out of scope

Pity edits from Nefarith. Deleting events from Nefarith. A localhost server. Importing `snapshot.json` as if it were a backup.
