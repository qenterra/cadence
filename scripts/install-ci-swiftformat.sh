#!/usr/bin/env bash
set -euo pipefail

: "${RUNNER_TEMP:?The hosted runner temporary directory is required.}"
: "${GITHUB_PATH:?The hosted runner PATH file is required.}"

# Keep the hosted lint result independent of Homebrew's floating SwiftFormat.
version=0.63.0
sha256=28c7802e11fa5ae113d903066439c6bb1be20a8ac1ad9709c42616a7e273fb0f
url="https://github.com/nicklockwood/SwiftFormat/releases/download/${version}/swiftformat.zip"
install_dir=$(mktemp -d "${RUNNER_TEMP%/}/cadence-swiftformat.XXXXXXXX")
archive="$install_dir/swiftformat.zip"
binary="$install_dir/swiftformat"
installed=0

cleanup() {
  rm -f -- "$archive"
  if [[ "$installed" == 0 ]]; then
    rm -f -- "$binary"
    rmdir -- "$install_dir"
  fi
}
trap cleanup EXIT

curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --retry 2 --max-time 120 --output "$archive" "$url"
if ! printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 --check; then
  printf 'SwiftFormat %s archive checksum mismatch.\n' "$version" >&2
  exit 1
fi

# Read only the pinned binary; do not extract arbitrary archive paths.
unzip -p "$archive" swiftformat > "$binary"
chmod +x "$binary"
if [[ "$("$binary" --version)" != "$version" ]]; then
  printf 'Pinned SwiftFormat did not report version %s.\n' "$version" >&2
  exit 1
fi
printf '%s\n' "$install_dir" >> "$GITHUB_PATH"
installed=1
