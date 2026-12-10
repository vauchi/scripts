#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""VRS07: no change takes the hybrid post-quantum group out of a TLS handshake.

A TLS runtime's default key-exchange list offers a hybrid ML-KEM group. A
list written by hand replaces that default, and nothing is deleted in the
diff that does it. This check refuses:

  list      a key-exchange list written by hand (rustls, Go, Node, OpenSSL,
            nginx, Caddy, HAProxy, Envoy, Java, a load balancer policy) that
            names no hybrid ML-KEM group, or names a classical group first
  narrow    a rustls provider's key-exchange list edited in place
  rustls    a rustls dependency built without default features that does not
            enable `prefer-post-quantum`, or that selects the ring provider,
            which has no ML-KEM
  exempt    a `PQ-KX-EXEMPT: <reason>` marker outside test code, or with no
            reason

It reads text; it does not see a list built at run time. The handshake
tests in each repository hold what this cannot see.

Usage: check-tls-key-exchange.py [--empty-ok] <repo_root> [<repo_root> ...]
Exit: 0 clean, 1 violations, 2 the check could not run. A root with no file
to read counts as "could not run" (a wrong path in CI must not pass) unless
--empty-ok is given, as the pre-commit hook does for a repository of prose.
Page: _private/docs/lint-errors/vrs07-tls-key-exchange.md
"""

import os
import re
import subprocess
import sys

try:
    import tomllib
except ModuleNotFoundError:
    print("check-tls-key-exchange: needs Python 3.11 or later (tomllib)", file=sys.stderr)
    sys.exit(2)

RULE = "VRS07"
MARKER = "PQ-KX-EXEMPT"
SELF = "tls-key-exchange"

SCANNED_SUFFIXES = {
    ".rs", ".go", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".py", ".rb", ".java",
    ".kt", ".kts", ".swift", ".c", ".cc", ".cpp", ".h", ".hpp", ".cs", ".sh",
    ".bash", ".zsh", ".yml", ".yaml", ".json", ".toml", ".tf", ".hcl", ".conf",
    ".cfg", ".ini", ".j2", ".tpl", ".tmpl", ".env", ".properties", ".service",
}
SCANNED_NAMES = re.compile(r"^(Caddyfile|Dockerfile|nginx|haproxy|envoy)", re.IGNORECASE)
SKIPPED_DIRS = {".git", "target", "node_modules", "vendor", "build", "dist", ".venv", ".gradle", "Pods"}
TEST_PATH = re.compile(r"(^|/)(tests?|testdata|fixtures|spec)(/|$)|_tests?\.[a-z]+$|\.test\.[a-z]+$|_test\.go$")

HYBRID = re.compile(r"(x25519|secp(256|384)r1|curve[-_]?p(256|384)|p-?(256|384))[-_]?ml[-_]?kem[-_]?\d*", re.IGNORECASE)
ANY_MLKEM = re.compile(r"ml[-_]?kem", re.IGNORECASE)
CLASSICAL = re.compile(
    r"x25519|x448|secp\d{3}[rk]1|prime256v1|curve[-_]?p-?\d{3}|\bp-?(256|384|521)\b|ffdhe\d+|brainpool",
    re.IGNORECASE,
)
RUNTIME_DEFAULT = re.compile(r"DEFAULT_KX_GROUPS|ALL_KX_GROUPS|default_provider\(\)")

# Each setter of a key-exchange list, by runtime. Group 0 starts the statement.
LIST_SETTERS = [
    ("rustls", re.compile(r"\bkx_groups\s*(:(?!:)|=(?!=))(?!\s*(Vec<|&'|&\[|Arc<|Box<))")),
    ("rustls", re.compile(r"\bwith_kx_groups\s*\(")),
    ("Go", re.compile(r"\bCurvePreferences\s*[:=]")),
    ("Node", re.compile(r"\becdhCurve\b\s*[:=]")),
    ("OpenSSL", re.compile(r"\b(SSL_(CTX_)?set1_(groups|curves)(_list)?|set1_(groups|curves)(_list)?|set_groups(_list)?|set_curves(_list)?|set_ecdh_curve)\s*\(")),
    ("openssl", re.compile(r"\bopenssl\b.*\s-(groups|curves)[\s=]")),
    ("nginx", re.compile(r"^\s*ssl_ecdh_curve\s")),
    ("nginx", re.compile(r"^\s*(proxy_|grpc_|uwsgi_)?ssl_conf_command\s+(Groups|Curves)\s")),
    ("Apache", re.compile(r"^\s*SSLOpenSSLConfCmd\s+(Groups|Curves)\s", re.IGNORECASE)),
    ("Caddy or HAProxy", re.compile(r"^\s*(curves|ssl-default-(bind|server)-curves)\s")),
    ("HAProxy", re.compile(r"\bbind\b.*\scurves\s")),
    ("Envoy", re.compile(r"\becdh_curves\s*:")),
    ("Java", re.compile(r"jdk\.tls\.namedGroups|\bsetNamedGroups\s*\(")),
]
NARROWING = re.compile(
    r"\bkx_groups\s*\.\s*(retain|retain_mut|truncate|remove|swap_remove|clear|pop|drain|dedup_by|split_off|reverse|sort\w*|rotate_\w+|swap)\s*\("
)
BALANCER_POLICY = re.compile(r"ELBSecurityPolicy-[A-Za-z0-9-]+")
STATEMENT_LINES = 16


def tracked_files(root):
    """Files to read under `root`: git's list when it is a work tree, else a walk."""
    listed = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        capture_output=True,
    )
    if listed.returncode == 0 and os.path.isdir(os.path.join(root, ".git")):
        names = [name for name in listed.stdout.decode("utf-8", "surrogateescape").split("\0") if name]
        return [name for name in names if not SKIPPED_DIRS.intersection(name.split("/"))]
    names = []
    for folder, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in SKIPPED_DIRS]
        for name in files:
            names.append(os.path.relpath(os.path.join(folder, name), root))
    return names


def is_scanned(name):
    base = os.path.basename(name)
    if SELF in base:
        return False
    return os.path.splitext(base)[1] in SCANNED_SUFFIXES or bool(SCANNED_NAMES.match(base))


def statement(lines, start, column):
    """The statement that starts at `lines[start][column:]`, to where its brackets close."""
    depth = 0
    opened = False
    taken = []
    for offset, line in enumerate(lines[start:start + STATEMENT_LINES]):
        text = line[column:] if offset == 0 else line
        taken.append(text)
        for char in text:
            if char in "([{":
                depth += 1
                opened = True
            elif char in ")]}":
                depth -= 1
        if (opened and depth <= 0) or (not opened and text.rstrip().endswith((";", ",", '"', "'"))):
            break
        if not opened and offset >= 1:
            break
    return "\n".join(taken)


def list_fault(text):
    """Why a hand-written list is refused, or None."""
    if RUNTIME_DEFAULT.search(text) and not CLASSICAL.search(HYBRID.sub(" ", text)):
        return None
    hybrid = HYBRID.search(text)
    if not hybrid:
        if ANY_MLKEM.search(text):
            return "names ML-KEM but no hybrid group this check knows"
        return "names no hybrid ML-KEM group"
    blanked = HYBRID.sub(lambda found: " " * len(found.group(0)), text)
    classical = CLASSICAL.search(blanked)
    if classical and classical.start() < hybrid.start():
        return "names a classical group before the hybrid one"
    return None


def exemption(lines, index):
    """(marked, reason) for the line at `index` or the one above it."""
    for candidate in (lines[index], lines[index - 1] if index else ""):
        found = re.search(MARKER + r"\s*:?\s*(.*)", candidate)
        if found:
            return True, found.group(1).strip(" */#-")
    return False, ""


def scan_text(name, lines):
    faults = []
    in_tests = bool(TEST_PATH.search(name))
    for index, line in enumerate(lines):
        found = []
        for runtime, setter in LIST_SETTERS:
            match = setter.search(line)
            if match:
                fault = list_fault(statement(lines, index, match.start()))
                if fault:
                    found.append(("list", f"a {runtime} key-exchange list written by hand {fault}"))
                break
        if NARROWING.search(line):
            found.append(("narrow", "a rustls provider's key-exchange list is edited in place"))
        for policy in BALANCER_POLICY.findall(line):
            if "-PQ-" not in policy and not policy.endswith("-PQ"):
                found.append(("list", f"load balancer policy {policy} is not a post-quantum one"))
        marked, reason = exemption(lines, index) if MARKER in line or (index and MARKER in lines[index - 1]) else (False, "")
        if MARKER in line:
            if not in_tests:
                faults.append((name, index + 1, "exempt", f"{MARKER} outside test code: a classical-only peer in production needs an ADR"))
            elif not reason:
                faults.append((name, index + 1, "exempt", f"{MARKER} gives no reason"))
        if found and marked and in_tests and reason:
            continue
        faults.extend((name, index + 1, kind, message) for kind, message in found)
    return faults


def rustls_entries(manifest):
    """Every `rustls` dependency entry in a parsed Cargo.toml."""
    tables = []

    def collect(table):
        for section in ("dependencies", "dev-dependencies", "build-dependencies"):
            entry = table.get(section, {}).get("rustls")
            if entry is not None:
                tables.append(entry)

    collect(manifest)
    collect(manifest.get("workspace", {}))
    for target in manifest.get("target", {}).values():
        collect(target)
    return tables


def scan_manifest(name, raw):
    try:
        manifest = tomllib.loads(raw)
    except tomllib.TOMLDecodeError as error:
        raise UnreadableInput(f"{name}: not valid TOML ({error})") from error
    faults = []
    line = next((n for n, text in enumerate(raw.splitlines(), 1) if re.match(r"\s*(rustls\s*=|\[.*\.rustls\])", text)), 1)
    for entry in rustls_entries(manifest):
        if not isinstance(entry, dict) or entry.get("workspace"):
            continue
        features = entry.get("features", [])
        if "ring" in features:
            faults.append((name, line, "rustls", "rustls selects the ring provider, which has no ML-KEM group"))
        if entry.get("default-features", True) is False and "prefer-post-quantum" not in features:
            faults.append((name, line, "rustls", "rustls is built without default features and without `prefer-post-quantum`"))
    for section in ("dependencies", "dev-dependencies"):
        ureq = manifest.get(section, {}).get("ureq")
        if isinstance(ureq, dict) and "rustls" in ureq.get("features", []):
            faults.append((name, line, "rustls", "ureq's `rustls` feature selects the ring provider; use `rustls-no-provider`"))
    return faults


class UnreadableInput(Exception):
    pass


def scan_root(root):
    faults = []
    read = 0
    for name in sorted(tracked_files(root)):
        path = os.path.join(root, name)
        is_manifest = os.path.basename(name) == "Cargo.toml"
        if not (is_manifest or is_scanned(name)) or not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as handle:
                raw = handle.read()
        except UnicodeDecodeError:
            continue
        except OSError as error:
            raise UnreadableInput(f"{path}: {error}") from error
        read += 1
        if is_manifest:
            faults.extend(scan_manifest(name, raw))
        faults.extend(scan_text(name, raw.splitlines()))
    return faults, read


def main(arguments):
    empty_ok = "--empty-ok" in arguments
    roots = [argument for argument in arguments if argument != "--empty-ok"]
    if not roots:
        print("Usage: check-tls-key-exchange.py [--empty-ok] <repo_root> [<repo_root> ...]", file=sys.stderr)
        return 2
    total = 0
    violations = 0
    for root in roots:
        if not os.path.isdir(root):
            print(f"check-tls-key-exchange: {root} is not a directory", file=sys.stderr)
            return 2
        try:
            faults, read = scan_root(root)
        except UnreadableInput as error:
            print(f"check-tls-key-exchange: {error}", file=sys.stderr)
            return 2
        if read == 0 and not empty_ok:
            print(f"check-tls-key-exchange: {root} holds no file this check reads", file=sys.stderr)
            return 2
        total += read
        for name, line, kind, message in faults:
            print(f"{os.path.join(root, name)}:{line}: {RULE} [{kind}] {message}", file=sys.stderr)
        violations += len(faults)
    if violations:
        print(
            f"\n{RULE}: {violations} violation(s). Leave the runtime's default key-exchange list in"
            " place; if a list must be written, name the hybrid group first"
            " (X25519MLKEM768).\nPage: _private/docs/lint-errors/vrs07-tls-key-exchange.md",
            file=sys.stderr,
        )
        return 1
    print(f"{RULE} OK: {total} files read, no key-exchange list drops the hybrid group.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
