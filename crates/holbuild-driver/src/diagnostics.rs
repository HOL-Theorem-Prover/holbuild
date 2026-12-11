use std::fmt::{self, Write as _};
use std::path::Path;

use crate::sources::Source;

const FAILED: &str = "hol run failed while building theory script";

#[derive(Debug)]
pub(crate) struct Failure {
    pub(crate) detail: String,
}

impl Failure {
    pub(crate) fn from_log(
        source: &Source,
        source_text: &str,
        path: &Path,
        log: &str,
        timeout: Option<&str>,
        code: i32,
    ) -> Self {
        let lines: Vec<_> = log.lines().collect();
        let static_error = static_error(&source.path, source_text, &lines);
        let mut detail = if let Some(timeout) = timeout {
            timeout_heading(timeout, &source.logical)
        } else {
            static_error.unwrap_or_default()
        };
        if let Some(position) = marker(&lines, "holbuild plan position: ") {
            writeln!(detail, "plan position: {position}").ok();
        }
        append_goals(&mut detail, &lines);
        if timeout.is_none() {
            writeln!(detail, "{FAILED}").ok();
            if log.is_empty() {
                writeln!(detail, "HOL exited without output (exit status {code})").ok();
            }
        }
        if log.len() > 65536 {
            writeln!(
                detail,
                "instrumented log warning: log is {} bytes (>64 KiB); do not read the whole log. \
                 Use the summary above; only read targeted ranges if explicitly needed.",
                log.len(),
            )
            .ok();
        }
        writeln!(detail, "instrumented log: {}", path.display()).ok();
        Self { detail }
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, writer: &mut fmt::Formatter<'_>) -> fmt::Result {
        let heading = self.detail.lines().next().unwrap_or(FAILED);
        let additional = self
            .detail
            .lines()
            .find(|line| line.contains("error:"))
            .unwrap_or(heading);
        if additional == heading {
            write!(writer, "{heading} (full diagnostic above)")
        } else {
            write!(writer, "{heading}: {additional} (full diagnostic above)")
        }
    }
}

impl std::error::Error for Failure {}

fn timeout_heading(text: &str, theory: &str) -> String {
    let mut words = text.split_whitespace().collect::<Vec<_>>();
    match words.pop() {
        Some(seconds) => format!(
            "tactic timed out after {seconds}s while building {theory}: {}\n",
            words.join(" "),
        ),
        None => format!("tactic timed out while building {theory}\n"),
    }
}

fn static_error(path: &Path, source: &str, lines: &[&str]) -> Option<String> {
    let index = lines
        .iter()
        .position(|line| error_location(line).is_some())?;
    let block = lines[index..]
        .iter()
        .take_while(|line| !line.starts_with("Uncaught exception"));
    let mut text = "static error:\n".to_owned();
    for line in block {
        writeln!(text, "{line}").ok();
    }
    let (file, number) = error_location(lines[index])?;
    if Path::new(file).file_name() == path.file_name() {
        let lines: Vec<_> = source.split('\n').collect();
        if (1..=lines.len()).contains(&number) {
            writeln!(text, "source: {}:{number}", path.display()).ok();
            let start = number.saturating_sub(2).max(1);
            let stop = (number + 2).min(lines.len());
            let width = stop.to_string().len();
            for line in start..=stop {
                let bullet = if line == number { '>' } else { ' ' };
                writeln!(text, "{bullet} {line:>width$} | {}", lines[line - 1]).ok();
            }
        }
    }
    Some(text)
}

fn error_location(line: &str) -> Option<(&str, usize)> {
    let (location, _) = line
        .split_once(": error: ")
        .or_else(|| line.split_once(": parse error: "))?;
    let (path, line) = location.rsplit_once(':')?;
    let number = line.parse().ok()?;
    match path.rsplit_once(':') {
        Some((path, line)) if let Ok(line) = line.parse() => Some((path, line)),
        _ => Some((path, number)),
    }
}

fn marker<'a>(lines: &[&'a str], marker: &str) -> Option<&'a str> {
    lines.iter().find_map(|line| line.strip_prefix(marker))
}

fn append_goals(output: &mut String, lines: &[&str]) {
    const START: &str = "holbuild failed tactic top input goal:";
    let Some(index) = lines.iter().position(|line| line.starts_with(START)) else {
        return;
    };
    let goals = marker(lines, "holbuild failed tactic input goal count: ");
    writeln!(output, "failed tactic top input goal:").ok();
    if let Some(goals) = goals {
        writeln!(output, "failed tactic input goals: {goals}").ok();
        if goals.parse::<usize>().is_ok_and(|count| count > 1) {
            writeln!(
                output,
                "all failed tactic input goals are in the instrumented log"
            )
            .ok();
        }
    }
    for line in lines[index + 1..]
        .iter()
        .take_while(|line| !line.starts_with("holbuild "))
    {
        writeln!(output, "{line}").ok();
    }
}
