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
./scripts/prepare_python_tools.sh
```

This installs the development tools. Cadence includes the five design-library products from 1.0.2 in `vendor/design-system`. No separate repository, sibling folder, Git LFS configuration, or network request is needed for those components or their ownership registry. GRDB and Sparkle remain pinned external packages. See [Dependencies](dependencies.md).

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
component ownership against the hash-verified embedded registry. For a standalone offline integrity check,
run `python3 scripts/verify_ui_component_ownership.py --prepare-registry`.

The hosted workflow uses GitHub's standard Apple silicon `xcode-27` runner
and calls the same full verification script, with SwiftFormat 0.63.0 and
Periphery 3.8.0 pinned to verified upstream archives. `macos-26` cannot run
this gate because that image ships Xcode 26.6. A cancelled runner or failed
graphical test is not a pass. Re-run the workflow, including through
`workflow_dispatch`, when GitHub does not assign an `xcode-27` runner. Use
the same tool versions locally.
Hosted verification never writes a release attestation; a full local
verification is still required for publishing a release.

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

### Standard-density visual references

Window comparisons use the actual AppKit backing scale: `docs/images/` holds the
original Retina (2×) captures; `docs/images/native-1x/` holds native 1× captures
of the same synthetic scenes. Neither image is resized for comparison. Missing
references, unexpected dimensions and unsupported display scales are failures.
The 1× references were [recorded](https://github.com/qenterra/cadence/actions/runs/52034836775)
from [pre-migration main](https://github.com/qenterra/cadence/tree/a0fe4333c883238c435c98ebd31f3169009bd9e2),
not from the branch being tested. The System fixture preserves the source desktop
appearance (light at 1×, dark at 2×) on the test window only. Explicit Light
and Dark are captured at both densities; no system preference is changed.

The public recording manifest contains 110 frames. The 108 static captures
have 1× references. The other two illustrate the keyboard transition in Cadence
Mode (mid-transition and settled): the recording suite still produces them,
but it does not use frames from a live animation as pixel baselines.

For an intentional UI change, keep both sets in sync. On a 1× Mac, use the
isolated screenshot test scheme with a fresh capture ID:

```sh
id=$(uuidgen)
xcodegen generate --spec project.yml
python3 scripts/check_test_isolation.py --developer-dir "${DEVELOPER_DIR:-$(xcode-select -p)}" \
  --derived-data .build/ScreenshotDerivedData --screenshot-capture-id "$id" \
  --only-testing DocumentationScreenshotTests --only-testing CollapsedNavigationScreenshotTests \
  --only-testing AllTracksVisualAcceptanceTests --only-testing CadenceModeScreenshotTests
```

The candidate PNGs are under `CadenceVisualRegression/update/<ID>/` in the
isolated test host's caches. Check the full screenshot manifest and each image's
logical dimensions against its Retina counterpart (2 Retina pixels per axis for
1 standard pixel). Review product content, text and chrome before replacing any
reference. Never bless the result of a failing comparison automatically.

## Validate the installer locally

```sh
CADENCE_RELEASE_MODE=local bash scripts/prepare_release.sh
```

The local mode produces an ad-hoc signed DMG under `.build/releases/local` for
layout and mount/copy/launch checks. It intentionally does not create a Sparkle
archive, change `appcast.xml`, or constitute a verified public release.
The 1.0.3 public distribution and the separate Developer ID/notarization
workflow are documented in [Software updates](updates.md).

GitHub Actions runs the full source verification including the native build
and tests, without creating an attestation. To record the separate release
attestation, run `bash scripts/verify.sh --release-attestation` on a Mac
with Xcode 27.

## Local-only paths

Do not commit:

- `.build/`, DerivedData, or other build output;
- `xcuserdata` or user schemes;
- certificates, profiles, private keys, or signing exports;
- `~/Music/Cadence` or any imported audio, artwork, or lyrics;
- screenshots containing a real library or personal filesystem paths.
