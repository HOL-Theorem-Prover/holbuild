use clap::{Arg, ArgAction, Command};

const REFERENCE: &str = "Full reference: man holbuild.";

pub(super) fn tree() -> Command {
    Command::new("holbuild")
        .version(env!("CARGO_PKG_VERSION"))
        .disable_version_flag(true)
        .arg(
            Arg::new("version")
                .long("version")
                .action(ArgAction::Version)
                .help("Print version"),
        )
        .about("Project-aware build frontend for HOL4")
        .override_usage(concat!(
            "holbuild [GLOBAL OPTIONS] [build] [TARGET ...]\n",
            "       holbuild [GLOBAL OPTIONS] COMMAND [OPTIONS]",
        ))
        .after_help(
            "Omit the build command to build targets by name. Full reference: man holbuild.",
        )
        .disable_help_subcommand(true)
        .args(globals())
        .subcommands([
            build(),
            command(
                "context",
                "Show resolved project context. This command does not build the toolchain.",
            )
            .override_usage("holbuild [GLOBAL OPTIONS] context [--trknl]")
            .arg(flag("trknl")),
            session("repl", "Start a HOL REPL with project context"),
            session("run", "Run HOL with project context"),
            command("execution-plan", "Inspect a proof-step execution plan")
                .arg(operand("THEORY:[KIND:]NAME")),
            check(),
            command(
                "buildhol",
                "Build or reuse the declared HOL and print its path",
            )
            .arg(flag("trknl")),
            remote_prebuild(command("heap", "Build a configured heap")).arg(operand("NAME")),
            remote_prebuild(command("executable", "Build a configured executable heap"))
                .arg(operand("NAME")),
            command("clean", "Remove local theory outputs").arg(operands("THEORY")),
            export(),
            command("import", "Import cached build outputs").arg(operand("FILE")),
            gc(),
            command("cache", "Manage the global cache")
                .subcommand(command("gc", "Remove stale global cache entries").arg(retention())),
            action_spec(),
            exec_action(),
            run_action(),
            command("sandbox-check", "Check the worker's trusted repositories").hide(true),
        ])
}

fn command(name: &'static str, about: &'static str) -> Command {
    Command::new(name)
        .about(about)
        .after_help(REFERENCE)
        .args_override_self(true)
}

fn check() -> Command {
    remote_prebuild(command("check", "Check for oracles, axioms and hypotheses"))
        .override_usage(concat!(
            "holbuild [GLOBAL OPTIONS] check THEORY[:THEOREM] [THEORY[:THEOREM] ...]\n",
            "       holbuild [GLOBAL OPTIONS] check --fingerprint THEORY [THEORY ...]\n",
            "       holbuild [GLOBAL OPTIONS] check --with-fingerprints THEORY[:THEOREM] [...]",
        ))
        .args([
            flag("fingerprint"),
            flag("with-fingerprints"),
            operands("THEORY[:THEOREM]"),
        ])
}

fn flag(name: &'static str) -> Arg {
    Arg::new(name).long(name).action(ArgAction::SetTrue)
}

fn value(name: &'static str, metavar: &'static str) -> Arg {
    Arg::new(name).long(name).value_name(metavar)
}

fn repeated(name: &'static str, metavar: &'static str) -> Arg {
    value(name, metavar).action(ArgAction::Append)
}

fn operand(metavar: &'static str) -> Arg {
    Arg::new("operands").value_name(metavar)
}

fn operands(metavar: &'static str) -> Arg {
    operand(metavar).action(ArgAction::Append)
}

fn remote(command: Command) -> Command {
    command.args([value("remote-exec", "URL"), flag("remote-only")])
}

fn remote_prebuild(command: Command) -> Command {
    remote(command).args([
        flag("detach").hide(true),
        value("attach", "BATCH-ID").hide(true),
    ])
}

fn globals() -> impl Iterator<Item = Arg> {
    [
        value("source-dir", "PATH").help("Find the project from PATH"),
        value("cache-dir", "PATH").help("Use PATH as the cache root"),
        flag("offline").help("Disable managed network access (or HOLBUILD_OFFLINE=1)"),
        value("remote-cache", "URL"),
        flag("json").help("Write newline-delimited JSON events"),
        flag("quiet").overrides_with_all(["verbose", "verbosity"]),
        flag("verbose").overrides_with_all(["quiet", "verbosity"]),
        value("verbosity", "LEVEL")
            .value_parser(["quiet", "normal", "verbose"])
            .overrides_with_all(["quiet", "verbose"]),
        value("jobs", "N")
            .short('j')
            .help("Run up to N jobs at once"),
        value("max-heap", "MB").help("Cap each child HOL heap"),
        value("prefetch-concurrency", "N"),
        value("cooperate-dir", "DIR").help("Share a memory budget (or HOLBUILD_COOPERATE_DIR)"),
        value("machine-max-mem", "MB"),
        value("child-charge", "MB"),
        value("holdir", "PATH").hide(true),
    ]
    .into_iter()
    .map(|arg| arg.global(true))
}

fn force() -> Arg {
    value("force", "LEVEL")
        .num_args(0..=1)
        .require_equals(true)
        .default_missing_value("full")
        .value_parser(["none", "target", "theory", "project", "all", "full"])
        .overrides_with_all(["force-theory", "force-project", "force-full"])
        .help("Bypass cached outputs with --force[=theory|project|full]")
}

fn build_policy() -> Vec<Arg> {
    vec![
        force(),
        flag("fail-fast"),
        flag("check-only").help("Check leaf targets without installing their outputs"),
        flag("no-cache"),
        flag("allow-cache-timeout-discrepancy"),
        flag("no-stat-cache"),
        flag("skip-checkpoints"),
        flag("no-checkpoint-saves"),
        flag("all-checkpoints"),
        flag("skip-proof-steps"),
        flag("trace-steps"),
        flag("retain-debug-artifacts"),
        flag("emit-output-hashes"),
        flag("warn-unreachable"),
        flag("trknl"),
        value("proof-scope", "SCOPE").value_parser(["root", "all"]),
        value("tactic-timeout", "SECONDS").allow_negative_numbers(true),
        value("heavy-tactic-timeout", "SECONDS").allow_negative_numbers(true),
        value("checkpoint-seconds", "SECONDS").allow_negative_numbers(true),
        repeated("tool-cache", "NAME").help("Expose HOLBUILD_TOOL_CACHE_DIR to HOL"),
        repeated("scratch-input", "FILE").help("Expose HOLBUILD_SCRATCH_INPUT to HOL"),
        flag("skip-goalfrag").hide(true),
        flag("goalfrag-trace").hide(true),
        flag("new-ir").hide(true),
        flag("goalfrag").hide(true),
        flag("goalfrag-plan").hide(true),
        flag("force-theory").hide(true).overrides_with_all([
            "force",
            "force-project",
            "force-full",
        ]),
        flag("force-project").hide(true).overrides_with_all([
            "force",
            "force-theory",
            "force-full",
        ]),
        flag("force-full").hide(true).overrides_with_all([
            "force",
            "force-theory",
            "force-project",
        ]),
    ]
}

fn build() -> Command {
    remote(command("build", "Build project targets"))
        .override_usage("holbuild [GLOBAL OPTIONS] [build] [OPTIONS] [TARGET ...]")
        .args(build_policy())
        .args([
            flag("watch").help("Rebuild when project inputs change"),
            flag("dry-run"),
            flag("repl-on-failure"),
            flag("detach"),
            flag("probe"),
            flag("no-probe"),
            value("speculative-loading", "N")
                .num_args(0..=1)
                .require_equals(true)
                .default_missing_value("16"),
            value("priority", "N"),
            value("attach", "BATCH-ID"),
            operands("TARGET"),
        ])
}

fn session(name: &'static str, about: &'static str) -> Command {
    remote(command(name, about)).args([
        value("from", "THEORY").help("Start HOL from a theory checkpoint"),
        operands("ARG")
            .allow_hyphen_values(true)
            .trailing_var_arg(true),
    ])
}

fn export() -> Command {
    remote_prebuild(command(
        "export",
        "Export a package capsule or cached build outputs",
    ))
    .args([
        flag("build"),
        flag("closure"),
        flag("sources-only"),
        value("output", "FILE").short('o'),
        value("metadata-out", "FILE"),
        operands("TARGET"),
    ])
}

fn retention() -> Arg {
    value("retention-days", "DAYS").alias("days")
}

fn gc() -> Command {
    command("gc", "Remove stale project and cache state").args([
        retention(),
        flag("clean-only"),
        flag("cache-only"),
        flag("toolchains-only"),
        value("max-checkpoints-gb", "GB"),
    ])
}

fn action_spec() -> Command {
    command(
        "action-spec",
        "Export uncached theories for remote execution",
    )
    .args(build_policy())
    .args([flag("remote-only"), flag("upload"), operands("TARGET")])
}

fn exec_action() -> Command {
    command("exec-action", "Run an exported action as a worker").args([
        operand("SPEC-SHA256"),
        flag("sweep-only"),
        flag("share-heaps"),
        flag("share-deps-heap"),
        flag("pipeline"),
        flag("last-host"),
        flag("answer-before-upload"),
        flag("cone-records"),
        flag("inline-log"),
        value("cache-limit-gb", "N"),
        value("cache-reserve-gb", "N"),
        value("cache-min-free-gb", "N"),
        value("result", "FILE"),
        value("spec-file", "FILE"),
        repeated("blob-file", "FILE"),
        repeated("ahead-parent", "INPUT_KEY:SPEC-SHA256"),
        value("ahead-wait-seconds", "N"),
        value("checkout", "ID"),
    ])
}

fn run_action() -> Command {
    remote(command(
        "run-action",
        "Run a script in theories' contexts on workers",
    ))
    .override_usage("holbuild run-action --script S --output NAME ... TARGET ... --remote-exec URL --outputs-dir DIR\n       holbuild run-action --export-only --script S --output NAME ... TARGET ...\n       holbuild run-action --fetch-only --script S --output NAME ... TARGET ... --outputs-dir DIR")
    .args(build_policy())
    .args([
        flag("closure"),
        flag("fetch-only"),
        flag("export-only"),
        value("outputs-dir", "DIR"),
        value("profile", "PROFILE"),
        value("script", "FILE"),
        repeated("support", "FILE"),
        repeated("load", "LIBRARY"),
        repeated("output", "NAME"),
        repeated("option", "NAME=VALUE"),
        value("held", "FILE"),
        operands("TARGET"),
    ])
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use clap::Command;

    use super::tree;
    use crate::targets::COMMANDS;

    #[test]
    fn public_commands_are_shared_with_suggestions() {
        let tree = tree();
        let names = tree
            .get_subcommands()
            .filter(|command| !command.is_hide_set())
            .map(Command::get_name)
            .collect::<Vec<_>>();
        assert_eq!(names, COMMANDS);
    }

    #[test]
    fn manpage_documents_legacy_flags_that_help_hides() {
        let page = include_str!("../../../../man/holbuild.1")
            .replace("\\-", "-")
            .replace("\\&", "");
        let page = ["\\fI", "\\fR", "\\fB"]
            .into_iter()
            .fold(page, |text, mark| text.replace(mark, ""));
        let words = page.split(|ch: char| !ch.is_ascii_alphanumeric() && ch != '-');
        let documented = words.filter_map(|word| word.strip_prefix("--")).collect();
        let mut tree = tree();
        tree.build();
        check_hidden(&tree, &documented);
    }

    fn check_hidden(command: &Command, documented: &BTreeSet<&str>) {
        for arg in command.get_arguments() {
            if arg.is_hide_set()
                && let Some(long) = arg.get_long()
            {
                assert!(documented.contains(long), "{long}");
            }
            for alias in arg.get_all_aliases().unwrap_or_default() {
                assert!(documented.contains(alias), "{alias}");
            }
        }
        for child in command.get_subcommands() {
            check_hidden(child, documented);
        }
    }
}
