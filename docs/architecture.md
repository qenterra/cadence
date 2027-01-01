# Architecture

Cadence is a sandboxed SwiftUI and AppKit application using Swift 6 strict concurrency,
SwiftData models, a GRDB-backed catalog, Rust audio processing, AVFoundation, and native macOS media services.

## Runtime flow

```mermaid
flowchart LR
    UI["SwiftUI features"] -->|"intent"| Model["CadenceAppModel<br/>@MainActor"]
    Model --> Store["LibraryStore"]
    Store --> Repository["LibraryRepository"]
    Repository --> Catalog["GRDB-backed SwiftData store<br/>sandboxed Application Support"]
    Repository --> Search["GRDB lyrics-search index<br/>sandboxed Application Support"]
    Model --> Import["ImportCoordinator"]
    Import --> Inspector["Inspection and duplicate review"]
    Import --> Managed["Cadence folder"]
    Model --> Playback["PlaybackCoordinator"]
    OpenFile["Finder Open File"] --> External["ExternalAudioSession<br/>memory only"]
    External --> Playback
    External -->|"explicit Add to Library"| Import
    Playback --> PCM["PCMPlaybackBackend"]
    Playback --> Native["NativePlaybackBackend"]
    Playback --> System["Media keys and Control Center"]
    Managed --> Media["Media, artwork, lyrics, manifests, Trash"]
```

Views render observable state and call model intents. They do not write managed
media, mutate SwiftData, or configure audio engines directly.

## Application state

`CadenceAppModel` is the main-actor application orchestrator. Extensions divide
library navigation, tags, smart collections, playlists, import, playback,
lyrics, artwork, search, and contextual navigation into feature files.

Production starts with `CadenceAppModel.production(librarySession:)`. Debug and
Release launches use the same production-backed runtime; there is no hidden
preview argument in the application target. Unit tests retain isolated fixture
models for domain behavior, and documentation screenshots render through an
opt-in test harness backed by an in-memory SwiftData repository.

## Persistence

`LibraryRepository` reads and writes SwiftData models through a model container.
`LibraryStore` provides paged catalog access and derived counts to the UI.
Production state does not load the complete music library into a second
in-memory cache. The live catalog and derived lyrics-search database
stay in the app container's Application Support directory, keyed by the
managed folder's stable library identity. This keeps SQLite and its WAL files
off external volumes and file-provider storage.

New production catalogs use a GRDB-backed SwiftData store. When opening a
legacy catalog, Cadence copies it to a recovery directory, imports its models
into a staged database, and validates that database before replacing the
active catalog. GRDB also maintains a separate, rebuildable FTS5 lyrics index.

The current schema stores tracks, albums, artists, artwork, tags, assignments,
exclusions, playlists, smart collections, lyrics references, playback fields,
and Trash metadata.

## Managed library

The default folder is:

```text
~/Music/Cadence
```

```text
Cadence/
  Media/
  Lyrics/
  Artwork/
  Metadata/
    LibraryIdentity.json
  Staging/
  Trash/
```

The local catalog is stored separately:

```text
Application Support/Cadence/Libraries/<Library-ID>/Metadata/
  Library.store
  Search.sqlite
```

An older in-package `Library.store` is copied into Application Support and
opened successfully before Cadence removes the old copy. A failed open rolls
the local copy back and leaves the package store intact.

Import inspection is read-only. Confirmed work enters `Staging`, validates
copied content, commits the catalog transaction, and moves complete artifacts
into their managed locations. A durable manifest supports recovery or rollback.
Original source files remain untouched.

The package location is persisted as a security-scoped bookmark and may point
to this Mac or a connected local drive. Stale bookmarks are refreshed after
successful resolution. The package's stable library identity prevents a moved
folder from being mistaken for a different library and reconnects it to the
correct local catalog. Relocation recovery treats the active destination and
its parent journal as authoritative after switching; an inaccessible journal
or cleanup failure in the old folder cannot invalidate the active library.

## Playback

`PlaybackCoordinator` owns the canonical queue and playback state.

- `PCMPlaybackBackend` uses `AVAudioEngine` for supported stereo PCM and
  lossless files.
- `NativePlaybackBackend` preserves system handling for other compatible files,
  multichannel content, and system routes.
- `PlaybackRoutingPolicy` selects a backend from file capabilities and output
  route, using direct PCM whenever it is compatible.
- `SystemMediaSession` connects media keys and Control Center to the same state.

UI controls, lyrics timing, Now Playing, and the queue observe the coordinator
instead of maintaining competing clocks.

Finder Open File events enter an ordered `ExternalAudioSession`. It resolves
only the exact registered files into a transient playback queue, retains their
security-scoped access for that session, and never writes catalog records or
scans sibling folders. `CompositePlaybackTrackResolver` lets that queue use the
normal playback backends. The explicit **Add to Library…** action passes only
the current file to the existing import inspection and duplicate-review flow.

## Shared packages

QenTerraDesignTokens, QenTerraComponents, and QenTerraMediaComponents supply
reusable native presentation. Cadence retains application state, SwiftData
models, table coordination, asynchronous artwork loading, queue mutation,
lyrics editing, and playback policy.

QenTerraFoundation supplies reusable hashing, normalization, caches, pagination,
and image processing. QenTerraAudioAnalysis supplies media-clock and PCM-analysis
algorithms without depending on the UI products. See [Dependencies](DEPENDENCIES.md)
for the current package pin.

## Concurrency

- UI-observable state stays on the main actor.
- Repositories, import work, hashing, metadata inspection, and playback
  backends isolate mutable work behind explicit boundaries.
- Values crossing concurrency boundaries conform to `Sendable` where required.
- Import and playback work propagate cancellation.

## Project generation

`project.yml` is the Xcode project source of truth. The generated
`Cadence.xcodeproj` is committed so a contributor can open it immediately.

```sh
xcodegen generate --spec project.yml
```

Regenerate before checking the project into Git.

## Library activity and portable changes

The library identity and track UUIDs identify the catalog and media across a
location change. A linked track additionally contains the source UUID and its
relative path. Only this logical path travels in the catalog. Security-scoped
bookmarks stay in the local library's Application Support directory.

Each device owns one versioned presence record in `Metadata/Devices`.
Presence reports describe an observed state and do not authorize catalog
writes. Startup checks the remote catalog revision without creating a new
snapshot. A local save marks the catalog dirty before the sync worker can
publish it. In a snapshot conflict, either catalog can be selected and both
versions are saved for recovery.

For a second editing client, use a per-library, versioned change stream
independent of file delivery. An operation includes a stable operation ID,
its device ID, and the affected track, playlist, or playlist-entry UUID.
Favorite assignments and deletions carry a logical clock with device ID as a
deterministic tie-breaker. Playlist membership and order use independent
operations, so concurrent additions survive and deletion does not resurrect
an older entry. Keep deletion records until known clients have acknowledged
them. A compact snapshot can seed a fresh client, followed by idempotent
replay of outstanding operations.
