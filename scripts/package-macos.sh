#!/usr/bin/env bash
# Create and validate an internal-use image. This does not sign for distribution or notarize.
set -euo pipefail
if [[ $# != 2 || "${1##*/}" != FastShell.app || "$2" != *.dmg ]]; then
    printf '%s\n' 'Usage: scripts/package-macos.sh path/to/FastShell.app path/to/new.dmg' >&2
    exit 2
fi
app="$(cd "$(dirname "$1")" && pwd)/FastShell.app"
dir="$(cd "$(dirname "$2")" && pwd)"
out="$dir/$(basename "$2")"
scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ ! -e "$out" && ! -L "$out" ]] || { printf 'Refusing to overwrite %s\n' "$out" >&2; exit 2; }
expected_arch="${FASTSHELL_TARGET_ARCH:-}"
if [[ -z "$expected_arch" ]]; then
    if [[ "$out" == *-macos-x86_64.dmg || "$out" == *-x86_64.dmg ]]; then
        expected_arch="x86_64"
    else
        expected_arch="arm64"
    fi
fi
validate() {
    local helper="$1/Contents/Helpers/mosh-client"
    local fs_helper="$1/Contents/Helpers/fs"
    /bin/bash "$scripts/build-mosh-macos.sh" --verify-client "$helper" "$expected_arch" || return 1
    codesign --verify --strict "$helper" || return 1
    if [[ -f "$fs_helper" ]]; then
        [[ -x "$fs_helper" && ! -L "$fs_helper" ]] || { printf 'Bundled fs CLI helper must be a regular executable\n' >&2; return 1; }
        [[ $(lipo -archs "$fs_helper") == "$expected_arch" ]] \
            || { printf 'The bundled fs CLI must target %s only\n' "$expected_arch" >&2; return 1; }
        codesign --verify --strict "$fs_helper" || return 1
    fi
    codesign --verify --strict --deep --verbose=2 "$1" || return 1
    [[ $(lipo -archs "$1/Contents/MacOS/FastShell") == "$expected_arch" ]] \
        || { printf 'The app must target %s only\n' "$expected_arch" >&2; return 1; }
    [[ $(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$1/Contents/Info.plist") == 14.0 ]] \
        || { printf '%s\n' 'The app must declare macOS 14.0 as its minimum version' >&2; return 1; }
}
validate "$app"
scratch=$(mktemp -d "$dir/.fastshell-package.XXXXXX")
mounted=0
cleanup() {
    local lsreg="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if (( mounted )); then
        [[ ! -x "$lsreg" ]] || "$lsreg" -u "$scratch/mount/FastShell.app" >/dev/null 2>&1 || true
        hdiutil detach "$scratch/mount" -quiet || return
    fi
    [[ ! -x "$lsreg" ]] || "$lsreg" -u "$scratch/stage/FastShell.app" >/dev/null 2>&1 || true
    rm -rf "$scratch"
}
trap cleanup EXIT
mkdir "$scratch/stage" "$scratch/mount"
ditto "$app" "$scratch/stage/FastShell.app"
ln -s /Applications "$scratch/stage/Applications"
hdiutil create -quiet -volname FastShell -fs HFS+ -format UDZO -srcfolder "$scratch/stage" "$scratch/package.dmg"
hdiutil verify -quiet "$scratch/package.dmg"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$scratch/mount" "$scratch/package.dmg"
mounted=1
validate "$scratch/mount/FastShell.app"
[[ $(readlink "$scratch/mount/Applications") == /Applications ]] \
    || { printf '%s\n' 'The DMG must include an Applications link' >&2; exit 1; }
hdiutil detach -quiet "$scratch/mount"
mounted=0
ln "$scratch/package.dmg" "$out"
shasum -a 256 "$out"
