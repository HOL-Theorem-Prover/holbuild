use std::fs;
use std::path::Path;

use holbuild_core::{ActionFailure, SpecToolchain, sha256_hex};

use super::{check_policy, hardened_git as git};
use crate::exec_action::Failure;

#[test]
fn a_cached_object_is_trusted_only_on_a_configured_branch() {
    let fixture = tempfile::tempdir().unwrap();
    let repo = fixture.path().join("repo");
    let cache = fixture.path().join("cache");
    fs::create_dir(&repo).unwrap();
    local_git(&repo, &["init", "--quiet", "-b", "master"]);
    local_git(&repo, &["commit", "--quiet", "--allow-empty", "-m", "base"]);
    let base = local_git(&repo, &["rev-parse", "HEAD"]);
    local_git(&repo, &["checkout", "-qb", "unmerged"]);
    local_git(
        &repo,
        &["commit", "--quiet", "--allow-empty", "-m", "unmerged"],
    );
    let unmerged = local_git(&repo, &["rev-parse", "HEAD"]);
    local_git(&repo, &["update-ref", "refs/pull/1/head", &unmerged]);
    local_git(&repo, &["tag", "-am", "annotated", "annotated", &base]);
    let tag = local_git(&repo, &["rev-parse", "annotated"]);
    let path = repo.to_str().unwrap();
    let rules = format!("{path}=master");
    let check = |revision: &str, rules: &str| {
        let toolchain = SpecToolchain {
            git: path.to_owned(),
            rev: revision.to_owned(),
            kernel: "stdknl".to_owned(),
        };
        check_policy(&toolchain, &cache, rules)
    };
    check(&base, &rules).unwrap();
    for revision in [&unmerged, &tag, "not-a-revision"] {
        rejected(check(revision, &rules));
    }
    let graph = cache.join("toolchain-trust").join(sha256_hex(path));
    assert_eq!(
        local_git(&graph, &["for-each-ref", "--format=%(refname)"]),
        "refs/heads/master"
    );
    for revision in [&unmerged, &tag] {
        local_git(&graph, &["fetch", "-q", "--no-tags", path, revision]);
        rejected(check(revision, &rules));
    }
    local_git(&repo, &["update-ref", "refs/heads/master", &unmerged]);
    check(&unmerged, &rules).unwrap();
    for rules in [
        format!("{path}=missing"),
        format!("{path}=../pull/1/head"),
        String::new(),
    ] {
        let error = check(&base, &rules).unwrap_err();
        assert!(error.downcast_ref::<Failure>().is_none(), "{error}");
    }
    rejected(check(&base, "/unconfigured=master"));
}

#[test]
fn wildcard_only_accepts_https_at_an_exact_commit() {
    let temp = tempfile::tempdir().unwrap();
    let https = "https://example.invalid/HOL.git";
    let full = "0123456789abcdef0123456789abcdef01234567";
    let check = |git: &str, rev: &str| {
        let toolchain = SpecToolchain {
            git: git.to_owned(),
            rev: rev.to_owned(),
            kernel: "stdknl".to_owned(),
        };
        check_policy(&toolchain, temp.path(), "*")
    };
    check(https, full).unwrap();
    rejected(check(https, "0123456"));
    rejected(check(https, "master"));
    rejected(check(temp.path().to_str().unwrap(), full));
    rejected(check("http://example.invalid/HOL.git", full));
}

fn rejected(result: anyhow::Result<()>) {
    let error = result.unwrap_err();
    assert_eq!(
        error.downcast_ref::<Failure>().unwrap().kind,
        ActionFailure::SpecRejected
    );
}

fn local_git(dir: &Path, args: &[&str]) -> String {
    let result = git(dir, "file")
        .current_dir(dir)
        .args([
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
        ])
        .args(args)
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    String::from_utf8(result.stdout)
        .unwrap()
        .trim_end()
        .to_owned()
}
