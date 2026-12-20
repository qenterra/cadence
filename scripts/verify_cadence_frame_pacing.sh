#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_root="$(cd "$script_dir/.." && pwd)"
derived_data="$project_root/.build/DerivedData-FramePacing"

developer_dir="${DEVELOPER_DIR:-/Applications/Developing & Coding/Xcode.app/Contents/Developer}"
if [[ ! -d "$developer_dir" ]]; then
    echo "Full Xcode was not found. Set DEVELOPER_DIR." >&2
    exit 1
fi

run_id="$(/usr/bin/uuidgen)"
result_dir="$derived_data/Logs/Test"
mkdir -p "$result_dir"
result="$result_dir/FramePacing-$run_id.xcresult"
host_cache="$HOME/Library/Containers/com.qenterra.cadence.testhost/Data/Library/Caches"
receipt="$host_cache/CadenceFramePacing/$run_id.txt"
if [[ -e "$receipt" || -L "$receipt" ]]; then
    echo "Unexpected existing frame-pacing receipt for $run_id." >&2
    exit 1
fi

cd "$project_root"
xcodegen generate --spec project.yml

python3 -B "$project_root/scripts/check_test_isolation.py" \
    --developer-dir "$developer_dir" \
    --configuration Release \
    --derived-data "$derived_data" \
    --result-bundle "$result" \
    --frame-pacing-run "$run_id" \
    --only-testing CadenceModeFramePacingTests | xcbeautify

# Require measured samples from this invocation, even when Xcode retains no
# successful attachments and would report a filtered or skipped test as green.
if [[ ! -f "$receipt" || -L "$receipt" ]] \
    || ! grep -Fqx "Cadence frame pacing measurement: $run_id" "$receipt" \
    || [[ "$(grep -Fc ' FPS, longest ' "$receipt")" != "3" ]] \
    || ! grep -Fq 'tap latency max ' "$receipt"; then
    echo "Missing native frame-pacing measurement for $run_id ($result)." >&2
    exit 1
fi
measurement="$result_dir/FramePacing-$run_id.measurement.txt"
mv "$receipt" "$measurement"
cat "$measurement"
