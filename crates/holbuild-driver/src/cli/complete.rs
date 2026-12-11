use std::collections::BTreeSet;
use std::io::{self, Write};
use std::path::PathBuf;

use clap::{Arg, Command};

use super::{find_option, takes_separate_value};
use crate::project_inputs::ProjectInputs;

pub(super) fn print(tree: &Command, words: &[String]) -> io::Result<()> {
    let (current, finished) = words
        .split_last()
        .map_or(("", &[][..]), |(word, rest)| (word.as_str(), rest));
    let cursor = Cursor::scan(tree, finished);
    let matching: BTreeSet<_> = cursor
        .names(current)
        .into_iter()
        .filter(|name| name.starts_with(current))
        .collect();
    let mut output = io::stdout().lock();
    for candidate in matching.into_iter().take(200) {
        writeln!(output, "{candidate}")?;
    }
    Ok(())
}

struct Cursor<'a> {
    tree: &'a Command,
    command: Option<&'a Command>,
    pending: Option<&'a Arg>,
    source_dir: Option<PathBuf>,
}

impl<'a> Cursor<'a> {
    fn scan(tree: &'a Command, words: &[String]) -> Self {
        let mut cursor = Self {
            tree,
            command: None,
            pending: None,
            source_dir: None,
        };
        for word in words {
            if let Some(value) = cursor.pending.take() {
                if value.get_id() == "source-dir" {
                    cursor.source_dir = Some(PathBuf::from(word));
                }
            } else if word.starts_with('-') {
                cursor.option(word);
            } else if cursor.command.is_none() {
                cursor.command = tree
                    .find_subcommand(word)
                    .or_else(|| tree.find_subcommand("build"));
            }
        }
        cursor
    }

    fn option(&mut self, word: &str) {
        if let Some(arg) = find_option(self.command.unwrap_or(self.tree), word).or_else(|| {
            self.tree
                .find_subcommand("build")
                .and_then(|build| find_option(build, word))
        }) {
            if takes_separate_value(arg, word) {
                self.pending = Some(arg);
            } else if let Some(path) = word.strip_prefix("--source-dir=") {
                self.source_dir = Some(PathBuf::from(path));
            }
        }
    }

    fn names(&self, current: &str) -> Vec<String> {
        if let Some(arg) = self.pending {
            return self.values(arg);
        }
        if let Some((option, _)) = current.split_once('=') {
            let command = self
                .command
                .unwrap_or_else(|| self.tree.find_subcommand("build").expect("build command"));
            if let Some(arg) = find_option(command, option) {
                return self
                    .values(arg)
                    .into_iter()
                    .map(|name| format!("{option}={name}"))
                    .collect();
            }
        }
        if current.starts_with('-') {
            return self.flags();
        }
        self.operands()
    }

    fn flags(&self) -> Vec<String> {
        let command = self.command.unwrap_or(self.tree);
        let mut options = Vec::new();
        for arg in command.get_arguments().filter(|arg| !arg.is_hide_set()) {
            if let Some(long) = arg.get_long() {
                options.push(format!("--{long}"));
                if arg.get_id() == "force" {
                    options.extend(
                        arg.get_possible_values()
                            .iter()
                            .map(|value| format!("--force={}", value.get_name())),
                    );
                }
            }
            if let Some(short) = arg.get_short().filter(|short| *short != 'h') {
                options.push(format!("-{short}"));
            }
        }
        options
    }

    fn values(&self, arg: &Arg) -> Vec<String> {
        if arg.get_id() == "from" {
            return self.project_names("check");
        }
        arg.get_possible_values()
            .iter()
            .map(|value| value.get_name().to_owned())
            .collect()
    }

    fn operands(&self) -> Vec<String> {
        let mut names = self.project_names(self.command.map_or("build", Command::get_name));
        if self.command.is_none() {
            names.extend(
                self.tree
                    .get_subcommands()
                    .filter(|command| !command.is_hide_set())
                    .map(|command| command.get_name().to_owned()),
            );
        }
        names
    }

    fn project_names(&self, command: &str) -> Vec<String> {
        ProjectInputs::discover(self.source_dir.as_deref())
            .map_or_else(|_| Vec::new(), |inputs| inputs.names(command))
    }
}
