// SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
// SPDX-License-Identifier: GPL-3.0-or-later

use std::fs;
use tempfile::TempDir;
use vauchi_architecture_check::{analyze, analyze_with_generated, policy};

fn fixture(files: &[(&str, &str)]) -> TempDir {
    let root = TempDir::new().unwrap();
    for (name, source) in files {
        let path = root.path().join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, source).unwrap();
    }
    root
}

// @internal — a decoy at the wrong path must not hide an inline module's edge.
#[test]
fn inline_path_uses_rust_module_directory() {
    let root = fixture(&[
        (
            "vauchi-core/src/lib.rs",
            "mod domain { #[path = \"actual.rs\"] mod nested; } mod storage;",
        ),
        ("vauchi-core/src/actual.rs", "pub struct Decoy;"),
        (
            "vauchi-core/src/domain/actual.rs",
            "use crate::storage::Storage;",
        ),
        ("vauchi-core/src/storage.rs", "pub struct Storage;"),
    ]);
    let r = analyze(root.path()).unwrap();
    assert!(r
        .references
        .iter()
        .any(|r| r.source == "vauchi-core/domain" && r.target == "vauchi-core/storage"));
    assert!(!r.files.contains("vauchi-core/src/actual.rs"));
}

// @internal — extern-crate aliases retain cross-crate dependency direction.
#[test]
fn renamed_extern_crate_is_resolved() {
    let root = fixture(&[
        (
            "vauchi-core/src/lib.rs",
            "extern crate vauchi_app as upstream; fn f(_: upstream::App) {}",
        ),
        ("vauchi-app/src/lib.rs", "pub struct App;"),
    ]);
    let r = analyze(root.path()).unwrap();
    assert!(r.references.iter().any(|r| r.source == "vauchi-core/lib"
        && r.target == "vauchi-app/lib"
        && r.symbol.ends_with("::App")));
}

// @internal — an ABI spelling change cannot evade the export ratchet.
#[test]
fn c_unwind_exports_are_counted() {
    let root = fixture(&[(
        "vauchi-cabi/src/lib.rs",
        "pub unsafe extern \"C-unwind\" fn domain_operation() {}",
    )]);
    assert!(analyze(root.path())
        .unwrap()
        .apis
        .iter()
        .any(|a| a.ends_with("::domain_operation")));
}

const VERSION_QUERIES: &str = r#"
    use std::ffi::c_char;
    #[unsafe(no_mangle)]
    pub extern "C" fn vauchi_core_version() -> *const c_char { std::ptr::null() }
    #[unsafe(no_mangle)]
    pub extern "C" fn vauchi_contract_version() -> *const c_char { std::ptr::null() }
"#;

fn version_fixture(source: &str) -> TempDir {
    fixture(&[
        ("vauchi-cabi/src/lib.rs", "mod version;"),
        ("vauchi-cabi/src/version.rs", source),
    ])
}

// @internal — ADR-078 item 7 requires both queries before the Command/Event channel opens.
#[test]
fn cabi_version_queries_pass_the_gate_with_an_empty_api_baseline() {
    let root = version_fixture(VERSION_QUERIES);
    let report = analyze(root.path()).unwrap();
    let policy = serde_json::from_str(r#"{"schema_version":1,"crates":{"vauchi-cabi":1},"layers":{"vauchi-cabi/lib":0,"vauchi-cabi/version":0},"compatibility_modules":[]}"#).unwrap();
    let baseline =
        serde_json::from_str(r#"{"schema_version":1,"exceptions":{},"apis":[]}"#).unwrap();
    assert_eq!(policy::check(&report, &policy, &baseline), Ok(()));
}

// @internal — the C ABI owns these names in one module, including its full logical path.
#[test]
fn cabi_version_queries_in_another_crate_or_nested_module_are_legacy_apis() {
    let root = fixture(&[
        ("vauchi-core/src/lib.rs", "mod version;"),
        ("vauchi-core/src/version.rs", VERSION_QUERIES),
        ("vauchi-cabi/src/lib.rs", "mod version { mod nested; }"),
        ("vauchi-cabi/src/version/nested.rs", VERSION_QUERIES),
    ]);
    let apis = analyze(root.path()).unwrap().apis;
    assert_eq!(apis.len(), 4);
    for owner in ["vauchi_core::version", "vauchi_cabi::version::nested"] {
        for name in ["vauchi_core_version", "vauchi_contract_version"] {
            assert!(apis.contains(&format!("{owner}::cabi::{name}")));
        }
    }
}

// @internal — each change to the export or its signature keeps the C API on the ratchet.
#[test]
fn cabi_version_queries_with_a_different_signature_or_export_are_legacy_apis() {
    for (original, replacement) in [
        ("version()", "version(arg: u32)"),
        ("*const c_char", "*mut c_char"),
        ("*const c_char", "*const u32"),
        ("use std::ffi::c_char;", "type c_char = u32;"),
        ("pub extern", "pub unsafe extern"),
        ("pub extern", "pub(crate) extern"),
        (r#""C""#, r#""C-unwind""#),
        ("#[unsafe(no_mangle)]", ""),
    ] {
        let root = version_fixture(&VERSION_QUERIES.replace(original, replacement));
        assert_eq!(
            analyze(root.path()).unwrap().apis,
            [
                "vauchi_cabi::version::cabi::vauchi_core_version".into(),
                "vauchi_cabi::version::cabi::vauchi_contract_version".into(),
            ]
            .into(),
            "replaced {original:?} with {replacement:?}",
        );
    }
}

// @internal — export_name overrides no_mangle even when the Rust name is canonical.
#[test]
fn cabi_version_queries_with_a_renamed_linker_symbol_stay_on_the_ratchet() {
    let source = VERSION_QUERIES.replacen(
        "pub extern",
        r#"#[unsafe(export_name = "other_entrypoint")] pub extern"#,
        1,
    );
    let root = version_fixture(&source);
    assert_eq!(
        analyze(root.path()).unwrap().apis,
        ["vauchi_cabi::version::cabi::vauchi_core_version".into()].into(),
    );
}

// @internal — only API classification changes; the query body still contributes its edges.
#[test]
fn cabi_version_queries_preserve_dependency_edges_and_unrelated_c_exports() {
    let source = VERSION_QUERIES
        .replace("std::ptr::null()", "crate::other::pointer()")
        .replace("vauchi_contract_version", "vauchi_other_version");
    let root = fixture(&[
        ("vauchi-cabi/src/lib.rs", "mod version; mod other;"),
        ("vauchi-cabi/src/version.rs", &source),
        (
            "vauchi-cabi/src/other.rs",
            "pub fn pointer() -> *const std::ffi::c_char { std::ptr::null() }",
        ),
    ]);
    let report = analyze(root.path()).unwrap();
    assert_eq!(
        report.apis,
        ["vauchi_cabi::version::cabi::vauchi_other_version".into()].into()
    );
    assert!(report
        .references
        .iter()
        .any(|r| r.owner == "vauchi_cabi::version::vauchi_core_version"
            && r.target == "vauchi-cabi/other"));
}

// @internal — conditional production exports are part of the production union.
#[test]
fn conditional_uniffi_export_is_counted() {
    let root = fixture(&[(
        "vauchi-platform/src/lib.rs",
        "#[cfg_attr(feature = \"ffi\", uniffi::export)] pub fn domain_operation() {} #[cfg_attr(test, uniffi::export)] fn test_export() {}",
    )]);
    let r = analyze(root.path()).unwrap();
    assert!(r.apis.iter().any(|a| a.ends_with("::domain_operation")));
    assert!(!r.apis.iter().any(|a| a.ends_with("::test_export")));
}

fn metadata_with_dependency(root: &TempDir, dependency: &str) -> TempDir {
    let generated = TempDir::new().unwrap();
    let lib = root.path().join("vauchi-core/src/lib.rs");
    let manifest = root.path().join("vauchi-core/Cargo.toml");
    let json = format!(
        r#"{{"workspace_members": ["core-id"], "packages": [{{"id": "core-id", "name": "vauchi-core",
            "manifest_path": "{manifest}", "targets": [{{"name": "vauchi_core", "kind": ["lib"], "src_path": "{lib}"}}],
            "dependencies": [{{"name": "{dependency}", "rename": null, "kind": null}}]}}]}}"#,
        manifest = manifest.display(),
        lib = lib.display(),
    );
    fs::write(generated.path().join("cargo-metadata.json"), json).unwrap();
    generated
}

// @internal — a glob re-export of a dependency outside the scanned crates
// (ADR-078: `pub use vauchi_contract::*`) resolves without an edge.
#[test]
fn glob_reexport_of_a_dependency_resolves_without_an_edge() {
    let root = fixture(&[
        (
            "vauchi-core/Cargo.toml",
            "[package]\nname = \"vauchi-core\"\n",
        ),
        ("vauchi-core/src/lib.rs", "pub mod platform; pub mod types;"),
        ("vauchi-core/src/platform.rs", "pub use vauchi_contract::*;"),
        (
            "vauchi-core/src/types.rs",
            "use crate::platform::Command; pub fn f(_: Command) {}",
        ),
    ]);
    let generated = metadata_with_dependency(&root, "vauchi-contract");
    let r = analyze_with_generated(root.path(), Some(generated.path())).unwrap();
    assert!(
        !r.references
            .iter()
            .any(|r| r.target.starts_with("vauchi-contract")),
        "a dependency's symbol draws no module edge: {:?}",
        r.references
    );
}

// @internal — a glob re-export of a crate that is not a dependency stays an
// unresolved internal path, so a typo cannot hide behind the dependency rule.
#[test]
fn glob_reexport_of_a_non_dependency_is_still_unresolved() {
    let root = fixture(&[
        (
            "vauchi-core/Cargo.toml",
            "[package]\nname = \"vauchi-core\"\n",
        ),
        ("vauchi-core/src/lib.rs", "pub mod platform; pub mod types;"),
        (
            "vauchi-core/src/platform.rs",
            "pub use not_a_dependency::*;",
        ),
        (
            "vauchi-core/src/types.rs",
            "use crate::platform::Command; pub fn f(_: Command) {}",
        ),
    ]);
    let generated = metadata_with_dependency(&root, "vauchi-contract");
    let err = analyze_with_generated(root.path(), Some(generated.path())).unwrap_err();
    assert!(
        err.contains("unresolved internal path crate::platform::Command"),
        "{err}"
    );
}

// @internal — a named re-export of a dependency's type (ADR-078:
// `pub use vauchi_contract::network_cost::NetworkCost`) resolves like the glob.
#[test]
fn named_reexport_of_a_dependency_resolves_without_an_edge() {
    let root = fixture(&[
        (
            "vauchi-core/Cargo.toml",
            "[package]\nname = \"vauchi-core\"\n",
        ),
        ("vauchi-core/src/lib.rs", "pub mod settings; pub mod sync;"),
        (
            "vauchi-core/src/settings.rs",
            "pub use vauchi_contract::network_cost::NetworkCost;",
        ),
        (
            "vauchi-core/src/sync.rs",
            "use crate::settings::NetworkCost; pub fn f(_: NetworkCost) {}",
        ),
    ]);
    let generated = metadata_with_dependency(&root, "vauchi-contract");
    let r = analyze_with_generated(root.path(), Some(generated.path())).unwrap();
    assert!(!r
        .references
        .iter()
        .any(|r| r.target.starts_with("vauchi-contract")));
}
