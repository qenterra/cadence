# Dependencies

Cadence uses Apple frameworks, three pinned Swift packages, and a Rust static
library. The development and packaging tools are listed separately below.

## Runtime in current source builds

For a published binary, use the dependency lockfile at its release tag.

| Component | Version policy | Role | Source |
| --- | --- | --- | --- |
| Cadence | `1.0.3` | Application | This repository |
| Swift and SwiftUI | Active compatible Xcode | Language and interface | Apple |
| SwiftData | Active macOS SDK | Model definitions, repository API, and legacy catalog access | Apple |
| AVFoundation and AVFAudio | Active macOS SDK | Audio inspection and playback | Apple |
| AppKit, Foundation, Observation | Active macOS SDK | macOS integration and app infrastructure | Apple |
| CoreAudio and AudioToolbox | Active macOS SDK | Audio route and format services | Apple |
| CoreImage | Active macOS SDK | Artwork processing | Apple |
| MediaPlayer | Active macOS SDK | Now Playing and remote commands | Apple |
| UniformTypeIdentifiers | Active macOS SDK | File and library package types | Apple |
| QenTerraFoundation, QenTerraAudioAnalysis | Exactly `1.0.2` | Hashing, text, caches, pagination, images, media clock and PCM analysis | [Embedded source](../vendor/design-system/README.md) |
| QenTerraDesignTokens, QenTerraComponents, QenTerraMediaComponents | Exactly `1.0.2` | Shared native interface and media presentation | [Embedded source](../vendor/design-system/README.md) |
| GRDB.swift | Exactly `7.12.1` | SQLite catalog, derived search indexes, and migration checks | [groue/GRDB.swift](https://github.com/groue/GRDB.swift) |
| Sparkle | Exactly `2.11.0` | Signed in-app software updates with stable and beta channels | [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle) |

Design System is included in this checkout. GRDB and Sparkle are locked in `Package.resolved`. SwiftData
supplies the model layer; the production catalog uses the GRDB-backed store.
GRDB also maintains the rebuildable lyrics-search index. The Rust audio,
metadata, and analysis dependencies are pinned in [Cargo.lock](../Rust/Cargo.lock);
their roles and bundled notices are listed in [Third-party notices](../THIRD_PARTY_NOTICES.md).
Sparkle uses an EdDSA public key in the app; its private signing key remains
outside the repository in the maintainer's Keychain.

## Development tools

| Formula | Version policy | Role | License |
| --- | --- | --- | --- |
| `xcodegen` | Homebrew-resolved | Generate the Xcode project | MIT |
| `swiftformat` | Homebrew-resolved | Check Swift formatting | MIT |
| `swiftlint` | Homebrew-resolved | Check Swift style and common mistakes | MIT |
| `xcbeautify` | Homebrew-resolved | Format Xcode build output | MIT |
| `git-lfs` | Homebrew-resolved | Support optional Git LFS operations; building the embedded design package does not use Git LFS | MIT |
| `python@3.14` | Homebrew-resolved | Run release-contract, Finder-layout, and image tests | Python-2.0 |
| `rust` | Homebrew-resolved; see `Rust/Cargo.toml` for the minimum compiler | Build and test the Cadence Rust library | MIT or Apache-2.0 |
| `periphery` | Hosted 3.8.0, checksum-pinned; local Homebrew cask | Reject newly unreachable Swift declarations | MIT |

`Brewfile` declares these tools. The repository does not lock Homebrew formula
versions, so a clean build is toolchain-reproducible by policy rather than by a
complete binary lockfile. `release/requirements.txt` pins `ds_store` and
`mac_alias` for the native macOS 27 Finder layout and retains `dmgbuild` only
for the explicit pre-macOS-27 compatibility branch. The release script installs
them into the ignored `.build/release-tools` virtual environment. macOS 27 uses
`diskutil image`; it never invokes dmgbuild's deprecated `hdiutil` workflow.

## Evaluated alternatives

Dependencies are added only when they remove more product risk than they add.
The following libraries were evaluated during development and are not
runtime dependencies:

| Candidate | Decision | Rationale |
| --- | --- | --- |
| [SFBAudioEngine](https://github.com/sbooth/SFBAudioEngine) | Not included | Its decoders, player, conversion, and writable metadata model are valuable for broader format support. Cadence combines Apple's audio stack with selected Rust decoders. Replacing both would expand the binary, licensing review, and playback surface without solving a confirmed playback defect. Re-evaluate only if a supported-format or gapless-playback acceptance test proves the native stack insufficient. |
| [SnapshotTesting](https://github.com/pointfreeco/swift-snapshot-testing) | Keep as a later test-only option | It provides recording and image, text, and data snapshot strategies. Cadence's existing native RGBA comparator already gives deterministic macOS screenshot diffs and is integrated into the release gate. Consider a hybrid adoption when hierarchy or serialized-state snapshots become a concrete need; replacing the current image gate alone would add migration work without broader coverage. |

These are deliberate boundaries, not fallback implementations. A future change
must start with a failing product-level acceptance test, document licensing and
binary-size impact, and retain one authoritative playback or snapshot path.

## Updating the toolchain

1. Review the new macOS and Xcode requirement.
2. Update `project.yml`, documentation, and CI together.
3. Regenerate `Cadence.xcodeproj`.
4. Run `scripts/verify.sh`.
5. Manually check playback routes and the affected interface on macOS.
