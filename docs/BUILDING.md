# Building from source

Cadence 1.0.3 starts with an ad-hoc signed, non-notarized manual download.
See [installation](../README.md#install-cadence) for the DMG and Gatekeeper
instructions. This page covers building and verifying the source.

## Requirements

- Apple silicon Mac
- macOS 26 or later
- Xcode 27 or later with a compatible macOS SDK
- Homebrew
- Git
- Rust 1.97.1 or later (installed by `brew bundle`)

## Clone

```sh
git clone https://github.com/QenTerra/cadence.git
cd cadence
```

## Select Xcode

The verification script uses `DEVELOPER_DIR` when set, then checks the active
`xcode-select` path and common Xcode locations.

For the current shell:

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcodebuild -version
```

Change the path when your Xcode app has another name or location.

## Install development tools

```sh
brew bundle
./scripts/configure_git_lfs.sh
./scripts/prepare_python_tools.sh
```

This installs XcodeGen, SwiftFormat, SwiftLint, xcbeautify, Git LFS, and Rust. The
configuration step records Git LFS's absolute executable path so GUI-Xcode can
check out package revisions even though it does not inherit Homebrew's shell
`PATH`. All Cadence UI
presentation and shared algorithms come from QenTerra Design System. Current
source builds pin Design System 1.0.2 through Swift Package Manager; no sibling
checkout is required. The ownership check fetches the same locked commit into
an ignored local cache. See [Dependencies](DEPENDENCIES.md).

## Generate and open the project

```sh
xcodegen generate --spec project.yml
open Cadence.xcodeproj
```

Select the `Cadence` scheme and run on **My Mac**. Xcode builds the arm64
Rust archive through the build-only `CadenceRustCore` target using
`Rust/Cargo.lock`; no separate manual archive step is required.

## Verify

Run `./scripts/prepare_python_tools.sh` from [the tool setup above](#install-development-tools)
on a fresh checkout. The full gate uses that Python environment for installer
image validation.

```sh
bash scripts/verify.sh
git diff --check
```

The script regenerates the project, runs locked Rust tests, checks formatting
and linting, builds the app, runs the native tests, and checks that `Localizable.xcstrings`
matches compiler-extracted SwiftUI and Foundation strings. It also checks
component ownership against the Design System registry revision in
`Package.resolved`. To prepare that registry for a standalone ownership check,
run `python3 scripts/verify_ui_component_ownership.py --prepare-registry`.

Hosted GitHub Actions checks cover project generation, locked Rust tests,
SwiftFormat 0.63.0, linting, and release contracts. Use the same SwiftFormat
version for local verification. Hosted checks do not replace the complete local
gate with Xcode 27.

To run native tests without opening the real application, use the test-only
scheme through the guarded launcher:

```sh
python3 scripts/check_test_isolation.py --developer-dir "$DEVELOPER_DIR" --all-tests --locale en-US
```

Run from the graphical macOS session with an active 2× screen for the existing
Retina references. `--locale en-US` applies English only to the test process.
It verifies
that only the sandboxed test app can run, checks a synthetic file outside its
container before tests start, and reports changed preference fields by category
only. It never writes to the production preference domain or promotes screenshots.
Without `--all-tests` it runs two non-windowing isolation checks. Neither mode
is, by itself, the full release gate. `scripts/verify.sh` runs the whole suite
through this launcher, then builds and checks the signed Debug product from a
verification-only target that shares the real app's settings, resources and
package dependencies. Xcode does not register LaunchServices handlers for
this bundle-type target. It is not eligible for archive or release packaging;
normal app archives still use the real `Cadence` target. The full gate also
checks product metadata, assets, localization, and the complete Swift index.

To regenerate the public screenshots from the isolated production-backed test
fixture:

```sh
bash scripts/update_screenshots.sh
```

The harness uses an in-memory SwiftData repository, synthetic metadata, fixed
window contracts, and never opens `~/Music/Cadence`. It writes a full
System/Light/Dark viewport matrix to a sandbox candidate directory and promotes
the set only after all captures succeed. Review every changed PNG under
`docs/images/` before committing it. The updater checks both dimensions of every candidate
against its checked-in reference before writing anything. For an intentionally
new or resized capture, declare its dimensions in the screenshot manifest's
optional `expectedSizes` map (for example, `"new.png": [2160, 1768]`) and
update any applicable viewport contract. `CADENCE_SCREENSHOT_PROMOTE=0` validates
the captures without changing the references.

## Validate the installer locally

```sh
CADENCE_RELEASE_MODE=local bash scripts/prepare_release.sh
```

The local mode produces an ad-hoc signed DMG under `.build/releases/local` for
layout and mount/copy/launch checks. It intentionally does not create a Sparkle
archive, change `appcast.xml`, or constitute a verified public release.
The 1.0.3 public distribution and the separate Developer ID/notarization
workflow are documented in [Software updates](UPDATES.md).

GitHub Actions runs the locked Rust tests, lint, and release contract checks.
The hosted workflow skips Xcode builds and native tests; run the full gate on
a Mac with Xcode 27. To record a release attestation, run
`bash scripts/verify.sh --release-attestation` locally.

## Local-only paths

Do not commit:

- `.build/`, DerivedData, or other build output;
- `xcuserdata` or user schemes;
- certificates, profiles, private keys, or signing exports;
- `~/Music/Cadence` or any imported audio, artwork, or lyrics;
- screenshots containing a real library or personal filesystem paths.
