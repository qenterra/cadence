# Testing

## Complete gate

```sh
bash scripts/verify.sh
```

The gate regenerates the Xcode project, validates release metadata and DMG imagery, runs SwiftFormat and SwiftLint debt checks, executes the unit and integration suite, verifies localization and Periphery findings, and inspects the built app bundle and asset catalog.

## Test layers

| Layer | Purpose | Command | Evidence limit |
| --- | --- | --- | --- |
| Unit | Models, stores, coordinators, import, playback, and release tooling | `bash scripts/verify.sh` | Does not prove prolonged playback or real libraries |
| Integration | SwiftData, managed-library, provider, and application boundaries | `bash scripts/verify.sh` | Uses controlled fixtures and the selected macOS/Xcode environment |
| Built product | Bundle metadata, document roles, icons, and appearance assets | `bash scripts/verify.sh` | Does not prove signed installation or notarization |
| Manual | Audio hardware, VoiceOver, appearance, updater, and clean-machine install | Release checklist in `docs/RELEASING.md` | Requires current human and device evidence |

## Fixtures

Use synthetic, deterministic fixtures. Do not read personal data, live user libraries, production credentials, or mutable external resources unless a separately authorized acceptance test requires them.

## Failures and flaky tests

Reproduce before repair, preserve the failing evidence, identify whether the environment or product failed, and never weaken assertions to make a gate green.

## Reachability exceptions

The Periphery baseline contains seven explicit retained declarations: three SwiftUI selection states referenced through projected bindings, two legacy SwiftData constructors retained with the historical schema, and two Swift Testing suite types whose test methods execute through macro registration. It does not suppress removed feature APIs or old UI facades. New findings still fail the gate.

The five pinned external design-library products now live in `vendor/design-system`.
Periphery retains its default exclusions and excludes only that relocated library's
index units, just as it previously excluded its external Swift package checkout.
It still scans the complete Cadence application and test sources with the same
strict baseline; unused library API does not become an app dead-code exception.
The library is compiled independently, and Cadence retains consumer, persistence,
playback-backend and coordinator integration coverage.


### CI display profile

The checked-in documentation screenshots are native 2× captures. The hosted macOS job selects a real HiDPI mode if the ephemeral runner exposes one (at least 1512 × 982 logical points); it never resizes an image or records a replacement. If no eligible mode exists, the job reports the available modes and still runs every native test. A screenshot mismatch reports both pixel sizes. Treat scroll latency as a separate measurement: inspect the reported distribution before attributing a failure to the runner or to the product. Local verification does not change the developer’s display.
