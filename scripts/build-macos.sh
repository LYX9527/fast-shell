#!/usr/bin/env bash
set -euo pipefail
# The private seed belongs to the separate signing step, never to the build.
unset FASTSHELL_UPDATE_SIGNING_KEY
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Darwin ]]; then
  printf '%s\n' 'FastShell macOS builds require macOS and full Xcode 26.2 or newer.' >&2
  exit 1
fi
if ! xcodebuild -version >/dev/null 2>&1; then
  printf '%s\n' 'Select the full Xcode installation before building FastShell.' >&2
  exit 1
fi
configuration="${1:-Debug}"
case "$configuration" in
  Debug|Release) ;;
  *) printf '%s\n' 'Usage: build-macos.sh [Debug|Release] [arm64|x86_64]' >&2; exit 2 ;;
esac
target_arch="${2:-${FASTSHELL_TARGET_ARCH:-$(uname -m)}}"
case "$target_arch" in
  arm64|x86_64) ;;
  *) printf 'Unsupported macOS architecture: %s (expected arm64 or x86_64)\n' "$target_arch" >&2; exit 2 ;;
esac
export FASTSHELL_TARGET_ARCH="$target_arch"

derived="$root/build/macos"
ssh_default=0
if [[ "$configuration" == Debug ]]; then ssh_default=1; fi
ssh="${FASTSHELL_EXPERIMENTAL_SSH:-$ssh_default}"
if [[ "$ssh" == 1 ]]; then
  derived="$root/build/macos-ssh"
fi
if [[ "$target_arch" != arm64 ]]; then
  derived="$derived-$target_arch"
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
  -configuration "$configuration" -destination "platform=macOS,arch=$target_arch" \
  -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile \
  ${extra_flags[@]+"${extra_flags[@]}"} \
  "ARCHS=$target_arch" "ONLY_ACTIVE_ARCH=YES" "FASTSHELL_TARGET_ARCH=$target_arch" \
  "FASTSHELL_EXPERIMENTAL_SSH=$ssh" "FASTSHELL_UPDATE_PUBLIC_KEY=$update_public_key" build
built_app="$derived/Build/Products/$configuration/FastShell.app"
lsreg="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "${FASTSHELL_REGISTER_BUILD_APP:-0}" != 1 && -d /Applications/FastShell.app && -x "$lsreg" ]]; then
  "$lsreg" -u "$built_app" >/dev/null 2>&1 || true
fi
printf '\nApp (%s): %s\n' "$target_arch" "$built_app"
