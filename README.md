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
  <strong><a href="https://github.com/QenTerra/cadence/releases/download/v1.0.3/Cadence-1.0.3-arm64.dmg">Download for Apple silicon</a></strong> ·
  <a href="#install-cadence">Installation instructions</a> ·
  <a href="docs/README.md">Documentation</a>
</p>

<p align="center">
  <a href="#interface">Interface</a> ·
  <a href="#features">Features</a> ·
  <a href="#build-from-source">Build from source</a>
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

Follow the [build guide](docs/BUILDING.md) to set up Xcode, install the
development tools, and run Cadence on **My Mac**. On a fresh checkout,
complete [the tool setup](docs/BUILDING.md#install-development-tools),
including `./scripts/prepare_python_tools.sh`, before running the
[full local verification](docs/BUILDING.md#verify).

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

`project.yml` is the source of truth for Xcode configuration. Regenerate the
committed `Cadence.xcodeproj` after changing targets, files, entitlements, or
build settings.

Cadence owns its library, music-domain behavior, and playback. The versioned
QenTerra Design System supplies reusable native presentation. See the
[architecture](docs/ARCHITECTURE.md) for module responsibilities, the
[UI system](docs/UI_SYSTEM.md) for adapter ownership, and
[dependencies](docs/DEPENDENCIES.md) for the current package pin.

The [component ownership inventory](scripts/ui-component-ownership.json)
maps local adapters to the Design System registry. The full verification
gate checks that mapping against the registry revision in `Package.resolved`.

## Current limitations

- The 1.0.3 download is ad-hoc signed and not notarized; first launch may
  require the app-specific Gatekeeper exception described above.
- Intel and universal binaries are not included in `1.0.3`.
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
