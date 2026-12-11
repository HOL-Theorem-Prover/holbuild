mod complete;
mod tree;

use std::io::{self, Write};
use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use clap::error::{ContextKind, ContextValue, ErrorKind};
use clap::{Arg, ArgMatches, Command};

use crate::status::Mode;
use crate::targets::{COMMANDS, did_you_mean};
use crate::toolchain::Kernel;

pub(crate) const CONTEXT_USAGE: &str = "usage: holbuild context [--trknl]";

pub(crate) struct Invocation {
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
    pub(crate) first_word: Option<String>,
    pub(crate) command: String,
    pub(crate) options: ArgMatches,
}

pub(crate) fn parse(words: &[String]) -> Result<Option<Invocation>> {
    let mut tree = tree::tree().args_override_self(true);
    tree.build();
    if let Some(("__complete", words)) = words
        .split_first()
        .map(|(head, tail)| (head.as_str(), tail))
    {
        complete::print(&tree, words)?;
        return Ok(None);
    }
    let (args, name, first_word) = select_command(&tree, words)?;
    let mut matches = match tree.try_get_matches_from(args) {
        Ok(matches) => matches,
        Err(error)
            if matches!(
                error.kind(),
                ErrorKind::DisplayHelp | ErrorKind::DisplayVersion
            ) =>
        {
            io::stdout()
                .lock()
                .write_all(error.to_string().as_bytes())?;
            return Ok(None);
        }
        Err(error) => bail!("{}", diagnostic(&error, name, words)),
    };
    let (name, options) = matches
        .remove_subcommand()
        .context("missing holbuild command")?;
    let targets = options
        .try_get_many::<String>("operands")
        .ok()
        .flatten()
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    let jobs = job_count(&options, words)?;
    let invocation = Invocation {
        jobs,
        source_dir: options.get_one::<String>("source-dir").map(PathBuf::from),
        targets,
        first_word,
        command: name,
        options,
    };
    validate(&invocation)?;
    Ok(Some(invocation))
}

fn select_command<'a>(
    tree: &Command,
    words: &'a [String],
) -> Result<(Vec<String>, &'a str, Option<String>)> {
    let position = first_operand(tree, words);
    let command = words.get(position).filter(|word| !word.starts_with('-'));
    let implicit = command.is_none_or(|word| tree.find_subcommand(word).is_none());
    if let Some(word) = command {
        if word == "goalfrag-plan" {
            bail!("goalfrag-plan has been removed; use execution-plan THEORY:THEOREM");
        }
        if implicit && has_help(words) {
            bail!(
                "unknown command: {word}{}",
                did_you_mean(word, COMMANDS.into_iter())
            );
        }
    }
    let first_word = implicit.then_some(command).flatten().cloned();
    let name = if implicit {
        "build"
    } else {
        command.map_or("build", String::as_str)
    };
    if let Some(option) = words.iter().find(|word| driver_heap_option(word)) {
        bail!("unknown {name} option: {option}");
    }
    let args = if matches!(name, "run" | "repl") && !has_help(words) {
        let session = tree
            .find_subcommand(name)
            .context("missing session command")?;
        session_arguments(session, words, position)?
    } else {
        arguments(words, position, implicit)
    };
    Ok((args, name, first_word))
}

fn job_count(options: &ArgMatches, words: &[String]) -> Result<Option<NonZeroUsize>> {
    options
        .get_one::<String>("jobs")
        .map(|value| {
            let spelling = if words.iter().any(|word| word.starts_with("-j")) {
                "-j"
            } else {
                "--jobs"
            };
            positive(spelling, value)
        })
        .transpose()
}

fn positive(option: &str, value: &str) -> Result<NonZeroUsize> {
    value
        .parse()
        .map_err(|_| anyhow::anyhow!("{option} must be a positive integer"))
}

fn arguments(words: &[String], position: usize, implicit: bool) -> Vec<String> {
    let mut args = vec!["holbuild".to_owned()];
    args.extend_from_slice(&words[..position]);
    let remaining = &words[position..];
    if has_help(words) {
        if !implicit {
            args.push(remaining[0].clone());
            if remaining[0] == "cache" && remaining.get(1).is_some_and(|word| word == "gc") {
                args.push("gc".to_owned());
            }
        }
        args.push("--help".to_owned());
    } else {
        if implicit && remaining.first().is_none_or(|word| word != "--version") {
            args.push("build".to_owned());
        }
        args.extend_from_slice(remaining);
    }
    args
}

fn session_arguments(session: &Command, words: &[String], position: usize) -> Result<Vec<String>> {
    let mut args = vec!["holbuild".to_owned()];
    args.extend_from_slice(&words[..=position]);
    let mut operands = Vec::new();
    let mut cursor = position + 1;
    let mut from = false;
    while let Some(word) = words.get(cursor) {
        cursor += 1;
        if let Some(arg) = find_option(session, word) {
            let from_option = arg.get_id() == "from" && operands.is_empty();
            if arg.is_global_set()
                || matches!(arg.get_id().as_str(), "remote-only" | "remote-exec")
                || from_option
            {
                if from_option && std::mem::replace(&mut from, true) {
                    bail!("--from given more than once");
                }
                args.push(word.clone());
                if takes_separate_value(arg, word) {
                    let value = words.get(cursor).with_context(|| missing_operand(arg))?;
                    if from_option && value.starts_with('-') {
                        bail!("--from requires THEORY");
                    }
                    args.push(value.clone());
                    cursor += 1;
                }
                continue;
            }
        }
        operands.push(word.clone());
    }
    if !operands.is_empty() {
        args.push("--".to_owned());
        args.extend(operands);
    }
    Ok(args)
}

fn missing_operand(arg: &Arg) -> String {
    let long = arg.get_long().unwrap_or_default();
    let metavar = arg
        .get_value_names()
        .and_then(|names| names.first())
        .map_or("VALUE", clap::builder::Str::as_str);
    format!("--{long} requires {metavar}")
}

fn driver_heap_option(word: &str) -> bool {
    let name = word.split_once('=').map_or(word, |(name, _)| name);
    matches!(name, "-H" | "--minheap" | "--maxheap" | "--debug")
}

fn has_help(words: &[String]) -> bool {
    words
        .iter()
        .any(|word| matches!(word.as_str(), "-h" | "--help"))
}

fn first_operand(tree: &Command, words: &[String]) -> usize {
    let mut cursor = 0;
    while let Some(word) = words.get(cursor) {
        let Some(arg) = find_option(tree, word) else {
            break;
        };
        if !arg.is_global_set() {
            break;
        }
        cursor += 1;
        if takes_separate_value(arg, word) && cursor < words.len() {
            cursor += 1;
        }
    }
    cursor
}

fn find_option<'a>(tree: &'a Command, word: &str) -> Option<&'a Arg> {
    if let Some(long) = word.strip_prefix("--") {
        let name = long.split_once('=').map_or(long, |(name, _)| name);
        tree.get_arguments().find(|arg| {
            arg.get_long() == Some(name)
                || arg
                    .get_all_aliases()
                    .is_some_and(|aliases| aliases.contains(&name))
        })
    } else {
        let short = word.strip_prefix('-')?.chars().next()?;
        tree.get_arguments()
            .find(|arg| arg.get_short() == Some(short))
    }
}

fn takes_separate_value(arg: &Arg, word: &str) -> bool {
    arg.get_action().takes_values()
        && !arg.is_require_equals_set()
        && !word.contains('=')
        && (word.starts_with("--") || word.len() == 2)
}

fn diagnostic(error: &clap::Error, command: &str, words: &[String]) -> String {
    let invalid = match error.get(ContextKind::InvalidArg) {
        Some(ContextValue::String(value)) => value
            .split_once(' ')
            .map_or(value.as_str(), |(name, _)| name),
        _ => "",
    };
    let bad_value = match error.get(ContextKind::InvalidValue) {
        Some(ContextValue::String(value)) => value,
        _ => invalid,
    };
    if command == "cache"
        && matches!(
            error.kind(),
            ErrorKind::InvalidSubcommand | ErrorKind::UnknownArgument
        )
        && let Some(word) = words
            .iter()
            .skip_while(|word| word.as_str() != "cache")
            .nth(1)
        && !word.starts_with('-')
        && word != "gc"
    {
        return format!(
            "unknown cache command: {word}{}",
            did_you_mean(word, std::iter::once("gc"))
        );
    }
    match error.kind() {
        ErrorKind::UnknownArgument if command == "context" => CONTEXT_USAGE.to_owned(),
        ErrorKind::UnknownArgument => {
            let option = words.iter().find(|word| {
                word.as_str() == invalid
                    || word
                        .split_once('=')
                        .is_some_and(|(name, _)| name == invalid)
            });
            format!(
                "unknown {command} option: {}",
                option.map_or(invalid, String::as_str)
            )
        }
        ErrorKind::InvalidValue if invalid == "--verbosity" => {
            "--verbosity must be one of: quiet, normal, verbose".to_owned()
        }
        ErrorKind::InvalidValue if invalid == "--proof-scope" => {
            format!("--proof-scope must be root or all, got \"{bad_value}\"")
        }
        ErrorKind::InvalidValue if bad_value.is_empty() && invalid.starts_with("--") => {
            let tree = tree::tree();
            let help = tree.find_subcommand(command).unwrap_or(&tree);
            find_option(help, invalid)
                .or_else(|| find_option(&tree, invalid))
                .map_or_else(|| format!("{invalid} requires a value"), missing_operand)
        }
        ErrorKind::InvalidValue if invalid == "--force" => {
            "--force must be one of: theory, project, full".to_owned()
        }
        _ => error
            .to_string()
            .trim()
            .trim_start_matches("error: ")
            .to_owned(),
    }
}

fn validate(invocation: &Invocation) -> Result<()> {
    let args = &invocation.options;
    let command = invocation.command.as_str();
    if args.get_flag("json") && !matches!(command, "build" | "buildhol") {
        bail!("--json does not support {command} yet");
    }
    if args.get_one::<String>("holdir").is_some() && !matches!(command, "gc" | "cache" | "import") {
        bail!("--holdir is no longer supported; declare dependencies.hol");
    }
    for option in [
        "max-heap",
        "prefetch-concurrency",
        "machine-max-mem",
        "child-charge",
    ] {
        if let Some(value) = args.get_one::<String>(option) {
            positive(&format!("--{option}"), value)?;
        }
    }
    if args.get_flag("offline") || std::env::var("HOLBUILD_OFFLINE").is_ok_and(|value| value == "1")
    {
        if args.get_one::<String>("remote-cache").is_some() {
            bail!("--offline conflicts with explicit --remote-cache");
        }
        if args
            .try_get_one::<String>("remote-exec")
            .is_ok_and(|value| value.is_some())
        {
            bail!("--offline conflicts with explicit --remote-exec");
        }
    }
    if matches!(command, "run" | "repl") && invocation.value("from").is_some_and(String::is_empty) {
        bail!("--from requires THEORY");
    }
    if matches!(command, "check" | "heap" | "executable" | "export") {
        validate_remote_prebuild(invocation)?;
    }
    if command == "check" {
        validate_check_mode(invocation)?;
    }
    if command == "build" {
        return validate_build(invocation);
    }
    warn_deprecated_flags(invocation)
}

fn validate_remote_prebuild(invocation: &Invocation) -> Result<()> {
    if invocation.flag("detach") || invocation.value("attach").is_some() {
        bail!(
            "{} does not support --detach or --attach",
            invocation.command
        );
    }
    if invocation.flag("remote-only") && invocation.value("remote-exec").is_none() {
        bail!("--remote-only needs --remote-exec URL");
    }
    Ok(())
}

fn validate_check_mode(invocation: &Invocation) -> Result<()> {
    let first_selector = invocation
        .options
        .index_of("operands")
        .unwrap_or(usize::MAX);
    let mut modes: Vec<_> = ["fingerprint", "with-fingerprints"]
        .into_iter()
        .filter_map(|flag| invocation.flag_index(flag).map(|index| (index, flag)))
        .collect();
    modes.sort_unstable();
    if let Some((_, (_, flag))) = modes
        .into_iter()
        .enumerate()
        .find(|&(position, (index, _))| position > 0 || index > first_selector)
    {
        bail!("unknown check option: --{flag}");
    }
    Ok(())
}

fn warn_deprecated_flags(invocation: &Invocation) -> Result<()> {
    let mode = if invocation.options.get_flag("json") {
        Mode::Json
    } else {
        Mode::Normal
    };
    let mut warnings = [
        (
            "new-ir",
            "is deprecated and has no effect; proof IR is the default",
        ),
        ("skip-goalfrag", "is deprecated; use --skip-proof-steps"),
        ("goalfrag-trace", "is deprecated; use --trace-steps"),
    ]
    .map(|(flag, message)| (invocation.flag_index(flag), flag, message));
    warnings.sort_unstable_by_key(|(index, ..)| *index);
    for (index, flag, message) in warnings {
        if index.is_some() {
            mode.message_stderr(&format!("holbuild: warning: --{flag} {message}\n"))?;
        }
    }
    Ok(())
}

fn validate_build(invocation: &Invocation) -> Result<()> {
    let args = &invocation.options;
    if args.get_flag("goalfrag") {
        bail!("--goalfrag has been removed; proof steps are enabled by default");
    }
    if args.get_flag("goalfrag-plan") {
        bail!("--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM");
    }
    let trace = invocation.flag("trace-steps");
    if args.get_flag("json") && trace {
        bail!(
            "--json does not support --trace-steps until structured proof-step trace events exist"
        );
    }
    warn_deprecated_flags(invocation)?;
    validate_watch(args)?;
    validate_build_output(args, trace)?;
    if args.get_flag("probe") && args.get_flag("no-probe") {
        bail!("--probe and --no-probe exclude each other");
    }
    let remote = args.get_one::<String>("remote-exec").is_some();
    let attach = args.get_one::<String>("attach").is_some();
    let detach = args.get_flag("detach");
    if !remote {
        for option in ["priority", "speculative-loading"] {
            if args.get_one::<String>(option).is_some() {
                bail!("--{option} needs --remote-exec URL");
            }
        }
        if args.get_flag("remote-only") || detach || attach {
            bail!("--remote-only, --detach and --attach need --remote-exec URL");
        }
    } else if ["watch", "dry-run", "repl-on-failure"]
        .iter()
        .any(|option| args.get_flag(option))
    {
        bail!("--remote-exec does not support --watch, --dry-run or --repl-on-failure");
    }
    if args.get_flag("check-only") && (attach || detach) {
        bail!(
            "--check-only takes its verdicts from the batch it submits: remove --detach or --attach"
        );
    }
    if attach && detach {
        bail!("--detach and --attach exclude each other");
    }
    Ok(())
}

fn validate_build_output(args: &ArgMatches, trace: bool) -> Result<()> {
    let dry_run = args.get_flag("dry-run");
    let repl = args.get_flag("repl-on-failure");
    if args.get_flag("json") {
        if dry_run {
            bail!("--json does not support build --dry-run yet");
        }
        if repl {
            bail!("--json does not support --repl-on-failure");
        }
    }
    if dry_run && trace {
        bail!("--trace-steps requires build execution; remove --dry-run");
    }
    if dry_run && repl {
        bail!("--repl-on-failure requires build execution");
    }
    validate_check_only(args, repl)?;
    if repl && args.get_flag("skip-checkpoints") {
        bail!("--repl-on-failure requires checkpoints; remove --skip-checkpoints");
    }
    if repl && args.get_flag("no-checkpoint-saves") {
        bail!(
            "--repl-on-failure starts from the checkpoints a failure saves; remove --no-checkpoint-saves"
        );
    }
    Ok(())
}

fn validate_check_only(args: &ArgMatches, repl: bool) -> Result<()> {
    if args.get_flag("check-only") {
        if args.get_flag("emit-output-hashes") {
            bail!("--check-only writes no outputs to hash; remove --emit-output-hashes");
        }
        if args.get_flag("trknl") {
            bail!("--check-only writes no proof traces; remove --trknl");
        }
        if repl {
            bail!(
                "--check-only saves no checkpoints for a REPL to start from; remove --repl-on-failure"
            );
        }
    }
    Ok(())
}

fn validate_watch(args: &ArgMatches) -> Result<()> {
    if args.get_flag("watch") {
        if args.get_flag("json") {
            bail!("--json does not support build --watch yet");
        }
        for option in ["dry-run", "repl-on-failure"] {
            if args.get_flag(option) {
                bail!("--watch does not support --{option}");
            }
        }
    }
    Ok(())
}

impl Invocation {
    /// Whether the command was given FLAG; false for a command without it.
    pub(crate) fn flag(&self, flag: &str) -> bool {
        match flag {
            "trace-steps" => self.given_flag(flag) || self.given_flag("goalfrag-trace"),
            "skip-proof-steps" => self.skip_proof_steps_index().is_some(),
            "new-ir" => self
                .flag_index(flag)
                .is_some_and(|index| Some(index) > self.skip_proof_steps_index()),
            _ => self.given_flag(flag),
        }
    }

    fn skip_proof_steps_index(&self) -> Option<usize> {
        self.flag_index("skip-proof-steps")
            .max(self.flag_index("skip-goalfrag"))
    }

    fn flag_index(&self, flag: &str) -> Option<usize> {
        self.given_flag(flag)
            .then(|| self.options.index_of(flag))
            .flatten()
    }

    fn given_flag(&self, flag: &str) -> bool {
        self.options.try_get_one::<bool>(flag).ok().flatten() == Some(&true)
    }

    /// FLAG's value; none for a command without it.
    pub(crate) fn value(&self, flag: &str) -> Option<&String> {
        self.options.try_get_one::<String>(flag).ok().flatten()
    }

    pub(crate) fn kernel(&self) -> Kernel {
        if self.flag("trknl") {
            Kernel::Tracing
        } else {
            Kernel::Standard
        }
    }

    pub(crate) fn cache_root(&self) -> Result<PathBuf> {
        match self.options.get_one::<String>("cache-dir") {
            Some(path) => Ok(std::path::absolute(path)?),
            None => crate::toolchain::cache_root(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::parse;

    fn error(args: &[&str]) -> String {
        match parse(
            &args
                .iter()
                .map(|word| (*word).to_owned())
                .collect::<Vec<_>>(),
        ) {
            Ok(_) => panic!("accepted {args:?}"),
            Err(error) => error.to_string(),
        }
    }

    #[test]
    fn former_driver_heap_options_are_unknown() {
        for (args, command, option) in [
            (&["-H", "64", "--version"][..], "build", "-H"),
            (&["--minheap=256", "build"][..], "build", "--minheap=256"),
            (&["--maxheap", "4096", "build"][..], "build", "--maxheap"),
            (&["--debug", "heapsize"][..], "build", "--debug"),
            (&["repl", "-H", "64"][..], "repl", "-H"),
        ] {
            assert_eq!(error(args), format!("unknown {command} option: {option}"));
        }
    }

    #[test]
    fn a_target_may_have_the_same_name_as_a_command() {
        let invocation =
            parse(&["-j2", "build", "check", "--source-dir", "src"].map(str::to_owned))
                .unwrap()
                .unwrap();
        assert_eq!(invocation.command, "build");
        assert_eq!(invocation.targets, ["check"]);
        assert_eq!(invocation.jobs.unwrap().get(), 2);
    }
}
