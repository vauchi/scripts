#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""VRS07 refuses a key-exchange list that drops the hybrid group, in each
runtime it knows, and passes the same list with the hybrid group first (CC-27)."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).resolve().parents[1] / "check-tls-key-exchange.py"

RUSTLS_OK = '[dependencies]\nrustls = { version = "0.23", default-features = false, features = ["aws_lc_rs", "prefer-post-quantum"] }\n'

# (name, path, classical-only text, the same with the hybrid group first)
LISTS = [
    ("rustls struct", "src/tls.rs",
     "let p = CryptoProvider { kx_groups: vec![kx_group::X25519, kx_group::SECP256R1], ..base };",
     "let p = CryptoProvider { kx_groups: vec![kx_group::X25519MLKEM768, kx_group::X25519], ..base };"),
    ("rustls over lines", "src/tls.rs",
     "provider.kx_groups = vec![\n    kx_group::X25519,\n    kx_group::SECP384R1,\n];",
     "provider.kx_groups = vec![\n    kx_group::X25519MLKEM768,\n    kx_group::X25519,\n];"),
    ("rustls 0.21 builder", "src/tls.rs",
     "builder.with_kx_groups(&[&X25519, &SECP256R1])",
     "builder.with_kx_groups(&[&X25519MLKEM768, &X25519])"),
    ("Go", "main.go",
     "cfg := &tls.Config{CurvePreferences: []tls.CurveID{tls.X25519, tls.CurveP256, tls.CurveP384}}",
     "cfg := &tls.Config{CurvePreferences: []tls.CurveID{tls.X25519MLKEM768, tls.X25519}}"),
    ("Node", "server.js",
     'const options = { ecdhCurve: "X25519:prime256v1:secp384r1" };',
     'const options = { ecdhCurve: "X25519MLKEM768:X25519:prime256v1" };'),
    ("Python", "serve.py",
     'context.set_ecdh_curve("prime256v1")',
     'context.set_groups("X25519MLKEM768:X25519")'),
    ("OpenSSL C", "tls.c",
     'SSL_CTX_set1_groups_list(ctx, "X25519:P-256");',
     'SSL_CTX_set1_groups_list(ctx, "X25519MLKEM768:X25519");'),
    ("openssl command", "probe.sh",
     "openssl s_client -connect host:443 -groups X25519:secp256r1",
     "openssl s_client -connect host:443 -groups X25519MLKEM768"),
    ("nginx", "deploy/nginx/site.conf",
     "    ssl_ecdh_curve X25519:prime256v1:secp384r1;",
     "    ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1;"),
    ("nginx conf command", "deploy/nginx/site.conf",
     "    ssl_conf_command Groups X25519:secp384r1;",
     "    ssl_conf_command Groups X25519MLKEM768:X25519;"),
    ("Caddy", "deploy/Caddyfile",
     "    curves x25519 secp256r1",
     "    curves x25519mlkem768 x25519"),
    ("Envoy", "envoy.yaml",
     "  ecdh_curves: [X25519, P-256]",
     "  ecdh_curves: [X25519MLKEM768, X25519]"),
    ("Java", "Tls.kt",
     'System.setProperty("jdk.tls.namedGroups", "x25519, secp256r1")',
     'System.setProperty("jdk.tls.namedGroups", "X25519MLKEM768, x25519")'),
    ("Envoy as JSON", "envoy.json",
     '{"tls_params": {"ecdh_curves": ["X25519", "P-256"]}}',
     '{"tls_params": {"ecdh_curves": ["X25519MLKEM768", "X25519"]}}'),
    ("Node as JSON", "tls.json",
     '{"ecdhCurve": "X25519:prime256v1"}',
     '{"ecdhCurve": "X25519MLKEM768:X25519"}'),
    ("JSX", "server.jsx",
     'export const options = { ecdhCurve: "X25519:prime256v1" };',
     'export const options = { ecdhCurve: "X25519MLKEM768:X25519" };'),
    ("a file named like the check", "src/tls-key-exchange.js",
     'tls.createServer({ ecdhCurve: "X25519" })',
     'tls.createServer({ ecdhCurve: "X25519MLKEM768:X25519" })'),
    ("the hybrid group named in a comment only", "src/tls.rs",
     "provider.kx_groups = vec![/* X25519MLKEM768 */ kx_group::X25519];",
     "provider.kx_groups = vec![/* first */ kx_group::X25519MLKEM768, kx_group::X25519];"),
    ("the hybrid group named in a trailing comment only", "site.conf",
     "ssl_ecdh_curve X25519:prime256v1; # not X25519MLKEM768",
     "ssl_ecdh_curve X25519MLKEM768:X25519; # hybrid first"),
    ("load balancer", "lb.tf",
     'ssl_policy = "ELBSecurityPolicy-2016-08"',
     'ssl_policy = "ELBSecurityPolicy-TLS13-1-2-PQ-2025-09"'),
]

HYBRID_LAST = [
    ("rustls", "src/tls.rs", "provider.kx_groups = vec![kx_group::X25519, kx_group::X25519MLKEM768];"),
    ("Node", "server.js", 'const options = { ecdhCurve: "X25519:X25519MLKEM768" };'),
    ("nginx", "site.conf", "ssl_ecdh_curve X25519:X25519MLKEM768;"),
]

NOT_A_LIST = [
    ("a read of the list", "src/t.rs", "let first = provider.kx_groups.first().map(|g| g.name());"),
    ("a field's type", "src/t.rs", "pub struct P {\n    pub kx_groups: Vec<&'static dyn SupportedKxGroup>,\n}"),
    ("a comparison", "src/t.rs", "assert!(a.kx_groups == b.kx_groups);"),
    ("the runtime's own list", "src/t.rs", "let p = CryptoProvider { kx_groups: DEFAULT_KX_GROUPS.to_vec(), ..base };"),
    ("prose", "notes.md", 'ecdhCurve: "X25519:prime256v1"'),
    ("Node's own default by name", "server.js", "tls.createServer({ ecdhCurve: tls.DEFAULT_ECDH_CURVE })"),
    ("Node's own default by value", "server.js", 'tls.createServer({ ecdhCurve: "auto" })'),
    ("a commented-out list", "src/t.rs", "// provider.kx_groups = vec![kx_group::X25519];"),
    ("a commented-out directive", "site.conf", "    # ssl_ecdh_curve X25519:prime256v1;"),
    ("a URL beside a hybrid-first list", "probe.sh", "openssl s_client -connect https://host -groups X25519MLKEM768"),
]


class KeyExchangeGate(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def tree(self, files):
        root = Path(tempfile.mkdtemp(dir=self.root))
        (root / "Cargo.toml").write_text(RUSTLS_OK, encoding="utf-8")
        for name, text in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text + "\n", encoding="utf-8")
        return root

    def check(self, *roots):
        ran = subprocess.run([sys.executable, str(CHECK), *map(str, roots)], capture_output=True, text=True)
        return ran.returncode, ran.stderr + ran.stdout

    def test_a_classical_only_list_fails_and_the_hybrid_first_list_passes(self):
        for name, path, classical, hybrid in LISTS:
            with self.subTest(name):
                code, said = self.check(self.tree({path: classical}))
                self.assertEqual((code, f"{path}:" in said and "VRS07 [list]" in said), (1, True), said)
                self.assertEqual(self.check(self.tree({path: hybrid}))[0], 0)

    def test_a_classical_group_before_the_hybrid_one_fails(self):
        for name, path, text in HYBRID_LAST:
            with self.subTest(name):
                code, said = self.check(self.tree({path: text}))
                self.assertEqual((code, "before the hybrid one" in said), (1, True), said)

    def test_what_is_not_a_hand_written_list_passes(self):
        for name, path, text in NOT_A_LIST:
            with self.subTest(name):
                code, said = self.check(self.tree({path: text}))
                self.assertEqual(code, 0, said)

    def test_editing_a_provider_s_list_in_place_fails_whatever_it_names(self):
        for name, text in [
            ("on one line", "provider.kx_groups.retain(|group| group.name() != NamedGroup::X25519MLKEM768);"),
            ("over two lines", "provider\n    .kx_groups\n    .retain(|group| group.name() == NamedGroup::X25519);"),
        ]:
            with self.subTest(name):
                code, said = self.check(self.tree({"src/tls.rs": text}))
                self.assertEqual((code, said.count("VRS07 [narrow]")), (1, 1), said)

    def test_an_exemption_holds_in_test_code_with_a_reason_only(self):
        classical = "let p = CryptoProvider { kx_groups: vec![kx_group::X25519], ..base };"
        cases = [
            ("in a test, reason above", "tests/peer.rs", f"// PQ-KX-EXEMPT: the classical-only peer of the test\n{classical}", 0, ""),
            ("in a test, reason on the line", "src/tls_tests.rs", f"{classical} // PQ-KX-EXEMPT: classical-only peer", 0, ""),
            ("in a test, no reason", "tests/peer.rs", f"// PQ-KX-EXEMPT:\n{classical}", 1, "gives no reason"),
            ("in production", "src/tls.rs", f"// PQ-KX-EXEMPT: an old peer\n{classical}", 1, "outside test code"),
            ("a marker alone in production", "src/tls.rs", "// PQ-KX-EXEMPT: nothing follows", 1, "outside test code"),
            ("in a Rust file's own test module", "src/tls.rs",
             f"pub fn config() {{}}\n#[cfg(test)]\nmod tests {{\n    // PQ-KX-EXEMPT: classical-only peer\n    {classical}\n}}", 0, ""),
            ("above a Rust file's test module", "src/tls.rs",
             f"// PQ-KX-EXEMPT: an old peer\n{classical}\n#[cfg(test)]\nmod tests {{}}", 1, "outside test code"),
        ]
        for name, path, text, want, phrase in cases:
            with self.subTest(name):
                code, said = self.check(self.tree({path: text}))
                self.assertEqual((code, phrase in said), (want, True), said)
        code, said = self.check(self.tree({"src/tls.rs": f"// PQ-KX-EXEMPT: an old peer\n{classical}"}))
        self.assertEqual(("VRS07 [list]" in said, "VRS07 [exempt]" in said), (True, True), said)

    def test_a_rustls_dependency_must_prefer_the_hybrid_group(self):
        cases = [
            ("no default features, no feature", '[dependencies]\nrustls = { version = "0.23", default-features = false, features = ["aws_lc_rs", "tls12"] }', 1, "without `prefer-post-quantum`"),
            ("dev dependency", '[dev-dependencies]\nrustls = { version = "0.23", default-features = false, features = ["aws_lc_rs"] }', 1, "without `prefer-post-quantum`"),
            ("table form", '[dependencies.rustls]\nversion = "0.23"\ndefault-features = false\nfeatures = ["aws_lc_rs"]', 1, "without `prefer-post-quantum`"),
            ("workspace dependency", '[workspace.dependencies]\nrustls = { version = "0.23", default-features = false }', 1, "without `prefer-post-quantum`"),
            ("target dependency", "[target.'cfg(unix)'.dependencies]\nrustls = { version = \"0.23\", default-features = false }", 1, "without `prefer-post-quantum`"),
            ("the ring provider", '[dependencies]\nrustls = { version = "0.23", features = ["ring"] }', 1, "ring provider"),
            ("ureq's ring feature", '[dependencies]\nureq = { version = "3", features = ["rustls"] }', 1, "rustls-no-provider"),
            ("renamed, the ring provider", '[dependencies]\ntransport = { package = "rustls", version = "0.23", features = ["ring"] }', 1, "ring provider"),
            ("renamed, no feature", '[dependencies]\ntls = { package = "rustls", version = "0.23", default-features = false }', 1, "without `prefer-post-quantum`"),
            ("a member adding ring to the workspace's rustls", '[dependencies]\nrustls = { workspace = true, features = ["ring"] }', 1, "ring provider"),
            ("ring through tokio-rustls", '[dependencies]\ntokio-rustls = { version = "0.26", default-features = false, features = ["ring"] }', 1, "ring provider"),
            ("default features", '[dependencies]\nrustls = "0.23"', 0, ""),
            ("default features, table", '[dependencies]\nrustls = { version = "0.23", features = ["tls12"] }', 0, ""),
            ("inherited from the workspace", "[dependencies]\nrustls = { workspace = true }", 0, ""),
            ("ureq without a provider", '[dependencies]\nureq = { version = "3", default-features = false, features = ["rustls-no-provider"] }', 0, ""),
        ]
        for name, manifest, want, phrase in cases:
            with self.subTest(name):
                root = self.tree({})
                (root / "Cargo.toml").write_text(manifest + "\n", encoding="utf-8")
                code, said = self.check(root)
                self.assertEqual((code, phrase in said), (want, True), said)

    def test_a_file_that_is_not_utf8_is_still_read(self):
        root = self.tree({})
        (root / "site.conf").write_bytes(b"\xff\n    ssl_ecdh_curve X25519:prime256v1;\n")
        code, said = self.check(root)
        self.assertEqual((code, "site.conf:2: VRS07 [list]" in said), (1, True), said)

    def test_evidence_trees_are_not_read(self):
        manifest = '[dependencies]\nrustls = { version = "0.23", default-features = false }'
        for folder in ("docs/investigations/2026-01-01-x/poc", "docs/historical/old", "archive/2025"):
            with self.subTest(folder):
                code, said = self.check(self.tree({f"{folder}/Cargo.toml": manifest}))
                self.assertEqual(code, 0, said)
        code, said = self.check(self.tree({"crates/poc/Cargo.toml": manifest}))
        self.assertEqual(code, 1, said)

    def git(self, root, *arguments):
        subprocess.run(["git", "-C", str(root), "-c", "user.email=t@example.com", "-c", "user.name=T", *arguments],
                       check=True, capture_output=True)

    def test_staged_content_is_what_is_judged(self):
        classical = 'tls.createServer({ ecdhCurve: "X25519" })\n'
        hybrid = 'tls.createServer({ ecdhCurve: "X25519MLKEM768:X25519" })\n'
        for name, staged, working, want in [
            ("a bad staged file, fixed in the working tree only", classical, hybrid, 1),
            ("a good staged file, broken in the working tree only", hybrid, classical, 0),
        ]:
            with self.subTest(name):
                root = self.tree({"server.js": staged.strip()})
                self.git(root, "init", "--quiet")
                self.git(root, "add", "-A")
                (root / "server.js").write_text(working, encoding="utf-8")
                ran = subprocess.run([sys.executable, str(CHECK), "--staged", str(root)], capture_output=True, text=True)
                self.assertEqual((ran.returncode, (str(root / "server.js") + ":1:" in ran.stderr) == bool(want)),
                                 (want, True), ran.stderr)

    def test_staged_needs_a_git_repository(self):
        ran = subprocess.run([sys.executable, str(CHECK), "--staged", str(self.tree({}))], capture_output=True, text=True)
        self.assertEqual((ran.returncode, "cannot read the staged files" in ran.stderr), (2, True), ran.stderr)

    def test_an_ignored_file_is_not_read_in_a_linked_work_tree_either(self):
        root = self.tree({"src/lib.rs": "pub fn nothing() {}", ".gitignore": "scratch/"})
        self.git(root, "init", "--quiet")
        self.git(root, "add", "-A")
        self.git(root, "commit", "--quiet", "-m", "base")
        linked = self.root / "linked"
        self.git(root, "worktree", "add", "--quiet", str(linked))
        for tree in (root, linked):
            (tree / "scratch").mkdir()
            (tree / "scratch" / "server.js").write_text('tls.createServer({ ecdhCurve: "X25519" })\n', encoding="utf-8")
            with self.subTest(tree.name):
                code, said = self.check(tree)
                self.assertEqual(code, 0, said)

    def test_a_clean_tree_says_how_much_it_read(self):
        code, said = self.check(self.tree({"src/lib.rs": "pub fn nothing() {}"}))
        self.assertEqual((code, "VRS07 OK: 2 files read" in said), (0, True), said)

    def test_one_bad_root_among_good_ones_fails_the_run(self):
        good = self.tree({"src/lib.rs": "pub fn nothing() {}"})
        bad = self.tree({"server.js": 'tls.createServer({ ecdhCurve: "X25519" })'})
        self.assertEqual(self.check(good, bad)[0], 1)

    def test_a_root_with_nothing_to_read_passes_only_when_asked(self):
        empty = Path(tempfile.mkdtemp(dir=self.root))
        ran = subprocess.run([sys.executable, str(CHECK), "--empty-ok", str(empty)], capture_output=True, text=True)
        self.assertEqual((ran.returncode, "0 files read" in ran.stdout), (0, True), ran.stderr)

    def test_a_check_that_cannot_run_does_not_pass(self):
        empty = Path(tempfile.mkdtemp(dir=self.root))
        broken = self.tree({})
        (broken / "Cargo.toml").write_text("[dependencies\nrustls = ", encoding="utf-8")
        cases = [
            ("no root named", [], "Usage"),
            ("a root that is not there", [self.root / "absent"], "is not a directory"),
            ("a root with nothing to read", [empty], "holds no file"),
            ("a manifest that does not parse", [broken], "not valid TOML"),
        ]
        for name, roots, phrase in cases:
            with self.subTest(name):
                code, said = self.check(*roots)
                self.assertEqual((code, phrase in said), (2, True), said)


if __name__ == "__main__":
    unittest.main()
