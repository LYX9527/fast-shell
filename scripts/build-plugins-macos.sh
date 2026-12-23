#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/go/bin:$PATH"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    printf '%s\n' 'error: FastShell native plugins build for Apple Silicon (arm64) only.' >&2
    exit 1
fi

if ! command -v go >/dev/null 2>&1; then
    printf '%s\n' 'error: Go toolchain not found. Install Go (arm64) to build FastShell native plugins.' >&2
    exit 1
fi

mode="${1:---xcode}"
cache_dir="${FASTSHELL_PLUGIN_BUILD_DIR:-$root/build/plugins}"
mkdir -p "$cache_dir"

read_app_version() {
    local plist="$root/app/FastShell/Info.plist"
    local ver=""
    if [[ -f "$plist" ]]; then
        ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null || true)"
    fi
    if [[ -z "$ver" || "$ver" == *'$('* ]]; then
        ver="$(grep -m1 'MARKETING_VERSION = ' "$root/app/FastShell.xcodeproj/project.pbxproj" | sed -E 's/.*MARKETING_VERSION = ([0-9.]+);.*/\1/' || true)"
    fi
    printf '%s' "${ver:-0.11.0}"
}

build_plugin_bundle() {
    local id="$1"
    local cmd_pkg="$2"
    local bin_name="$3"
    local proto="$4"
    local version="$5"
    local out_root="$6"

    local stage="$cache_dir/stage-$id.$$"
    rm -rf "$stage"
    mkdir -p "$stage/$id.fsplugin/bin"

    local bin_path="$stage/$id.fsplugin/bin/$bin_name"
    (
        cd "$root/plugins"
        CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 \
            go build -trimpath -ldflags="-s -w" -o "$bin_path" "$cmd_pkg"
    )
    chmod 0755 "$bin_path"
    codesign --force --sign - "$bin_path"

    local size
    size="$(stat -f '%z' "$bin_path")"
    local sha
    sha="$(shasum -a 256 "$bin_path" | awk '{print $1}')"

    cat > "$stage/$id.fsplugin/manifest.json" <<EOF
{
  "version": 1,
  "id": "$id",
  "pluginVersion": "$version",
  "protocol": $proto,
  "executable": "bin/$bin_name",
  "size": $size,
  "sha256": "$sha"
}
EOF
    chmod 0644 "$stage/$id.fsplugin/manifest.json"

    mkdir -p "$out_root"
    rm -rf "$out_root/$id.fsplugin"
    mv "$stage/$id.fsplugin" "$out_root/$id.fsplugin"
    rm -rf "$stage"
}

app_version="${FASTSHELL_PLUGIN_VERSION:-$(read_app_version)}"

case "$mode" in
    --xcode)
        dest="${2:-${TARGET_BUILD_DIR:-$cache_dir}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:-Resources}/Plugins}"
        stamp="${3:-${DERIVED_FILE_DIR:-$cache_dir}/fastshell-plugins.stamp}"
        config="${CONFIGURATION:-Debug}"
        # In Debug builds (or when FASTSHELL_EMBED_PLUGINS=1), bundle native plugins into Contents/Resources/Plugins
        # for offline local development. Release app bundles stay ultra-light and download plugins on demand.
        if [[ "$config" == "Debug" || "${FASTSHELL_EMBED_PLUGINS:-0}" == "1" ]]; then
            mkdir -p "$dest"
            build_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$app_version" "$dest"
            build_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$app_version" "$dest"
        else
            rm -rf "$dest"
        fi
        if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${PLUGINS_FOLDER_PATH:-}" ]]; then
            rm -rf "$TARGET_BUILD_DIR/$PLUGINS_FOLDER_PATH"
        fi
        mkdir -p "$(dirname "$stamp")"
        touch "$stamp"
        ;;

    --build-dir)
        dest="${2:?Usage: build-plugins-macos.sh --build-dir <output-dir>}"
        build_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$app_version" "$dest"
        build_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$app_version" "$dest"
        ;;

    --package-release)
        dist_dir="${2:?Usage: build-plugins-macos.sh --package-release <dist-dir> [version]}"
        rel_version="${3:-$app_version}"
        bundle_dir="$cache_dir/release-$rel_version"
        rm -rf "$bundle_dir"
        mkdir -p "$bundle_dir" "$dist_dir"
        build_plugin_bundle "sql" "./cmd/fastshell-plugin-sql" "fastshell-plugin-sql" 4 "$rel_version" "$bundle_dir"
        build_plugin_bundle "kafka" "./cmd/fastshell-plugin-kafka" "fastshell-plugin-kafka" 1 "$rel_version" "$bundle_dir"

        for id in sql kafka; do
            archive="$dist_dir/FastShell-Plugin-$id-$rel_version-macos-arm64.tar.gz"
            COPYFILE_DISABLE=1 tar -czf "$archive" -C "$bundle_dir" "$id.fsplugin"
            printf 'Packaged %s\n' "$archive"
        done
        ;;

    *)
        printf '%s\n' 'Usage: build-plugins-macos.sh [--xcode <PlugIns-dir> | --build-dir <dir> | --package-release <dist-dir> [version]]' >&2
        exit 2
        ;;
esac
