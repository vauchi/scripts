#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
# Usage: dotnet-build.sh <repository root>
set -euo pipefail

root=${1:?Usage: dotnet-build.sh REPOSITORY}
command -v dotnet >/dev/null 2>&1 || {
    echo "FAILED: dotnet is not installed; use the .NET SDK selected by the repository." >&2
    exit 1
}
host=$(uname -s)
case "$host" in
    MINGW* | MSYS* | CYGWIN*) on_windows=1 ;;
    *) on_windows=0 ;;
esac

ran=0
for project in "$root"/*.csproj "$root"/src/*/*.csproj "$root"/*/*.csproj; do
    [[ -f "$project" ]] || continue
    name=${project#"$root"/}
    case "$name" in
        tests/* | tools/* | *Tests.csproj) continue ;;
    esac
    windows=0
    if grep -qE '<TargetFrameworks?>[^<]*-windows|<UseWinUI>[[:space:]]*true' "$project"; then
        windows=1
    else
        status=$?
        [[ "$status" -eq 1 ]] || { echo "FAILED: cannot inspect $name" >&2; exit 1; }
    fi
    if [[ "$windows" -eq 1 && "$on_windows" -eq 0 ]]; then
        echo "  SKIP $name: it targets Windows and this host is $host; its pipeline builds it"
        continue
    fi
    args=("$project" --nologo)
    if grep -qE '<UseWinUI>[[:space:]]*true' "$project"; then
        args+=(-p:Platform=x64 -p:EnableMsixTooling=true)
    else
        status=$?
        [[ "$status" -eq 1 ]] || { echo "FAILED: cannot inspect $name" >&2; exit 1; }
    fi
    echo "  dotnet build $name"
    dotnet build "${args[@]}" || { echo "FAILED: dotnet build $name" >&2; exit 1; }
    ran=$((ran + 1))
done
if [[ "$ran" -eq 0 ]]; then
    echo "FAILED: no compatible .NET production project was built on $host." >&2
    exit 1
fi
echo "  .NET builds: $ran project(s)"
