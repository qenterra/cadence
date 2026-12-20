#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
    echo "Usage: $0 developer-dir derived-data index-store" >&2
    exit 64
fi

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$project_root"
mkdir -p "$2/SourcePackages" "$2/PackageCache"
args=(-project Cadence.xcodeproj -scheme CadenceProduct -configuration Debug
      -derivedDataPath "$2" -packageCachePath "$2/PackageCache"
      -clonedSourcePackagesDirPath "$2/SourcePackages" -destination platform=macOS,arch=arm64
      -skipPackageUpdates -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile)
environment=(/usr/bin/env -i HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" PATH="$PATH"
             TMPDIR="${TMPDIR:-/tmp}" DEVELOPER_DIR="$1")

# Warm the pinned graph with Xcode's own SwiftPM sandbox before applying the
# extra registration restriction. Never remove the macro/manifest sandboxes to
# make this build succeed on a toolchain that cannot nest those safeguards.
"${environment[@]}" /usr/bin/xcodebuild "${args[@]}" -resolvePackageDependencies
/usr/bin/sandbox-exec -f "$project_root/scripts/no_cadence_launchservices.sb" \
    "${environment[@]}" /usr/bin/xcodebuild "${args[@]}" -jobs 2 "INDEX_DATA_STORE_DIR=$3" build
