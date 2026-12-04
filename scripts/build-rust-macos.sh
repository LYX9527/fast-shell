#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"

if [[ "$(uname -s)" != Darwin ]]; then
  printf '%s\n' 'error: The macOS static library must be built with Xcode on macOS.' >&2
  exit 1
fi
if ! command -v cargo >/dev/null; then
  printf '%s\n' 'error: Cargo not found. Install Rust with rustup and try again.' >&2
  exit 1
fi
if [[ "${ARCHS:-arm64}" != arm64 ]]; then
  printf '%s\n' 'error: FastShell builds for Apple Silicon (arm64) only.' >&2
  exit 1
fi

export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/build/rust}"
destination="${BUILT_PRODUCTS_DIR:-$root/build/rust-library}"
cargo_command=(cargo)
args=(build --manifest-path "$root/core/Cargo.toml" --locked -p fastshell-core --target aarch64-apple-darwin --no-default-features)
if [[ "${FASTSHELL_EXPERIMENTAL_SSH:-0}" == 1 ]]; then
  scratch="$(mktemp -d)"
  trap 'rm -rf "$scratch"' EXIT
  upstream="$(bash "$root/scripts/prepare-russh.sh" "$scratch")"
  # The source-only override retains the registry lock shared with local builds.
  cargo_command+=(--config "paths=[\"$upstream\"]")
  args+=(--features ssh)
  export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/experimental-ssh"
fi
profile=debug
if [[ "${CONFIGURATION:-Debug}" == Release ]]; then
  args+=(--release)
  profile=release
fi
"${cargo_command[@]}" "${args[@]}"
mkdir -p "$destination"
archive="$CARGO_TARGET_DIR/aarch64-apple-darwin/$profile/libfastshell_core.a"
if ! cmp -s "$archive" "$destination/libfastshell_core.a"; then
  cp "$archive" "$destination/libfastshell_core.a"
fi
