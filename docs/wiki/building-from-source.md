# Building from Source

Cadence 1.0.3 is available as an ad-hoc signed, non-notarized
[manual download](getting-started.md). Building from source requires an Apple
silicon Mac, macOS 26 or later, Xcode 27 or later, Homebrew, and Git.

## Setup

```sh
git clone https://github.com/QenTerra/cadence.git
cd cadence
brew bundle
./scripts/prepare_python_tools.sh
xcodegen generate --spec project.yml
open Cadence.xcodeproj
```

Follow the current [dependency instructions](https://github.com/QenTerra/cadence/blob/main/docs/dependencies.md)
before generating the project. The five design-library products are embedded
in `vendor/design-system`; no separate checkout or LFS configuration is needed.
GRDB and Sparkle remain pinned external packages.

Select the **Cadence** scheme and **My Mac**. Set `DEVELOPER_DIR` for the current
shell if Xcode is installed at a non-default path.

## Verify

```sh
bash scripts/verify.sh
git diff --check
```

The complete gate covers project generation, formatting, linting, localization,
dependency ownership, the Xcode build and tests, and release contracts.
The hosted Xcode 27 workflow runs the same verification, not a local release
attestation or manual UI review.
See the [build guide](https://github.com/QenTerra/cadence/blob/main/docs/building.md)
and [testing guide](https://github.com/QenTerra/cadence/blob/main/docs/testing.md)
for toolchain requirements, screenshot generation, and local installer checks.

Keep build output, credentials, signing material, real-library media, and
screenshots containing personal information out of commits. Use the isolated
synthetic screenshot fixture for public images.

For publication, follow [Release Process](release-process.md).
