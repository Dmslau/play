# iCloud Sync Implementation

## Architecture and Responsibilities

![Components and boundaries](architecture.svg)

The rendered diagrams predate `CollectionSync`: where they show `LoginSync`, read the accounts and plugins domains described below.

*([architecture.puml](architecture.puml))*

| Context | Component | Responsibilities |
|:--------|:----------|:-----------------|
| **UI and lifecycle** | `SyncSettingsSection`<br>`PlaybackHandoff`<br>`PlaybackLifecycle` | Settings toggle, manual upload and sync, folder authorization, confirmation of synced plugins, the continue-playback entry point; observes app launch, foreground/background transitions and termination. |
| **Coordination** | [`SyncService`](../../../Sources/Coda/Core/Sync/SyncService.swift) | Service facade and main coordinator. Owns the `connectionID` generation, merges pending domain work, runs the single execution loop `syncTask` and the periodic refresh `periodicRefreshTask`, and publishes UI state (`sessions`, `manualActivity`, `lastSyncedAt`, `errorMessage`). |
| **Logical clock** | [`SyncRevisionClock`](../../../Sources/Coda/Core/Sync/SyncRevisionClock.swift) | Maintains the monotonically increasing `counter`, hands out `SyncRevision(counter, deviceID)`, and provides the ordering for per-field LWW in preferences. |
| **Domains** | [`PreferencesSync`](../../../Sources/Coda/Core/Sync/PreferencesSync.swift)<br>[`CollectionSync`](../../../Sources/Coda/Core/Sync/CollectionSync.swift) | **Preferences**: per-field LWW merge; captures local edits and suppresses echoes with `lastObservedValues`.<br>**Accounts and plugins**: one engine for both lists; per-item LWW merge with tombstones. `SyncSource` connects it to `MusicAccountManager` and `PluginManager`. |
| **Repository** | [`SyncRepository`](../../../Sources/Coda/Core/Sync/SyncRepository.swift)<br>[`PlaybackSyncStore`](../../../Sources/Coda/Core/Sync/PlaybackSyncStore.swift) | **Repository actor**: owns the `scopedURL` lifecycle, coordinates reads and writes with `NSFileCoordinator`, caches decoded records by file stamp, and cleans up `NSFileVersion` conflict versions.<br>**Playback store (struct)**: runs inside the repository's isolation; reuses queue snapshots and removes orphaned queues after 7 days. |
| **Local engine** | [`PlaybackStateStorage`](../../../Sources/Coda/Core/Sync/PlaybackStateStorage.swift) | Its own serial queue; batches writes of the local `player-state.json` in a 150 ms debounce window and flushes synchronously on termination. |
| **Folder observation** | `SyncDirectoryPresenter` | An `NSFilePresenter` on the sync root that turns path events into refresh requests for the matching domains. |

---

## Identifiers and Envelope

### Identifiers

| Identifier | Stored in | Lifetime | Purpose |
|:-----------|:----------|:---------|:--------|
| `deviceID` | Local Keychain | Permanent (reused after reinstall within the same Keychain access group) | Names this device's write directory; never roams to the cloud. |
| `connectionID` | Memory | New UUID whenever a connection is established, invalidated or re-established | Distinguishes connection generations; async I/O results from an old connection are discarded. |
| `resumeRequestID` | Memory | New on every tap on Continue | Distinguishes continue requests; invalidates an unfinished earlier load. |
| `SyncRevision` | Envelope field | Stored with the record in the cloud file | Logical version; decides which data is newer and whether a deletion wins. |
| `queueRevision` | Queue file name | Reused for as long as the queue is unchanged | Unique id of a queue snapshot, referenced by the checkpoint. |
| `updatedAt` | Envelope field | Wall-clock time of each write | Only for relative times in the UI and expiry checks; never used for ordering. |

### Envelope

Every sync file uses the same envelope:

```swift
struct SyncRecord<Payload: Codable>: Codable, Identifiable {
    let schemaVersion: Int // Format version
    let revision: SyncRevision // Logical revision (global monotonic counter + deviceID)
    let deviceName: String // Device name (shown in the UI)
    let updatedAt: Date // Wall-clock update time (display and expiry only)
    let payload: Payload? // Domain payload; nil is this device's deletion marker (tombstone)
}
```

- **Tombstones**: `payload == nil` means this device deleted the record. A tombstone with a higher revision overrides valid data with a lower one.

---

## Folder Layout and Storage Boundaries

### Shared folder

```text
Coda/
├── repository.json                                     # Repository metadata
└── Devices/
    ├── <Device-UUID-A>/                                # Device A's namespace
    │   ├── playback.json                               # Lightweight checkpoint (current track, progress, cursor, queueRevision)
    │   ├── preferences.json                            # Preferences (with per-field revisions)
    │   ├── accounts.json                               # Saved accounts of every platform (per-item revisions, nil = signed out)
    │   ├── plugins.json                                # Plugins and plugin indexes (per-item revisions, nil = uninstalled)
    │   ├── Packages/<sha256>.json                      # Plugin files by digest, for the packages plugins.json names
    │   └── Queues/                                     # Immutable queue snapshots
    │       ├── <Queue-Revision-UUID-1>.json            # Full queue snapshot (deduplicated tracks, shuffle order, ...)
    │       └── <Queue-Revision-UUID-2>.json
    └── <Device-UUID-B>/
        └── ...
```

### Local vs. shared storage

```text
Local Keychain                   Local UserDefaults
├── deviceID                     ├── toggles (per domain too), security-scoped bookmark, iCloud identity token
└── saved accounts               ├── sync.counter (clock counter)
                                 ├── sync.preferences (merged fields + observed-value projection)
                                 └── sync.collection.* (item digests, revisions, pending removals; no credentials)
Local playback restore
└── player-state.json

Sync folder (iCloud Drive / user-authorized folder)
└── Coda/
    └── ...
```

- **Keychain failures**: if the Keychain cannot be read, connecting fails with an error. A random temporary ID is never used, so no orphaned device directories appear in the cloud.
- **Local playback state is independent**: scene changes save a local playback checkpoint, which `PlaybackStateStorage` batches in a 150 ms window and flushes synchronously on normal termination. Saving locally never depends on the cloud being available.

---

## Connection and Folder Authorization

![Connection states](connection.svg)

*([connection.puml](connection.puml))*

### States

- **Disconnected**: initial or switched-off state.
- **Connecting**: `enable()` or `connect(to:)` creates a new `connectionID` and invalidates the old connection.
  With a saved bookmark, `enable()` restores it and fails if restoring fails; without one the UI asks for a folder. Builds are sideloaded (self-signed or TrollStore) and carry no iCloud entitlement, so the app never uses an iCloud container; users pick a folder in iCloud Drive instead.
  `connect(to:)` connects to a folder the user picked. `repository.json` is validated before connecting, and a security-scoped bookmark is saved after a picked folder or a restored bookmark succeeds.
- **Connected**: holds a validated folder connection, registers for folder notifications and runs an immediate first sync; a 20 s periodic refresh runs while the app is in the foreground or still playing.
- **Unavailable**: a `SyncError.unavailable` caught during sync or I/O trips a silent circuit breaker: `scopedURL` is released, the observer removed and remote state cleared; settings are kept and a "Reconnect" button is shown.
- **Disabled**: the user turned sync off; all tasks and resources are released. Cloud files are not deleted, and no other device signs out or uninstalls anything.

### Authorization rules

- **Single owner**: picking a folder (`connect`) and restoring a bookmark (`restore`) each call `startAccessingSecurityScopedResource()` once; when it returns true the repository's `scopedURL` owns the grant until disconnect or failure.
- **No accidental re-creation**: if a restored bookmark points to a folder that no longer exists, `SyncError.unavailable` is returned and the folder is not re-created with `createDirectory`.
- **Silent circuit breaker**: on `SyncError.unavailable` during sync, the connection is dropped, the observer removed and the continue list cleared; the error stays in Settings rather than showing a global alert.
- **Switching off**: `disable()` only stops local sync and timers. It does not delete files in the cloud or sign anyone out remotely.

---

## Request Coalescing and Scheduling

![Request coalescing and scheduling](scheduling.svg)

*([scheduling.puml](scheduling.puml))*

![Periodic task lifecycle](periodic-refresh.svg)

*([periodic-refresh.puml](periodic-refresh.puml))*

### Service entry points

| Method | Scheduling and contract |
|:-------|:------------------------|
| `start()` | Registers Combine subscriptions and restores the connection from saved settings and bookmark. |
| `scheduleSync(request)` | Merges domain work into `pendingSyncRequest`; when idle, starts a 600 ms coalescing window (`coalescingTask`). **New events only join the pending work; they do not restart the countdown.** |
| `synchronizeNow(refreshing:publishing:)` | Merges the work, cancels the pending 600 ms wait, and starts or awaits the shared `syncTask`. |
| `ensureSyncTask()` | Reuses the running task, or starts the connection's single async execution loop. |
| `synchronizeDomains(...)` | Syncs domains one after another and collects failed domains into `retryRequest`. |
| `updatePeriodicRefreshTask(isPlaying:)` | Runs the 20 s periodic task only while `enabled && connected && (foreground \|\| isPlaying)`. |

### Trigger matrix

| Event | Refresh | Publish | Scheduling | Notes |
|:------|:--------|:--------|:-----------|:------|
| **Connection established** | All domains | All domains | Immediate, awaited | Initial full alignment. |
| **Foreground / background** | All domains | All domains | Immediate, awaited | Align on entering the foreground; one write check before going to the background. |
| **Periodic wake-up** | All domains | All domains | 20 s timer | Covers file notifications the system may have missed while active. |
| **Playback state change** (track / queue / shuffle / FM) | None | Playback | 600 ms coalescing | Discrete state changes are debounced and batched. |
| **Play / pause** | None | Playback | Update periodic task + 600 ms publish | Pausing in the background stops the periodic task. |
| **Preference edit** | None | Preferences | 600 ms coalescing | The edited field gets a new counter and is committed. |
| **Account profile / authentication change** | None | Playback | 600 ms coalescing | Playback belongs to the signed-in account. |
| **Saved accounts change, sign-out** | None | Accounts | 600 ms coalescing | Signing out publishes a tombstone. |
| **Plugin installed, switched, uninstalled** | None | Plugins | 600 ms coalescing | Also plugin indexes. |
| **Upload Now** | None | All domains, unchanged ones too | Immediate, awaited | Rewrites only this device's own records and packages. |
| **Sync Now** | All domains | All domains | Immediate, awaited | Also retries items refused before. |
| **Folder change notification** | Affected domains | None explicitly | 600 ms coalescing | Only handled on an active connection; a domain may write back as a result. |
| **Tap on Continue** | The full queue the record references | None | Separate on-demand load | Loads only the target snapshot, not every queue, and hands it to the player. |

---

## Domains

### Playback

![Playback handoff sequence](playback.svg)

*([playback.puml](playback.puml))*

- **Pointer and snapshot are separate**:
    - Immutable queue snapshot (`Queues/<UUID>.json`): deduplicated track metadata, the original list and the shuffle order. Reused across sessions while the content is unchanged.
    - Lightweight checkpoint (`playback.json`): account, current track, progress in seconds, current index and the `queueRevision` reference. Routine progress updates only write this file.
- **On-demand continue**: refreshing the list reads only other devices' `playback.json`, never the full queues. The matching `queueRevision.json` is fetched only after the user taps Continue, and handed to the player after the account and cursor are checked.
- **7-day orphan queue cleanup (GC)**: checked on the first write after a connection is activated and every 24 hours after that. Queues referenced by the current pointer or a conflict version, and queues modified within 7 days, are kept; unreferenced queues older than 7 days are deleted. Cleanup failures are logged and never block publishing.
- **Account consistency**: playback is published only while the current account matches the session's account; otherwise nothing is published and a tombstone withdraws the old data.

---

### Preferences

![Preferences sync sequence](preferences.svg)

*([preferences.puml](preferences.puml))*

- **Per-field LWW merge**: each preference field carries the `SyncRevision` of its last edit. Conflicts are resolved per field and the higher revision wins, independent of device clocks.
- **Echo suppression**: `lastObservedValues` records the adopted settings projection. When a remote value is applied locally, the baseline is updated too, so the Combine observers do not mistake the remote write for a new local edit.
- **Local-only settings**: volume, audio output device, local cache cleanup, window position and the Mac-only AutoMix settings stay in the local sandbox and never sync.
- **Read before write on first connect**: a device connecting for the first time reads and applies the existing settings first and only publishes fields missing from the cloud, so a new device's defaults never overwrite existing settings.

---

### Accounts and plugins

Both are lists that `CollectionSync` keeps the same on every device.

- **Chosen per device**: "Sync Accounts" and "Sync Plugins" are local switches, on by default and shown before sync is turned on. Turning one off (`withdraw`) removes this device's live entries and packages from the folder, keeps its tombstones, and changes nothing on any device. Turning it on again is a first contact.
- **Newest edit wins, item by item**: every entry carries the `SyncRevision` of its last edit, sign-outs and uninstalls (`value == nil`) included. Only a content change counts as an edit: an account's credentials, or a plugin's digest, approval and switches. Nicknames and avatars, which each device refreshes by itself, do not.
- **Deletions are explicit**: a tombstone is published only after the user signed out or uninstalled (`recordRemoval`, kept in UserDefaults until published). An item that is merely missing, for example because the keychain could not be read, is restored from the folder.
- **Bound to the device**: the saved state names the `deviceID` it belongs to. A backup restored to another device brings the state but not the keychain, so it is discarded instead of being read as "everything was deleted".
- **First contact**: an item this device already had is never removed by an older tombstone. For plugins the newer version is kept; otherwise the synced copy wins.
- **No echo**: after applying an entry, the resulting local digest is recorded under the remote revision, so it is not published as a new edit.
- **Partial reads**: a damaged file of one device is logged and skipped. A file still downloading (on iOS 16 a `.name.icloud` placeholder) postpones the domain, because it may hold newer edits.

**Accounts**

- **Trust boundary**: there is no passphrase. The sync folder lives in the user's own iCloud Drive, and credentials of every platform are stored there as-is. Whoever can read the folder can use these logins.
- **Arrival**: a received account is saved and used at once unless its platform already uses another account here. Its plugin may arrive later. The first platform with an account becomes the base one, and the login is checked in the background.
- **Renewal**: credentials renewed on one device replace the older ones on the others without reloading the account (`adoptRenewedSession`).
- **Sign-out**: signing out ends the server session and signs the other devices out. They only clear their local session.
- **Retired file**: `login.json` (NetEase only) is no longer read; a device deletes its own on connecting.

**Plugins**

- **Packages**: each device keeps the packages its own `plugins.json` names and removes the rest. Received files must hash to the recorded digest and pass the checks of a normal installation, the pinned author key included.
- **Confirmation**: the first plugins from another device are installed but wait for one confirmation in Settings (`approveSyncedPlugins`). After it, whatever the user enables on another device is enabled here too.
- **Not synced**: a plugin's own storage, cookies and keychain slots (they hold device identities), the hand-over of old platform data, and development plugins.

---

## File Coordination and Caching

![Repository and file coordination sequence](repository.svg)

*([repository.puml](repository.puml))*

- **File coordination**: every read and write of a cloud file goes through `NSFileCoordinator`; writes replace the file atomically with `Data.write(to:options: .atomic)`.
- **Stamp-based decode cache**: `decodedFiles: [String: CachedRecord]` is keyed by the symlink-resolved path. Before reading, the file's `fileResourceIdentifier` and `generationIdentifier` are fetched; if they match the cache, the decoded `SyncRecord` is reused without parsing the JSON again.
- **Conflict version cleanup**: reads collect offline conflict versions with `NSFileVersion.unresolvedConflictVersionsOfItem(at:)` for the domain to merge; after a successful local write, the conflict copies that were read are marked `isResolved = true` and removed.

---

## State Ownership and Known Limitations

### State ownership

- **`SyncService`**: `enabled` (the user's toggle), `connected` (current connection state), `connectionID` (connection generation), `pendingSyncRequest` (pending work), `coalescingTask` / `syncTask` / `periodicRefreshTask` (task handles), and `sessions` / `manualActivity` / `lastSyncedAt` / `directoryName` / `errorMessage` (published to the UI).
- **`PreferencesSync`**: `mergedPreferences` (merged settings), `lastObservedValues` (echo-suppression baseline), `lastPublishedPreferences` (this connection's publication baseline), `needsInitialRead` (first-read flag for a new connection).
- **`CollectionSync`**: `state` (known digests and revisions, pending removals, owning device), `published` (this device's record), `rejected` (revisions refused on this connection), `needsInitialRead`.
- **`SyncRevisionClock`**: `counter` (in-memory counter), `lastPersistedCounter` (persisted counter).
- **`PlaybackSyncStore`**: `publishedQueues` (known queue cache), `selectedQueue` (on-demand queue path), `lastQueueCleanup` (time of the last GC).
- **`SyncRepository`**: `scopedURL` (authorization grant), `decodedFiles` (stamp decode cache), `conflicts` (conflict versions awaiting cleanup).

### Known limitations

1. **Per-device error isolation**: only the accounts and plugins domains isolate a damaged file per device. In the playback and preferences domains, one device's damaged file still fails that domain's whole read and postpones it to a retry.
2. **Write commit point is coupled to cleanup**: after the atomic write succeeds, the stamp metadata lookup and conflict cleanup are still on the throwing path; if cleanup throws, the caller still sees an error.
3. **Shared sessions**: devices use the same platform session. A platform that binds a session to one device, or ends the old one on renewal, may sign a device out until the next sync.
4. **Continue has no remote control**: continuing only takes over the queue and progress locally. It does not tell the source device to pause and does not extrapolate the remote device's live progress from wall-clock time.

---

## Troubleshooting

| Symptom | Cause | What the app does | How to recover |
|:--------|:------|:------------------|:---------------|
| **Settings shows "Sync folder unavailable"** | The sync folder was deleted externally, or an external drive was removed | Catches `SyncError.unavailable`, disconnects, clears remote state and keeps the bookmark | Reconnect the drive, or tap "Reconnect" in Settings and pick the folder again. |
| **Continue says "Waiting for iCloud download"** | The checkpoint has arrived but the queue snapshot it references has not downloaded yet | Blocks the continue, keeps local playback and asks the user to wait | Tap Continue again once the system has downloaded the file. |
| **Devices do not see each other** | They are connected to different folders: the release app uses `Coda`, development builds (`.dev`, `.dev2`) use `Coda Dev`. Builds before this was unified connected `.dev2` to `Coda` | Settings shows the connected folder's name | Tap "Change" and pick the same folder on every device. |
| **A remote device cannot continue after switching accounts** | The two devices are signed in to different accounts | The continue list is filtered by the current account; mismatched records are hidden | Sign both devices in to the same account. |
| **Old queue snapshots take up space** | A device was offline for a long time and never ran cleanup | Unreferenced queues older than 7 days are removed on the first write after reconnecting, or every 24 h | Stay connected and keep playing; the system reclaims them on schedule. |

> [!TIP]
> **Local debugging cleanup**
> If you changed the data format or tested with damaged files during development, turn sync off and delete the `Coda/` folder inside the sync folder. This device's playback restore data (`player-state.json`) lives in the sandbox and is not lost.
