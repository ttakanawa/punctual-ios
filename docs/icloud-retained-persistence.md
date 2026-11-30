# iCloud current-value sync

## Local storage and account isolation

[RetainedReminderRepository](../Packages/NotificationManagerCore/Sources/NotificationManagerPersistence/RetainedCloud/RetainedReminderRepository.swift#L5)
stores one current value or deletion marker per stable ID in the account-independent
`.current-v2.json` archive beside the SwiftData store. Each write prepares and
syncs a temporary file before an atomic replacement. A shared actor serializes
writes across app scenes. The reminder list, notification scheduler and Widget
project from the durable local values while sync is off, unavailable or waiting
for a decision. Options selected in a comparison are saved separately from
reminder values.

The switch is a device preference. If the account origin is unknown or the
currently signed-in account differs from the approved one, the app asks before
comparison. Declining leaves the switch off. Sync state is scoped to the
container, build environment and CloudKit user record. A sign-out, account
change or disabled sync invalidates work already in flight.

## Comparison and write protocol

[RetainedCloudSyncService](../Packages/NotificationManagerCore/Sources/NotificationManagerPersistence/RetainedCloud/RetainedCloudSyncService.swift#L6)
reads every page of the private zone before replacing the comparison snapshot.
Launch, foreground, local edits, reachability recovery, Retry and CloudKit
zone notifications trigger a pass. Each pass starts with a fresh zone snapshot.
This keeps absence handling simple at the cost of rereading the current records.

On first sync or after turning sync back on, each differing reminder gets its
own comparison. Pick the local or iCloud value for each differing field and
confirm once. One-sided records are separate from explicit deletion markers.
Selecting a missing side skips that pair while retaining any existing local
copy. Selecting a deletion requires an explicit deletion confirmation. A
missing formerly agreed record or lost zone requires review before republishing.
The comparison persists choices against both versions and checks the latest
local generation, CloudKit change tag and account at confirmation.

Valid schedules split into editable fields. Mixed schedules pass the schedule
codec and aggregate validator before commit. Opaque schedules and display
customization are selected as complete byte values. Tag assignments are scoped
to the reminder. Shared tag records and global display settings have their own
comparisons, and a shared tag with live references cannot be deleted.

During established sync, one-sided edits relative to a known agreement can
sync automatically. Concurrent edits and delete-versus-edit conflicts require
review. Confirming a reminder commits the local value and, when needed, a
durable upload intent together. [The reconciliation code](../Packages/NotificationManagerCore/Sources/NotificationManagerPersistence/RetainedCloud/CurrentSyncRepository.swift#L17)
tracks each intent's local generation and expected server tag. If an operation
is retried after its server write succeeded, the next fetch recognizes that
value. A changed server tag causes a new comparison. An acknowledgment advances
the baseline for its upload and leaves later local edits intact.

## CloudKit schema

Use a private custom zone named `PunctualCurrentV1` with one record type of the
same name. Record names are `reminder/<UUID>`, `tag/<UUID>` and
`customization/global`. The same record ID is used for edits, deletion and
explicit revival. Updates use the fetched system fields with the conditional
save policy. The private zone change feed needs no custom indexes.
[Conditional save policy](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged)

| Fields | Encrypted CloudKit type | Records |
| ------ | ----------------------- | ------- |
| `deleted` | Int(64), 0 or 1 | All |
| `title`, `notes`, `url` | String | Reminder. Notes and URL are optional. |
| `enabled` | Int(64), 0 or 1 | Reminder |
| `schedule` | Bytes | Reminder schedule data |
| `tags` | String List | Reminder. Omitted when empty. |
| `display` | Bytes | Reminder override or global display data |
| `tagName`, `tagNormalized`, `tagNormalization` | String | Tag |
| `created`, `updated` | Date/Time | Reminder and tag |

A tombstone carries only `deleted`. CloudKit stores the change tag and record
identity as system fields. [Encrypted record fields](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues)

## Read-only compatibility

The old SQLite store still opens with its automatic CloudKit mirror disabled.
First launch creates the new local archive from the retained V1 archive when
present, or from SQLite when V1 has never copied it. The visible V1 heads
preserve the reminders already shown on the device. Unresolved alternate
heads are kept as comparison candidates. The original SQLite and V1 files are
preserved. An unreadable archive fails through the existing recovery screen.

After account approval, one complete read captures the old
`PunctualRetainedV1` and Core Data zones for that account. The
[legacy decoder](../Packages/NotificationManagerCore/Sources/NotificationManagerPersistence/RetainedCloud/LegacyCloudRecord.swift#L86)
backs up the records, encrypted fields, asset bytes and CDMR relationships
beside the current archive before decoding candidates. The account checkpoint
is written with the candidates. A restart continues the review from that
checkpoint. Legacy revisions and Core Data records are read-only migration
inputs through item 33. Upgrade all writers before relying on the new sync
protocol. Older clients continue to write to the older zones.
[Core Data CloudKit representation](https://developer.apple.com/documentation/coredata/reading-cloudkit-records-for-core-data)

## Validation before deployment

With an approved Development container and two dedicated test devices, verify
the encrypted field types, including the tag list, against the CloudKit schema.
Compare retained V1 and SQLite IDs, tag links, deletion markers and opaque
bytes against the backed-up legacy records and the new local store. Verify
that a restart preserves a partially reviewed queue and that two devices can
exchange new and edited reminders. Repeat with simultaneous edits, delayed
acknowledgments, an interrupted paginated fetch, sign-out and a deleted zone.
Observe the conditional write failure and subsequent comparison during the
simultaneous-edit case. Check notification delivery and Widget content with
sync off and after confirmation.

The automated tests use fixture stores and simulated CloudKit results. The
simulator UI fixture does not access a CloudKit account. Actual Development
migration, record encoding on the server, background delivery and two-device
convergence require the separate verification above. This work leaves CloudKit
Console, Production schema and TestFlight untouched. Verify backups and device
migration before item 33 removes any old type.
