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
manifest="$root/core/Cargo.toml"
# Match the RDP archive's Rust runtime when both archives link into the app.
# Standalone PTY regressions still use the default toolchain and local-only workspace.
if [[ "${FASTSHELL_EXPERIMENTAL_SSH:-0}" == 1 ]]; then
  scratch="$(mktemp -d)"
  trap 'rm -rf "$scratch"' EXIT
  upstream="$(bash "$root/scripts/prepare-russh.sh" "$scratch")"
  cargo_command=(cargo +1.100.0 --config "patch.crates-io.russh.path=\"$upstream\"")
  manifest="$root/core/ssh-app/Cargo.toml"
  export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/experimental-ssh"
elif [[ "${1:-}" == --app ]]; then
  cargo_command=(cargo +1.100.0)
  export CARGO_TARGET_DIR="$CARGO_TARGET_DIR/app-local"
fi
args=(build --manifest-path "$manifest" --locked -p fastshell-core --target aarch64-apple-darwin)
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
