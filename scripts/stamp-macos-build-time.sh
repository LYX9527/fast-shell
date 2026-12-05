#!/bin/bash
set -euo pipefail

# The linker writes this map alongside the product. Unlike the executable,
# signing and packaging never touch it; an incremental no-op keeps its date.
map=$1
output=$2
seconds=$(/usr/bin/stat -f '%m' "$map")
built_at=$(/bin/date -u -r "$seconds" '+%Y-%m-%dT%H:%M:%SZ')
/bin/mkdir -p "$(/usr/bin/dirname "$output")"
printf '%s\n' "$built_at" > "$output"
