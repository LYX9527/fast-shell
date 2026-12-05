#!/usr/bin/env bash
set -euo pipefail
# The private seed belongs to the separate signing step, never to the build.
unset FASTSHELL_UPDATE_SIGNING_KEY
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  printf '%s\n' 'FastShell requires an Apple Silicon Mac and full Xcode 26.2 or newer.' >&2
  exit 1
fi
if ! xcodebuild -version >/dev/null 2>&1; then
  printf '%s\n' 'Select the full Xcode installation before building FastShell.' >&2
  exit 1
fi
configuration="${1:-Debug}"
case "$configuration" in
  Debug|Release) ;;
  *) printf '%s\n' 'Usage: build-macos.sh [Debug|Release]' >&2; exit 2 ;;
esac
derived="$root/build/macos"
ssh_default=0
if [[ "$configuration" == Debug ]]; then ssh_default=1; fi
ssh="${FASTSHELL_EXPERIMENTAL_SSH:-$ssh_default}"
if [[ "$ssh" == 1 ]]; then
  derived="$root/build/macos-ssh"
fi
extra_flags=()
if [[ "${FASTSHELL_CI_TRUST_SWIFTPM_PLUGINS:-0}" == 1 ]]; then
  extra_flags+=(-skipPackagePluginValidation)
fi
update_public_key="${FASTSHELL_UPDATE_PUBLIC_KEY:-}"
if [[ -n "$update_public_key" ]]; then
  FASTSHELL_UPDATE_PUBLIC_KEY="$update_public_key" xcrun swift "$root/scripts/update-signing.swift" validate-public-key
fi
xcodebuild -project "$root/app/FastShell.xcodeproj" -scheme FastShell \
  -configuration "$configuration" -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile \
  ${extra_flags[@]+"${extra_flags[@]}"} \
  "FASTSHELL_EXPERIMENTAL_SSH=$ssh" "FASTSHELL_UPDATE_PUBLIC_KEY=$update_public_key" build
printf '\nApp: %s\n' "$derived/Build/Products/$configuration/FastShell.app"
