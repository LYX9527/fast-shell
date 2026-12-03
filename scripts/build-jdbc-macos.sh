#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ $# != 2 ]]; then
    printf '%s\n' 'Usage: build-jdbc-macos.sh output.jar temporary-build-directory' >&2
    exit 2
fi
jdk="${FASTSHELL_JDK_HOME:-}"
if [[ -z "$jdk" ]]; then
    jdk="$(/usr/libexec/java_home --failfast -v 21 2>/dev/null)" || true
fi
if [[ ! -x "$jdk/bin/javac" || ! -x "$jdk/bin/jar" ]]; then
    printf '%s\n' 'error: Install an ARM64 JDK 21 or set FASTSHELL_JDK_HOME to build the JDBC worker.' >&2
    exit 1
fi
mkdir -p "$(dirname "$1")" "$2"
scratch="$(mktemp -d "$2/jdbc-worker.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
"$jdk/bin/javac" --release 21 -encoding UTF-8 -Xlint:all -Werror -d "$scratch" "$root/database/jdbc/src/main/java/fastshell/jdbc/Worker.java"
"$jdk/bin/jar" --create --file "$1" -C "$scratch" .
