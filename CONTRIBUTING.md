# Contributing

Cadence accepts focused bug fixes, tests, documentation corrections, and
well-scoped improvements.

## Before opening an issue

1. Search existing issues.
2. Reproduce the problem on macOS 26 or later.
3. Remove personal library paths, filenames, artwork, lyrics, and metadata from
   screenshots and logs.
4. Include the Cadence version, macOS version, Mac model, output device, file
   format, and exact reproduction steps when they matter.

Do not attach copyrighted audio or lyrics. A small file you created yourself is
the safest playback fixture.

## Development setup

Follow the [build guide](docs/BUILDING.md) for supported tools, Xcode setup,
and project generation. Complete [the development tool setup](docs/BUILDING.md#install-development-tools)
before running checks on a fresh checkout.

Edit `project.yml` instead of hand-editing project configuration. Regenerate
`Cadence.xcodeproj` after project changes.

## Required checks

The full local gate requires the Python image tools. From the repository root:

```sh
./scripts/prepare_python_tools.sh
bash scripts/verify.sh
git diff --check
```

The [verification guide](docs/BUILDING.md#verify) explains what the local
gate covers. Hosted GitHub Actions checks are partial and do not replace
the complete local build and test gate.

Playback glitches, AirPlay, Bluetooth route changes, spatial audio, gapless
transitions, media keys, reduced motion, VoiceOver, and large real libraries
still need manual acceptance on relevant hardware.

## Commit and review format

Follow [Release writing](docs/RELEASE_WRITING.md) for commit grammar, PR and review
comment templates, changelog entries, release notes, and publication updates.
Write in English, use a specific Conventional Commit subject of at most 72
characters, and keep one coherent outcome per change. Breaking changes include
a migration footer. PR descriptions use the repository template's section order;
review findings explain the condition, consequence, and requested change.

## Pull requests

- Keep one problem per pull request.
- Add a regression test when the behavior can be tested without hardware.
- Explain any data migration or managed-file change.
- Update public documentation when behavior, requirements, dependencies, or
  privacy changes.
- Do not commit DerivedData, `.build`, local libraries, imported media,
  credentials, private keys, provisioning profiles, or personal screenshots.

By contributing, you agree that your contribution is licensed under the
repository's MIT License.
