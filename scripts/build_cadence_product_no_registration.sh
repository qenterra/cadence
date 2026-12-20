#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
    echo "Usage: $0 developer-dir derived-data index-store" >&2
    exit 64
fi

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$project_root"
python3 -B scripts/inspect_cadence_product_build.py "$project_root"
mkdir -p "$2"
log="$(mktemp "$2/cadence-product-build.XXXXXXXX")"
printf 'Product build log: %s\n' "$log"

# This scheme builds only the bundle-type mirror; the real application target
# would cause Xcode to register its file and URL handlers even without running.
DEVELOPER_DIR="$1" /usr/bin/xcodebuild \
    -project Cadence.xcodeproj -scheme CadenceProduct -configuration Debug \
    -derivedDataPath "$2" -destination platform=macOS,arch=arm64 \
    -skipPackageUpdates -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
    -jobs 2 "INDEX_DATA_STORE_DIR=$3" build | tee "$log"

if grep -E 'RegisterWithLaunchServices|builtin-lsregisterurl' "$log"; then
    echo "Unexpected LaunchServices task in the product verification build." >&2
    exit 1
fi
DEVELOPER_DIR="$1" python3 -B scripts/inspect_cadence_product_build.py \
    "$project_root" --app "$2/Build/Products/Debug/Cadence.app"
