use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};

use rustix::fs::{FlockOperation, flock};

fn supervisor(dir: &Path, flags: &[&str], program: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_holbuild"));
    command
        .arg0("holbuild-supervise")
        .arg("--dir")
        .arg(dir)
        .args(flags)
        .arg("--")
        .args(program)
        .stdin(Stdio::piped());
    command
}

fn shell(script: &str) -> [&str; 3] {
    ["/bin/sh", "-c", script]
}

fn wait_for_ready(child: &mut Child, expected: &str) -> BufReader<ChildStdout> {
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut ready = String::new();
    output.read_line(&mut ready).unwrap();
    assert_eq!(ready, expected);
    output
}

/// Waits with the parent pipe held open, as a live driver does.
fn finish(mut child: Child) -> i32 {
    let parent = child.stdin.take();
    let status = child.wait().unwrap();
    drop(parent);
    status.code().unwrap()
}

/// Holds `lease` from another process: a lock fd in this one would leak into
/// children that concurrent tests fork, keeping the lease held after release.
fn hold_lease(dir: &Path, lease: &Path) -> Child {
    let flags = ["--lease", lease.to_str().unwrap()];
    let mut child = supervisor(dir, &flags, &shell("echo held; exec sleep 600"))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    wait_for_ready(&mut child, "held\n");
    child
}

fn lease_is_free(lease: &Path) -> bool {
    let file = File::open(lease).unwrap();
    flock(&file, FlockOperation::NonBlockingLockExclusive).is_ok()
}

#[test]
fn child_exit_code_is_the_supervisor_exit_code() {
    let dir = tempfile::tempdir().unwrap();
    for code in [7, 127] {
        let child = supervisor(dir.path(), &[], &shell(&format!("exit {code}")))
            .spawn()
            .unwrap();
        assert_eq!(finish(child), code);
    }
}

#[test]
fn missing_program_or_directory_is_a_setup_failure() {
    let dir = tempfile::tempdir().unwrap();
    let missing = supervisor(dir.path(), &[], &["/nonexistent/program"]);
    let elsewhere = supervisor(&dir.path().join("absent"), &[], &shell("exit 0"));
    for mut command in [missing, elsewhere] {
        assert_eq!(finish(command.spawn().unwrap()), 125);
    }
}

#[test]
fn log_receives_stdout_and_stderr() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("child.log");
    let flags = ["--log", log.to_str().unwrap()];
    let child = supervisor(dir.path(), &flags, &shell("echo out; echo err >&2"))
        .spawn()
        .unwrap();
    assert_eq!(finish(child), 0);
    assert_eq!(fs::read_to_string(&log).unwrap(), "out\nerr\n");
}

#[test]
fn children_read_end_of_input_while_the_parent_pipe_stays_open() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("child.log");
    let flags = ["--log", log.to_str().unwrap()];
    let child = supervisor(dir.path(), &flags, &shell("timeout 5 cat; echo $?"))
        .spawn()
        .unwrap();
    assert_eq!(finish(child), 0);
    assert_eq!(fs::read_to_string(&log).unwrap(), "0\n");
}

#[test]
fn parent_death_while_waiting_for_the_lease_starts_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let lease = dir.path().join("lease");
    let marker = dir.path().join("started");
    let mut holder = hold_lease(dir.path(), &lease);
    let script = format!("touch '{}'", marker.display());
    let flags = ["--lease", lease.to_str().unwrap()];
    let mut child = supervisor(dir.path(), &flags, &shell(&script))
        .spawn()
        .unwrap();
    drop(child.stdin.take());
    assert_eq!(child.wait().unwrap().code(), Some(125));
    assert!(!marker.exists());
    drop(holder.stdin.take());
    assert_eq!(holder.wait().unwrap().code(), Some(143));
    assert!(lease_is_free(&lease));
}

#[test]
fn cancel_kills_a_term_ignoring_group_and_releases_the_lease() {
    let dir = tempfile::tempdir().unwrap();
    let lease = dir.path().join("lease");
    let flags = ["--lease", lease.to_str().unwrap()];
    let script = "trap '' TERM; sleep 600 & echo ready; wait";
    let mut child = supervisor(dir.path(), &flags, &shell(script))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = wait_for_ready(&mut child, "ready\n");
    let cancelled = Instant::now();
    drop(child.stdin.take());
    assert_eq!(child.wait().unwrap().code(), Some(137));
    output.read_to_end(&mut Vec::new()).unwrap();
    assert!(cancelled.elapsed() < Duration::from_secs(5));
    assert!(lease_is_free(&lease));
}

#[test]
fn cancel_is_scoped_and_a_completed_handle_can_close_safely() {
    let dir = tempfile::tempdir().unwrap();
    let script = "trap '' TERM; /bin/sleep 600 & echo ready; wait";
    let mut first = supervisor(dir.path(), &[], &shell(script))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut second = supervisor(dir.path(), &[], &shell(script))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    for child in [&mut first, &mut second] {
        wait_for_ready(child, "ready\n");
    }
    drop(first.stdin.take());
    assert_eq!(first.wait().unwrap().code(), Some(137));
    assert!(second.try_wait().unwrap().is_none());

    let mut later = supervisor(dir.path(), &[], &shell("echo later; exit 0"))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = String::new();
    later
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut output)
        .unwrap();
    assert!(later.wait().unwrap().success());
    drop(later.stdin.take());
    assert_eq!(output, "later\n");
    assert!(second.try_wait().unwrap().is_none());
    drop(second.stdin.take());
    assert_eq!(second.wait().unwrap().code(), Some(137));
}

#[test]
#[cfg(target_os = "linux")]
fn captured_output_keeps_an_exited_leaders_group_cancellable_without_ps() {
    use std::os::unix::fs::PermissionsExt as _;

    let dir = tempfile::tempdir().unwrap();
    let ps = dir.path().join("ps");
    fs::write(&ps, "#!/bin/sh\nprintf called > ps-calls\nexit 127\n").unwrap();
    fs::set_permissions(&ps, fs::Permissions::from_mode(0o700)).unwrap();
    let script = r#"
        leader=$$
        (
            trap '' TERM
            while read -r pid comm state rest < "/proc/$leader/stat" 2>/dev/null &&
                [ "$state" != Z ]; do /bin/sleep 0.02; done
            echo ready
            /bin/sleep 8
            echo survived
        ) &
    "#;
    let mut child = supervisor(dir.path(), &["--capture"], &shell(script))
        .env("PATH", dir.path())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = wait_for_ready(&mut child, "ready\n");
    drop(child.stdin.take());
    assert!(child.wait().unwrap().success());
    assert_eq!(output.read_to_string(&mut String::new()).unwrap(), 0);
    assert!(!dir.path().join("ps-calls").exists());
}

#[test]
fn an_inner_child_failure_does_not_finish_the_outer_child() {
    let dir = tempfile::tempdir().unwrap();
    let outer_script = "echo ready; while [ ! -e release ]; do /bin/sleep 0.02; done; exit 0";
    let mut outer = supervisor(dir.path(), &[], &shell(outer_script))
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    wait_for_ready(&mut outer, "ready\n");
    let inner = supervisor(dir.path(), &[], &shell("exit 7"))
        .spawn()
        .unwrap();
    assert_eq!(finish(inner), 7);
    assert!(outer.try_wait().unwrap().is_none());
    fs::write(dir.path().join("release"), b"").unwrap();
    assert_eq!(finish(outer), 0);
}
