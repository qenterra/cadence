<p align="center">
  <img
    src="docs/images/cadence-icon-dark.png"
    width="128"
    height="128"
    alt="Cadence app icon"
  >
</p>

# Cadence

<p align="center">
  A native macOS player and library manager for music you keep locally.
</p>

<p align="center">
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-f2f2f2"></a>
  <img alt="macOS 26 or later" src="https://img.shields.io/badge/macOS-26%2B-f2f2f2">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-f2f2f2">
  <img alt="Version 1.0.3" src="https://img.shields.io/badge/version-1.0.3-f2f2f2">
</p>

<p align="center">
  <a href="#interface">Interface</a> ·
  <a href="#features">Features</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#documentation">Documentation</a>
</p>

## Status

Cadence imports local audio into a managed library, keeps the source files
untouched, and puts playback, lyrics, tags, playlists, and smart collections in
one native SwiftUI app. Its managed folder lives on this Mac or a connected
local drive chosen by the user.

> [!IMPORTANT]
> Cadence 1.0.3 is the current public release, available for Apple silicon
> as a manual download for initial installation (DMG or ZIP). The app is ad-hoc signed, **not Developer ID signed and not notarized**.
> Gatekeeper may block the first launch. See the installation steps below.
> Existing Cadence installations receive 1.0.3 through the EdDSA-signed Sparkle feed.
> Cadence is not distributed through the App Store.

## Interface

The screenshots below come from Cadence's production UI rendered against an
isolated in-memory SwiftData fixture. Every artist, album, track, and tag is
synthetic; the capture process cannot open the developer's music library.

![Cadence Library showing synthetic artists, albums, and tracks](docs/images/cadence-library.png)

<table>
  <tr>
    <td width="50%">
      <img
        src="docs/images/cadence-now-playing.png"
        alt="Cadence Now Playing view with a synthetic production queue"
      >
    </td>
    <td width="50%">
      <img
        src="docs/images/cadence-tags.png"
        alt="Cadence Tags view showing synthetic hierarchical tags and matching tracks"
      >
    </td>
  </tr>
  <tr>
    <td align="center"><strong>Listen and follow lyrics</strong></td>
    <td align="center"><strong>Organize without changing files</strong></td>
  </tr>
</table>

![Cadence Settings showing startup, audio file, and notification options](docs/images/cadence-settings.png)

## Features

### Managed local library

- Import individual audio files, folders, or Finder drops.
- Review possible duplicates by metadata or acoustic fingerprint before importing.
- Preserve original files and store managed media under stable track IDs.
- Link a same-folder `.lrc` file when its normalized basename matches the audio
  file.
- Move tracks, albums, or artists to Cadence Trash and restore them later.
- Keep artwork, lyrics, and original media together in the local
  Cadence folder.

### Native playback

- Open AAC, AIFF, FLAC, M4A, MP3, Ogg Vorbis, Ogg Opus, WAV, and supported
  WavPack files from Finder in a temporary queue.
- Choose **Add to Library…** to send only the current external file through the
  normal scan and duplicate-review flow.
- Play supported mono and stereo audio through an `AVAudioEngine` PCM path.
- Use an `AVPlayer`-backed path for AirPlay, multichannel or Dolby Atmos audio,
  and compatible formats that do not use the PCM path.
- Control playback from the app, media keys, Control Center, queue, and Now
  Playing.
- Play, pause, seek, skip, adjust volume, shuffle only the upcoming items, and
  cycle repeat off, repeat all, or repeat one.
- Reorder or remove upcoming items without rewriting playback history.
- Inspect the source format, output route, waveform, integrated loudness, and true peak.
- Adjust the ten-band equalizer in Settings > Playback or choose headphone
  correction with built-in AutoEq presets and Equalizer APO preset import.
  Both modes apply to PCM playback.
- Optionally normalize volume using ReplayGain or measured loudness. Crossfade is
  limited to compatible tracks during normal queue advancement. With crossfade
  off, compatible PCM tracks with matching sample rate and channel count can
  transition gaplessly.

### Browse and organize

- Browse all tracks, albums, artists, tags, playlists, and smart collections.
- Return to separate favorite tracks, albums, and artists on Home, alongside
  recently played music.
- Learn the interface through a first-run welcome and replayable Help chapters.
- Sort track-table columns while Cadence keeps their widths stable.
- Assign hierarchical tags such as `genre/ambient` or standalone tags such as
  `childhood`.
- Build smart collections from nested rules without changing track metadata.
- Search the library and follow contextual links between tracks, albums,
  artists, and tags.

### Lyrics and artwork

- Read line-timed LRC lyrics and seek by selecting a line.
- Edit text and line timestamps in the built-in Lyrics Editor.
- Import, crop, replace, or remove track, album, and artist artwork.

## Quick start

### Install Cadence

1. Download [`Cadence-1.0.3-arm64.dmg`](https://github.com/QenTerra/cadence/releases/download/v1.0.3/Cadence-1.0.3-arm64.dmg)
   from the [official 1.0.3 release](https://github.com/QenTerra/cadence/releases/tag/v1.0.3).
   Compare its SHA-256 with `Cadence-1.0.3-SHA256SUMS.txt` on that page.
2. Open the DMG and drag Cadence to **Applications**. Launch it from there.
3. If Gatekeeper blocks it because the developer cannot be verified, and you
   trust the download, open **System Settings > Privacy & Security** and use
   **Open Anyway** for Cadence. Follow [Apple's instructions](https://support.apple.com/en-gb/102445).

The app is not notarized. An ad-hoc signature does not establish a verified
developer identity. Install the release from the DMG or ZIP linked above.

### Requirements

- Apple silicon Mac with macOS 26 or later.
- For source builds: Xcode 27 or later with a compatible macOS SDK, Homebrew,
  Git, and Rust 1.97.1 or later (installed by `brew bundle`).

### Build from source

```sh
git clone https://github.com/QenTerra/cadence.git
cd cadence
brew bundle
./scripts/configure_git_lfs.sh
./scripts/prepare_python_tools.sh
xcodegen generate --spec project.yml
open Cadence.xcodeproj
```

Select the `Cadence` scheme and run it on **My Mac**.

Run the complete local gate before submitting a change. The declared Python
environment is required for deterministic DMG image validation:

```sh
./scripts/prepare_python_tools.sh
bash scripts/verify.sh
```

GitHub Actions regenerates the project and runs SwiftFormat and SwiftLint.
The hosted macOS runner currently provides Xcode 26.6, so the complete build
and test gate must be run locally with Xcode 27 until GitHub adds a compatible
toolchain.

`project.yml` is the source of truth for Xcode configuration. Regenerate the
committed `Cadence.xcodeproj` after changing targets, files, entitlements, or
build settings.

## Privacy and security

Cadence does not contain analytics, ads, tracking, or an account system. It
keeps your local library and listening activity private from QenTerra.
External project links open when you select one in Settings. Sparkle contacts
the published Cadence update feed when automatic checks are enabled.

In **Settings → Library → Library Storage**, choose **On This Mac** or
**iCloud Drive**. Choose iCloud Drive to create the **Cadence Library** folder,
or select that folder again to reconnect a previous library. Cadence waits for
iCloud Drive to confirm an import before it reports completion. A pending
transfer can be resumed in Library settings.

iCloud Drive downloads music when you play it. Choose **Keep on This Mac**
from a track, album, or playlist menu to download verified offline copies.
The library folder holds managed audio, artwork, lyrics, Trash, and recovery
records. The live catalog and search index use Application Support. In iCloud
mode, a versioned catalog snapshot preserves playlists and library metadata
for recovery. Cadence detects conflicting snapshots and preserves the local
catalog. The current workflow uses one Mac for library edits.

**Settings → Library Activity** shows the last catalog check, indexed files,
uploads, local and offline availability, and devices that have opened the
library. It offers file recovery, full library backups, and catalog conflict
resolution with copies of both catalogs retained in Application Support.
Connected folders stay in place and are checked for changes while Cadence is
open. Use **Restore Backup** to open a separate copy of a backup.

Cadence limits its temporary iCloud playback copies by size and by 7-, 14-,
or 30-day retention. Files pinned for offline playback use separate storage.
macOS controls its iCloud Drive cache. Playlist menus support M3U/M3U8
exchange, and playback settings include a sleep timer.

- [Privacy](PRIVACY.md)
- [Terms of Use](TERMS_OF_USE.md)
- [Security](SECURITY.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)

You are responsible for using audio, artwork, metadata, and lyrics you have the
right to copy and play.

## Development

### Project structure

```text
Sources/Cadence/
  App/             Application state and feature coordination
  Components/      Cadence composition and compatibility adapters
  DesignSystem/    Product-to-Design-System adapters and environment
  Features/        Library, playback, tags, playlists, import, and settings
  Foundation/      App configuration and shared infrastructure
  Import/          Scan, review, copy, manifest, and recovery pipeline
  ManagedLibrary/  Cadence folder paths and managed operations
  Models/          Domain and presentation values
  Persistence/     SwiftData schema, repository, and paged store
  Playback/        Coordinator, audio backends, routing, and media controls
Tests/CadenceTests/ Unit and integration tests
```

### Design System dependency

Reusable interface presentation comes from the versioned QenTerra Design
System products `QenTerraDesignTokens`, `QenTerraComponents`, and
`QenTerraMediaComponents`. Independent `QenTerraFoundation` and
`QenTerraAudioAnalysis` products supply shared algorithms without UI
dependencies. Cadence owns music-domain state, persistence, asynchronous
artwork loading, playback-clock ownership and actions, queue mutation,
lyrics documents and editing, table coordination, and Cadence Mode input and
effects. Its compatibility types may translate those values, but do not carry
an independent reusable visual implementation.

`scripts/ui-component-ownership.json` records every Cadence visual declaration,
the exact Design System registry target used by each adapter, and the tests that
protect the retained product boundary. `python3 scripts/verify_ui_component_ownership.py`
fails closed when a declaration, adoption, registry identity, or evidence path drifts.
`bash scripts/verify.sh` first fetches the registry at the same commit recorded
in `Package.resolved`; standalone checks can prepare it with `--prepare-registry`.

The update direction is one way: Design System source, registry, tests, package
manifest, version, and changelog are released together; Cadence then adopts an
explicit immutable version. A sibling package path is allowed only in an
isolated coordinated-development worktree before that release is pinned.
Current source builds pin Design System exactly at 1.0.2; `Package.resolved`
records its immutable source commit.

Read the [architecture](docs/ARCHITECTURE.md),
[build guide](docs/BUILDING.md), [dependency policy](docs/DEPENDENCIES.md), or
the [GitHub Wiki](https://github.com/QenTerra/cadence/wiki) for more detail.

## Current limitations

- The 1.0.3 download is ad-hoc signed and not notarized; first launch may
  require the app-specific Gatekeeper exception described above.
- Intel and universal binaries are not included in `1.0.3`.
- The complete Xcode 27 build and test gate remains local while the hosted
  GitHub runner provides an older toolchain.
- Output-device behavior, long playback, VoiceOver, spatial audio, and large
  real libraries remain hardware or manual release gates.

## Documentation

- [Complete product and engineering Wiki](https://github.com/QenTerra/cadence/wiki)
- [Documentation index](docs/README.md)
- [Building from source](docs/BUILDING.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Dependencies](docs/DEPENDENCIES.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [UI system](docs/UI_SYSTEM.md)
- [Contributing](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)
- [Privacy Policy](PRIVACY.md)
- [Terms of Use](TERMS_OF_USE.md)
- [Security Policy](SECURITY.md)
- [Third-party notices](THIRD_PARTY_NOTICES.md)
- [MIT License](LICENSE)

## Contact

- Product support, product help, and technical questions: [support@qenterra.com](mailto:support@qenterra.com).
- Proposals, general enquiries, and commercial matters: [contact@qenterra.com](mailto:contact@qenterra.com).
- Vulnerabilities: follow the private reporting process in [SECURITY.md](SECURITY.md).

## License

Cadence source code is available under the [MIT License](LICENSE).
