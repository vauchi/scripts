#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# The analyzer is built from outside the caller's directory, so a local
# `.cargo/config.toml` there (the workspace's path-override [patch] block)
# cannot reach it: unused patches make a --locked build fail (private#1454).
set -euo pipefail
script_dir=$(cd "$(dirname "$0")" && pwd)
gate=${1:-$script_dir/../architecture-check.sh}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
fixture=$(cd "$fixture" && pwd -P)
mkdir -p "$fixture/workspace/.cargo" "$fixture/workspace/source" "$fixture/bin"
printf '[patch.crates-io]\n' > "$fixture/workspace/.cargo/config.toml"
for tool in rustc git; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/$tool"
    chmod +x "$fixture/bin/$tool"
done
cat > "$fixture/bin/cargo" <<'SH'
#!/usr/bin/env bash
pwd -P >> "$ARCHITECTURE_CAPTURE"
exit 42
SH
chmod +x "$fixture/bin/cargo"
status=0
(cd "$fixture/workspace" && ARCHITECTURE_CAPTURE="$fixture/directories" PATH="$fixture/bin:$PATH" \
    bash "$gate" "$fixture/workspace/source" scan) > "$fixture/log" 2>&1 || status=$?
[[ "$status" == 2 ]] || { cat "$fixture/log" >&2; echo 'FAIL: the gate did not stop at the failed build' >&2; exit 1; }
[[ -s "$fixture/directories" ]] || { echo 'FAIL: cargo was never run' >&2; exit 1; }
while IFS= read -r directory; do
    case "$directory/" in
        "$fixture/workspace/"*)
            echo "FAIL: cargo ran in $directory, where the caller's .cargo/config.toml applies" >&2
            exit 1
            ;;
    esac
done < "$fixture/directories"
echo 'PASS: the analyzer builds outside the caller'"'"'s Cargo configuration'
