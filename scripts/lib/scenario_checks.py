# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""Source-level checks for executable scenario links (private#1448).

These checks establish that a test declaration exists beside an annotation;
they do not establish that it compiles, runs, or proves the scenario.
"""

import re
from pathlib import Path


COMMENT_LINE = re.compile(r"^\s*(?://|#(?!\[)|/\*|\*|\*/)")
STEP_FUNCTION = re.compile(
    r"#\[(?:given|when|then)\b[^\n]*\]\s*"
    r"(?:#\[[^\n]*\]\s*)*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?"
    r"fn\s+(\w+)\s*\([^)]*\)\s*(?:->\s*[^\{]+)?\{\s*\}"
)


def annotation_has_test(lines: list[str], index: int, suffix: str) -> bool:
    """Resolve only the adjacent declaration, never a later unrelated test."""
    before = index
    while before and (not lines[before - 1].strip()
                      or COMMENT_LINE.match(lines[before - 1])
                      or lines[before - 1].lstrip().startswith(("#[", "@", "["))):
        before -= 1
    after = index + 1
    while after < len(lines) and (not lines[after].strip()
                                or COMMENT_LINE.match(lines[after])):
        after += 1
    declarations = []
    for line in lines[after:]:
        if COMMENT_LINE.match(line):
            continue
        declarations.append(line.strip())
        if "{" in line or ";" in line or (suffix == ".py" and line.rstrip().endswith(":")):
            break
    declaration = " ".join(declarations)
    attributes = " ".join(line.strip() for line in lines[before:index]) + " " + declaration
    if suffix == ".rs":
        return bool(re.search(r"#\[(?:(?:\w+::)*test|rstest)(?:\([^]]*\))?\]", attributes)
                    and re.match(r"(?:#\[[^]]*\]\s*)*(?:pub\s+)?(?:async\s+)?"
                                 r"fn\s+\w+\s*\([^;{]*\)[^;{]*\{", declaration))
    if suffix == ".swift":
        return bool(re.match(r"(?:@\w+(?:\([^)]*\))?\s+)*"
                             r"func\s+(test\w*|\w+(?=\s*\())\s*\([^;{]*\)[^;{]*\{",
                             declaration)
                    and (re.search(r"\bfunc\s+test\w*\s*\(", declaration)
                         or re.search(r"@Test\b", attributes)))
    if suffix in {".kt", ".kts"}:
        return bool(re.search(r"@(?:\w+\.)*Test\b", attributes)
                    and re.match(r"(?:@[^\s]+\s+)*(?:fun)\s+(?:`[^`]+`|\w+)"
                                 r"\s*\([^;{]*\)[^;{]*\{", declaration))
    if suffix == ".cs":
        return bool(re.search(r"\[(?:Fact|Theory|Test|TestMethod)(?:\(|\])", attributes)
                    and re.match(r"(?:\[[^]]*\]\s*)*(?:public\s+)?(?:async\s+)?"
                                 r"(?:void|Task)\s+\w+\s*\([^;{]*\)[^;{]*\{", declaration))
    if suffix == ".py":
        return bool(re.match(r"(?:@[^\s]+\s+)*(?:async\s+)?def\s+test_\w+\s*\(.*\).*:", declaration))
    if suffix in {".js", ".mjs", ".ts", ".tsx"}:
        return bool(re.match(r"(?:test|it)(?:\.(?:only|each)\([^;]*\))?\s*\("
                             r"[^;]*?(?:=>\s*\{|function\s*\([^)]*\)\s*\{)", declaration))
    if suffix in {".cpp", ".cc", ".h", ".hpp"}:
        return bool(re.match(r"(?:TEST(?:_F|_P)?|TEST_CASE)\s*\([^;{]*\)\s*\{", declaration))
    if suffix == ".sh":
        return bool(re.match(r"(?:function\s+)?test_\w+\s*\(\)\s*\{", declaration))
    raise ValueError(f"no live-test recognizer for {suffix}")


def empty_steps(steps_dir: Path) -> set[str]:
    if not steps_dir.is_dir():
        raise ValueError(f"{steps_dir} is not a steps directory")
    paths = sorted(steps_dir.rglob("*.rs"))
    if not paths:
        raise ValueError(f"no Rust step files in {steps_dir}")
    return {f"{path.relative_to(steps_dir).as_posix()}::{match.group(1)}"
            for path in paths
            for match in STEP_FUNCTION.finditer(path.read_text(encoding="utf-8"))}


EMPTY_HEADER = """\
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
# Empty cucumber step functions (private#1448), relative to --steps.
# This list may only shrink: fill the body, then remove its entry.
"""


def check_empty_steps(args) -> int:
    empty = empty_steps(args.steps)
    path = args.empty_steps_baseline
    if args.write_baseline and path:
        path.write_text(EMPTY_HEADER + "".join(f"{name}\n" for name in sorted(empty)),
                        encoding="utf-8")
        print(f"Wrote {len(empty)} empty step functions to {path}")
        return 0
    baseline = set()
    if path:
        baseline = {line.strip() for line in path.read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.lstrip().startswith("#")}
        if any("::" not in name for name in baseline):
            raise ValueError(f"invalid empty-step baseline entry in {path}")
    print(f"{len(empty)} empty step function(s); {len(baseline)} in the empty-step baseline")
    for name in sorted(empty - baseline):
        print(f"  EMPTY: {name}")
    stale = baseline - empty
    if stale:
        print("remove from the empty-step baseline:")
        for name in sorted(stale):
            print(f"  {name}")
    return int(bool(empty - baseline or (args.strict and stale)))
