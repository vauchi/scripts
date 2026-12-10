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
  rustls    a rustls dependency (under any name) built without default
            features that does not enable `prefer-post-quantum`, or a
            rustls crate that selects the ring provider, which has no ML-KEM
  exempt    a `PQ-KX-EXEMPT: <reason>` marker outside test code, or with no
            reason

It reads text; it does not see a list built at run time. The handshake
tests in each repository hold what this cannot see. Comments are not
read as configuration. Evidence trees (`investigations`, `historical`,
`archive`) are not read.

Usage: check-tls-key-exchange.py [--empty-ok] [--staged] <repo_root> [...]
Exit: 0 clean, 1 violations, 2 the check could not run. A root with no file
to read counts as "could not run" (a wrong path in CI must not pass) unless
--empty-ok is given, as the pre-commit hook does for a repository of prose.
--staged judges what `git commit` would record, not the working tree.
Page: _private/docs/lint-errors/vrs07-tls-key-exchange.md
"""

import os
import re
import subprocess
import sys
import tempfile

try:
    import tomllib
except ModuleNotFoundError:
    print("check-tls-key-exchange: needs Python 3.11 or later (tomllib)", file=sys.stderr)
    sys.exit(2)

RULE = "VRS07"
MARKER = "PQ-KX-EXEMPT"
OWN_FILES = {
    "check-tls-key-exchange.py",
    "check-tls-key-exchange.test.py",
    "pre-commit-tls-key-exchange.test.sh",
}

SCANNED_SUFFIXES = {
    ".rs", ".go", ".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts",
    ".vue", ".svelte", ".php", ".scala", ".groovy", ".gradle", ".xml", ".plist",
    ".ps1", ".py", ".rb", ".java",
    ".kt", ".kts", ".swift", ".c", ".cc", ".cpp", ".h", ".hpp", ".cs", ".sh",
    ".bash", ".zsh", ".yml", ".yaml", ".json", ".toml", ".tf", ".hcl", ".conf",
    ".cfg", ".ini", ".j2", ".tpl", ".tmpl", ".env", ".properties", ".service",
}
SCANNED_NAMES = re.compile(r"^(Caddyfile|Dockerfile|nginx|haproxy|envoy)", re.IGNORECASE)
SKIPPED_DIRS = {
    ".git", "target", "node_modules", "vendor", "build", "dist", ".venv", ".gradle", "Pods",
    # Evidence of past work, never built for a release.
    "investigations", "historical", "archive",
}
SLASH_COMMENTS = {
    ".rs", ".go", ".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts", ".vue", ".svelte",
    ".php", ".scala", ".groovy", ".gradle", ".java", ".kt", ".kts", ".swift", ".c", ".cc", ".cpp",
    ".h", ".hpp", ".cs",
}
HASH_COMMENTS = {
    ".py", ".rb", ".sh", ".bash", ".zsh", ".yml", ".yaml", ".toml", ".tf", ".hcl", ".conf", ".cfg",
    ".ini", ".env", ".properties", ".service", ".ps1", "",
}
RUST_TEST_MODULE = re.compile(r"^\s*#\[cfg\(test\)\]")
TEST_PATH = re.compile(r"(^|/)(tests?|testdata|fixtures|spec)(/|$)|_tests?\.[a-z]+$|\.test\.[a-z]+$|_test\.go$")

HYBRID = re.compile(r"(x25519|secp(256|384)r1|curve[-_]?p(256|384)|p-?(256|384))[-_]?ml[-_]?kem[-_]?\d*", re.IGNORECASE)
ANY_MLKEM = re.compile(r"ml[-_]?kem", re.IGNORECASE)
CLASSICAL = re.compile(
    r"x25519|x448|secp\d{3}[rk]1|prime256v1|curve[-_]?p-?\d{3}|\bp-?(256|384|521)\b|ffdhe\d+|brainpool",
    re.IGNORECASE,
)
RUNTIME_DEFAULT = re.compile(
    r"DEFAULT_KX_GROUPS|ALL_KX_GROUPS|default_provider\(\)|DEFAULT_ECDH_CURVE|[:=]\s*[\"']auto[\"']"
)

# Each setter of a key-exchange list, by runtime. Group 0 starts the statement.
LIST_SETTERS = [
    ("rustls", re.compile(r"\bkx_groups\s*(:(?!:)|=(?!=))(?!\s*(Vec<|&'|&\[|Arc<|Box<))")),
    ("rustls", re.compile(r"\bwith_kx_groups\s*\(")),
    ("Go", re.compile(r"\bCurvePreferences[\"']?\s*[:=]")),
    ("Node", re.compile(r"\becdhCurve\b[\"']?\s*[:=]")),
    ("OpenSSL", re.compile(r"\b(SSL_(CTX_)?set1_(groups|curves)(_list)?|set1_(groups|curves)(_list)?|set_groups(_list)?|set_curves(_list)?|set_ecdh_curve)\s*\(")),
    ("openssl", re.compile(r"\bopenssl\b.*\s-(groups|curves)[\s=]")),
    ("nginx", re.compile(r"^\s*ssl_ecdh_curve\s")),
    ("nginx", re.compile(r"^\s*(proxy_|grpc_|uwsgi_)?ssl_conf_command\s+(Groups|Curves)\s")),
    ("Apache", re.compile(r"^\s*SSLOpenSSLConfCmd\s+(Groups|Curves)\s", re.IGNORECASE)),
    ("Caddy or HAProxy", re.compile(r"^\s*(curves|ssl-default-(bind|server)-curves)\s")),
    ("HAProxy", re.compile(r"\bbind\b.*\scurves\s")),
    ("Envoy", re.compile(r"\becdh_curves[\"']?\s*:")),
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
    if listed.returncode == 0 and os.path.exists(os.path.join(root, ".git")):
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
    if base in OWN_FILES:
        return False
    return os.path.splitext(base)[1] in SCANNED_SUFFIXES or bool(SCANNED_NAMES.match(base))


def without_comments(name, lines):
    """`lines` with comment text blanked, so that a comment neither sets a
    list nor names a group. Line and column positions are kept."""
    suffix = os.path.splitext(os.path.basename(name))[1]
    slash = suffix in SLASH_COMMENTS
    hashed = suffix in HASH_COMMENTS
    if not (slash or hashed):
        return list(lines)

    def blank(found):
        return re.sub(r"[^\n]", " ", found.group(0))

    text = "\n".join(lines)
    if slash:
        text = re.sub(r"/\*.*?\*/", blank, text, flags=re.DOTALL)
        text = re.sub(r"(?<![:\"'])//[^\n]*", blank, text)
    if hashed:
        text = re.sub(r"(^|(?<=\s))#[^\n]*", blank, text, flags=re.MULTILINE)
    return text.split("\n")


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


def scan_text(name, raw_lines):
    faults = []
    test_file = bool(TEST_PATH.search(name))
    test_module_from = next(
        (index for index, line in enumerate(raw_lines) if name.endswith(".rs") and RUST_TEST_MODULE.match(line)),
        len(raw_lines),
    )
    lines = without_comments(name, raw_lines)
    for index, line in enumerate(lines):
        in_tests = test_file or index > test_module_from
        found = []
        for runtime, setter in LIST_SETTERS:
            match = setter.search(line)
            if match:
                fault = list_fault(statement(lines, index, match.start()))
                if fault:
                    found.append(("list", f"a {runtime} key-exchange list written by hand {fault}"))
                break
        narrowed = NARROWING.search("\n".join(lines[index:index + 3]))
        if narrowed and narrowed.start() < len(line):
            found.append(("narrow", "a rustls provider's key-exchange list is edited in place"))
        for policy in BALANCER_POLICY.findall(line):
            if "-PQ-" not in policy and not policy.endswith("-PQ"):
                found.append(("list", f"load balancer policy {policy} is not a post-quantum one"))
        line = raw_lines[index]
        marked, reason = exemption(raw_lines, index) if MARKER in line or (index and MARKER in raw_lines[index - 1]) else (False, "")
        if MARKER in line:
            if not in_tests:
                faults.append((name, index + 1, "exempt", f"{MARKER} outside test code: a classical-only peer in production needs an ADR"))
            elif not reason:
                faults.append((name, index + 1, "exempt", f"{MARKER} gives no reason"))
        if found and marked and in_tests and reason:
            continue
        faults.extend((name, index + 1, kind, message) for kind, message in found)
    return faults


def dependencies(manifest):
    """(package, entry) for every dependency entry in a parsed Cargo.toml, the
    package being the crate the entry builds whatever name it is given."""
    found = []

    def collect(table):
        for section in ("dependencies", "dev-dependencies", "build-dependencies"):
            for key, entry in table.get(section, {}).items():
                package = entry.get("package", key) if isinstance(entry, dict) else key
                found.append((package, entry))

    collect(manifest)
    collect(manifest.get("workspace", {}))
    for target in manifest.get("target", {}).values():
        collect(target)
    return found


def scan_manifest(name, raw):
    try:
        manifest = tomllib.loads(raw)
    except tomllib.TOMLDecodeError as error:
        raise UnreadableInput(f"{name}: not valid TOML ({error})") from error
    faults = []
    line = next((n for n, text in enumerate(raw.splitlines(), 1) if re.search(r"rustls|ureq", text)), 1)
    for package, entry in dependencies(manifest):
        if not isinstance(entry, dict):
            continue
        features = entry.get("features", [])
        if "rustls" in package and "ring" in features:
            faults.append((name, line, "rustls", f"{package} selects the ring provider, which has no ML-KEM group"))
        if package == "ureq" and "rustls" in features:
            faults.append((name, line, "rustls", "ureq's `rustls` feature selects the ring provider; use `rustls-no-provider`"))
        if (
            package == "rustls"
            and not entry.get("workspace")
            and entry.get("default-features", True) is False
            and "prefer-post-quantum" not in features
        ):
            faults.append((name, line, "rustls", "rustls is built without default features and without `prefer-post-quantum`"))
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
            with open(path, encoding="utf-8", errors="replace") as handle:
                raw = handle.read()
        except OSError as error:
            raise UnreadableInput(f"{path}: {error}") from error
        read += 1
        if is_manifest:
            faults.extend(scan_manifest(name, raw))
        faults.extend(scan_text(name, raw.splitlines()))
    return faults, read


def staged_copy(root, into):
    """Writes what `git commit` would record for `root` under `into`."""
    written = subprocess.run(
        ["git", "-C", root, "checkout-index", "--all", "--force", f"--prefix={into}{os.sep}"],
        capture_output=True, text=True,
    )
    if written.returncode != 0:
        raise UnreadableInput(f"{root}: cannot read the staged files ({written.stderr.strip()})")


def main(arguments):
    flags = {"--empty-ok", "--staged"}
    empty_ok = "--empty-ok" in arguments
    staged = "--staged" in arguments
    roots = [argument for argument in arguments if argument not in flags]
    if not roots:
        print("Usage: check-tls-key-exchange.py [--empty-ok] [--staged] <repo_root> [...]", file=sys.stderr)
        return 2
    total = 0
    violations = 0
    for root in roots:
        if not os.path.isdir(root):
            print(f"check-tls-key-exchange: {root} is not a directory", file=sys.stderr)
            return 2
        try:
            if staged:
                with tempfile.TemporaryDirectory() as copy:
                    staged_copy(root, copy)
                    faults, read = scan_root(copy)
            else:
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
