#!/usr/bin/env bash
set -euo pipefail

: "${RUNNER_TEMP:?The hosted runner temporary directory is required.}"
: "${GITHUB_PATH:?The hosted runner PATH file is required.}"

# Match the version and published archive digest from the upstream 3.8.0 release.
version=3.8.0
sha256=07d4e286e31dd79164df39097e0b59f533c94badbe18158464a455ea88a166d7
url="https://github.com/peripheryapp/periphery/releases/download/${version}/periphery-${version}.zip"
install_dir=$(mktemp -d "${RUNNER_TEMP%/}/cadence-periphery.XXXXXXXX")
archive="$install_dir/periphery.zip"
binary="$install_dir/periphery"
installed=0

cleanup() {
  rm -f -- "$archive"
  if [[ "$installed" == 0 ]]; then
    rm -f -- "$binary" "$install_dir/libIndexStore.dylib" "$install_dir/LICENSE.md"
    rmdir -- "$install_dir"
  fi
}
trap cleanup EXIT

curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --retry 2 --max-time 120 --output "$archive" "$url"
if ! printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check; then
  printf 'Periphery %s archive checksum mismatch.\n' "$version" >&2
  exit 1
fi

# Extract only the known members; never allow the ZIP to choose output paths.
unzip -p "$archive" periphery > "$binary"
unzip -p "$archive" libIndexStore.dylib > "$install_dir/libIndexStore.dylib"
unzip -p "$archive" LICENSE.md > "$install_dir/LICENSE.md"
chmod +x "$binary"
if [[ "$("$binary" version)" != "$version" ]]; then
  printf 'Pinned Periphery did not report version %s.\n' "$version" >&2
  exit 1
fi
printf '%s\n' "$install_dir" >> "$GITHUB_PATH"
installed=1
