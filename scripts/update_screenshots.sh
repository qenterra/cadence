#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_root="$(cd "$script_dir/.." && pwd)"

if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    developer_dir="$DEVELOPER_DIR"
else
    developer_dir=""
    for candidate in \
        "$(xcode-select -p 2>/dev/null || true)" \
        "/Applications/Xcode.app/Contents/Developer" \
        "/Applications/Developing & Coding/Xcode.app/Contents/Developer"; do
        if [[ -d "$candidate" && "$candidate" != "/Library/Developer/CommandLineTools" ]]; then
            developer_dir="$candidate"
            break
        fi
    done
fi

if [[ -z "$developer_dir" || ! -d "$developer_dir" ]]; then
    echo "Full Xcode was not found. Set DEVELOPER_DIR to Xcode.app/Contents/Developer." >&2
    exit 1
fi

cd "$project_root"
xcodegen generate --spec project.yml

# The runner can write only inside its own sandbox. A fresh capture ID keeps
# stale files from satisfying this run's completeness check.
capture_id="$(/usr/bin/uuidgen)"
host_cache="$HOME/Library/Containers/com.qenterra.cadence.testhost/Data/Library/Caches"
candidate_dir="$host_cache/CadenceVisualRegression/update/$capture_id"
manifest="$project_root/scripts/documentation-screenshot-manifest.json"
expected_list="$(mktemp "${TMPDIR:?}/cadence-screenshot-expected.XXXXXX")"
actual_list="$(mktemp "${TMPDIR:?}/cadence-screenshot-actual.XXXXXX")"
mkdir -p "$project_root/.build"

python3 -c 'import json, sys; data=json.load(open(sys.argv[1])); print("\n".join(data["files"]))' \
    "$manifest" | sort > "$expected_list"
expected_candidate_count="$(wc -l < "$expected_list" | tr -d ' ')"

cleanup_lists() {
    unlink "$expected_list" 2>/dev/null || true
    unlink "$actual_list" 2>/dev/null || true
}

trap cleanup_lists EXIT

is_supported_minimum_height() {
    [[ "$1" == "1752" || "$1" == "1768" ]]
}

is_supported_wide_height() {
    [[ "$1" == "1800" || "$1" == "1816" ]]
}

is_supported_large_height() {
    [[ "$1" == "2664" || "$1" == "2680" ]]
}

python3 -B "$project_root/scripts/check_test_isolation.py" \
    --developer-dir "$developer_dir" \
    --derived-data "$project_root/.build/ScreenshotDerivedData" \
    --screenshot-capture-id "$capture_id" \
    --only-testing DocumentationScreenshotTests \
    --only-testing CollapsedNavigationScreenshotTests \
    --only-testing AllTracksVisualAcceptanceTests \
    --only-testing CadenceModeScreenshotTests | xcbeautify

# Promote only the files from this isolated run, after the host exits.
[[ -d "$candidate_dir" ]]
candidate_count="$(find "$candidate_dir" -maxdepth 1 -type f -name '*.png' | wc -l | tr -d ' ')"
if [[ "$candidate_count" != "$expected_candidate_count" ]]; then
    echo "Expected $expected_candidate_count documentation screenshot candidates, found $candidate_count." >&2
    exit 70
fi
find "$candidate_dir" -maxdepth 1 -type f -name '*.png' -exec basename {} \; | sort > "$actual_list"
if ! cmp -s "$expected_list" "$actual_list"; then
    echo "Documentation screenshot candidates do not match the manifest:" >&2
    diff -u "$expected_list" "$actual_list" >&2 || true
    exit 71
fi
# Decode every PNG and verify *both* dimensions, including scenes outside the
# legacy viewport-specific checks below. No checkout writes precede validation.
DEVELOPER_DIR="$developer_dir" xcrun swift "$script_dir/validate_screenshot_candidates.swift" \
    "$candidate_dir" "$project_root/docs/images" "$manifest"

for image in "$candidate_dir"/cadence-{library,now-playing,tags}.png; do
    [[ -f "$image" ]]
    [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "2160" ]]
    is_supported_minimum_height "$(sips -g pixelHeight "$image" | tail -n 1 | awk '{print $2}')"
done

for scene in home library album now-playing import-review; do
    for viewport in min ideal wide; do
        case "$viewport" in
            min) expected_width=2160 ;;
            ideal) expected_width=3024 ;;
            wide) expected_width=2880 ;;
        esac
        for appearance in system light dark; do
            image="$candidate_dir/qa-$scene-$viewport-$appearance.png"
            [[ -f "$image" ]]
            [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "$expected_width" ]]
        done
    done
done

for image in \
    "$candidate_dir/qa-library-collapsed-min-dark.png" \
    "$candidate_dir/qa-now-playing-collapsed-min-dark.png"; do
    [[ -f "$image" ]]
    [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "2160" ]]
    is_supported_minimum_height "$(sips -g pixelHeight "$image" | tail -n 1 | awk '{print $2}')"
done

for appearance in system light dark; do
    image="$candidate_dir/qa-empty-home-min-$appearance.png"
    [[ -f "$image" ]]
    [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "2160" ]]
done

long_copy_home_image="$candidate_dir/qa-home-min-long-copy-dark.png"
[[ -f "$long_copy_home_image" ]]
[[ "$(sips -g pixelWidth "$long_copy_home_image" | tail -n 1 | awk '{print $2}')" == "2160" ]]

settings_image="$candidate_dir/cadence-settings.png"
[[ -f "$settings_image" ]]
[[ "$(sips -g pixelWidth "$settings_image" | tail -n 1 | awk '{print $2}')" == "1680" ]]
for tab in general playback library libraryActivity interface shortcuts updates advanced about; do
    for appearance in system light dark; do
        image="$candidate_dir/qa-settings-$tab-$appearance.png"
        [[ -f "$image" ]]
        [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "1680" ]]
    done
done

for image in "$candidate_dir"/qa-cadence-mode-*min-*.png; do
    [[ -f "$image" ]]
    [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "2160" ]]
    is_supported_minimum_height "$(sips -g pixelHeight "$image" | tail -n 1 | awk '{print $2}')"
done

for image in "$candidate_dir"/qa-cadence-mode-wide-*.png; do
    [[ -f "$image" ]]
    [[ "$(sips -g pixelWidth "$image" | tail -n 1 | awk '{print $2}')" == "2880" ]]
    is_supported_wide_height "$(sips -g pixelHeight "$image" | tail -n 1 | awk '{print $2}')"
done

large_cadence_image="$candidate_dir/qa-cadence-mode-large-dark.png"
[[ -f "$large_cadence_image" ]]
[[ "$(sips -g pixelWidth "$large_cadence_image" | tail -n 1 | awk '{print $2}')" == "4400" ]]
is_supported_large_height "$(sips -g pixelHeight "$large_cadence_image" | tail -n 1 | awk '{print $2}')"

if [[ "${CADENCE_SCREENSHOT_PROMOTE:-1}" != "1" ]]; then
    echo "Verified $candidate_count screenshot candidates in $candidate_dir; promotion skipped."
    exit 0
fi
while IFS= read -r filename; do
    cp -f "$candidate_dir/$filename" "$project_root/docs/images/$filename"
done < "$expected_list"
for obsolete_settings_image in "$project_root"/docs/images/qa-settings-sidebar-{system,light,dark}.png; do
    unlink "$obsolete_settings_image" 2>/dev/null || true
done
