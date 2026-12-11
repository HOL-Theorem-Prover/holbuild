use std::fmt::{self, Write as _};
use std::ops::Range;
use std::path::Path;

use crate::delimiters::{Position, append_note};
use crate::proof_analysis::{ProofAnalysis, ProofPosition};
use crate::sources::Source;

const FAILED: &str = "hol run failed while building theory script";

#[derive(Debug)]
pub(crate) struct Failure {
    pub(crate) detail: String,
}

pub(crate) struct FailureReport<'a> {
    pub(crate) source: &'a Source,
    pub(crate) source_text: &'a str,
    pub(crate) path: &'a Path,
    pub(crate) log: &'a str,
    pub(crate) timeout: Option<&'a str>,
    pub(crate) scan: Option<&'a ProofAnalysis>,
    pub(crate) code: i32,
}

impl FailureReport<'_> {
    pub(crate) fn render(&self) -> Failure {
        let lines: Vec<_> = self.log.lines().collect();
        let static_error = static_error(&self.source.path, self.source_text, &lines);
        let is_static = static_error.is_some();
        let mut detail = if let Some(timeout) = self.timeout {
            timeout_heading(timeout, &self.source.logical)
        } else {
            static_error.unwrap_or_default()
        };
        if let Some(fragment) = self.scan.and_then(|scan| Fragment::find(scan, &lines)) {
            fragment.write(&mut detail, &self.source.path, self.source_text);
        }
        if let Some(scan) = self.scan {
            append_termination(
                &mut detail,
                &self.source.path,
                self.source_text,
                scan,
                &lines,
            );
        }
        if let Some(position) = marker(&lines, "holbuild plan position: ") {
            writeln!(detail, "plan position: {position}").ok();
        }
        append_goals(&mut detail, &lines);
        let has_child_failure = !is_static && append_child_failure(&mut detail, &lines);
        if self.timeout.is_none() && !has_child_failure {
            writeln!(detail, "{FAILED}").ok();
            if self.log.is_empty() {
                writeln!(
                    detail,
                    "HOL exited without output (exit status {})",
                    self.code
                )
                .ok();
            }
        }
        if self.log.len() > 65536 {
            writeln!(
                detail,
                "instrumented log warning: log is {} bytes (>64 KiB); do not read the whole log. \
                 Use the summary above; only read targeted ranges if explicitly needed.",
                self.log.len(),
            )
            .ok();
        }
        writeln!(detail, "instrumented log: {}", self.path.display()).ok();
        Failure { detail }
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

pub(crate) fn annotate_analysed_error(path: &Path, source: &str, text: &mut String) {
    let source_prefix = format!("source: {}:", path.display());
    let lines: Vec<_> = text.lines().collect();
    if let Some((source_position, message)) = lines.windows(2).find_map(|pair| {
        let [header, location] = pair else {
            return None;
        };
        let message = header.strip_prefix("HOL source parse error: ")?;
        if !location.starts_with(&source_prefix) {
            return None;
        }
        let position = Position::parse(location.strip_prefix("source: ")?)?;
        Some((position, message))
    }) {
        let mut note = String::new();
        append_note(&mut note, path, source, message, &source_position);
        if !note.is_empty() {
            if !text.ends_with('\n') {
                text.push('\n');
            }
            text.push_str(note.trim_start_matches('\n'));
        }
    }
}

fn child_parse_error<'a>(path: &Path, line: &'a str) -> Option<(Position<'a>, &'a str)> {
    let (location, message) = line.split_once(": parse error: ")?;
    let position = Position::parse(location)?;
    (Path::new(position.path).file_name() == path.file_name()).then_some((position, message))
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
    if let Some((position, message)) = child_parse_error(path, lines[index]) {
        append_note(&mut text, path, source, message, &position);
    }
    let (file, number) = error_location(lines[index])?;
    if Path::new(file).file_name() == path.file_name()
        && (1..=source.lines().count()).contains(&number)
    {
        writeln!(text, "source: {}:{number}", path.display()).ok();
        excerpt(&mut text, source, number, number, None);
    }
    Some(text)
}

struct Fragment<'a> {
    unit: &'static str,
    name: &'a str,
    label: &'a str,
    declaration: usize,
    tactic: Range<usize>,
    span: Range<usize>,
}

impl<'a> Fragment<'a> {
    fn find(analysis: &'a ProofAnalysis, lines: &[&'a str]) -> Option<Self> {
        let name = marker(lines, "holbuild failed theorem: ")?;
        let label = marker(lines, "holbuild goal state at failed fragment: ")?;
        let start = marker(lines, "holbuild failed declaration start: ")
            .and_then(|offset| offset.parse::<usize>().ok());
        let matches = |offset: usize, local: bool| start.map_or(!local, |start| start == offset);
        let theorem = analysis
            .proofs
            .iter()
            .map(|step| &step.declaration)
            .find(|proof| {
                proof.position.name == name && matches(proof.position.start, proof.position.local)
            });
        let (unit, declaration, tactic) = if let Some(theorem) = theorem {
            let unit = if theorem.kind == "resume" {
                "resume"
            } else {
                "theorem"
            };
            (
                unit,
                theorem.position.start,
                theorem.position.tactic.clone(),
            )
        } else {
            let termination = analysis
                .terminations
                .iter()
                .map(|step| &step.declaration)
                .find(|definition| {
                    definition.position.name == name
                        && matches(definition.position.start, definition.position.local)
                })?;
            (
                "termination",
                termination.position.start,
                termination.position.tactic.clone(),
            )
        };
        let maximum = tactic.end - tactic.start;
        let span = fragment_span(lines, maximum);
        Some(Self {
            unit,
            name,
            label,
            declaration,
            tactic,
            span,
        })
    }

    fn write(&self, output: &mut String, path: &Path, text: &str) {
        let (header, _) = locate(text, self.declaration);
        let (proof, _) = locate(text, self.tactic.start);
        let first = self.tactic.start + self.span.start;
        let end = self.tactic.start + self.span.end;
        writeln!(output, "{}: {} (line {header})", self.unit, self.name).ok();
        writeln!(output, "proof: line {proof}\nfragment: {}", self.label).ok();
        write_span(output, path, text, first..end);
    }
}

fn write_span(output: &mut String, path: &Path, text: &str, span: Range<usize>) {
    let first = span.start;
    let last = span.end.saturating_sub(1).max(first);
    let (line, col) = locate(text, first);
    let (end_line, end_col) = locate(text, last);
    let range = if line == end_line {
        format!("{line}:{col}-{}", end_col + 1)
    } else {
        format!("{line}:{col}-{end_line}:{}", end_col + 1)
    };
    writeln!(output, "source: {}:{range}", path.display()).ok();
    excerpt(
        output,
        text,
        line,
        end_line,
        (line == end_line).then_some((col, last - first + 1)),
    );
}

fn fragment_span(lines: &[&str], max: usize) -> Range<usize> {
    if let Some((start, end)) =
        marker(lines, "holbuild failed fragment span: ").and_then(|span| span.split_once(' '))
        && let (Ok(start), Ok(end)) = (start.parse::<usize>(), end.parse::<usize>())
    {
        return start.min(max)..end.min(max);
    }
    let end = marker(lines, "holbuild failed fragment end: ")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or_default();
    let start = end.saturating_sub(1).min(max);
    start..start + 1
}

fn locate(text: &str, offset: usize) -> (usize, usize) {
    let before = &text.as_bytes()[..offset.min(text.len())];
    let line = before.split(|&byte| byte == b'\n').count();
    let column = before
        .rsplit(|&byte| byte == b'\n')
        .next()
        .map_or(1, |line| line.len() + 1);
    (line, column)
}

fn excerpt(
    output: &mut String,
    source: &str,
    first: usize,
    last: usize,
    caret: Option<(usize, usize)>,
) {
    let lines: Vec<_> = source.split('\n').collect();
    let start = first.saturating_sub(2).max(1);
    let stop = (last + 2).min(lines.len());
    let width = stop.to_string().len();
    for line in start..=stop {
        let bullet = if (first..=last).contains(&line) {
            '>'
        } else {
            ' '
        };
        writeln!(output, "{bullet} {line:>width$} | {}", lines[line - 1]).ok();
        if line == first
            && let Some((column, carets)) = caret
        {
            writeln!(
                output,
                "  {} | {}{}",
                " ".repeat(width),
                " ".repeat(column - 1),
                "^".repeat(carets)
            )
            .ok();
        }
    }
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

fn append_termination(
    output: &mut String,
    path: &Path,
    text: &str,
    scan: &ProofAnalysis,
    lines: &[&str],
) {
    let active = lines
        .rsplit(|line| line.starts_with("holbuild termination definition "))
        .next()
        .unwrap_or_default();
    let Some((index, definition)) = active.iter().enumerate().rev().find_map(|(index, line)| {
        let goal = line.strip_prefix("holbuild termination condition goal for ")?;
        let (name, start) = goal.strip_suffix(':')?.rsplit_once(" at ")?;
        let start = start.parse::<usize>().ok()?;
        let definition = scan
            .terminations
            .iter()
            .map(|step| &step.declaration.position)
            .find(|candidate| candidate.name == name && candidate.start == start)?;
        Some((index, definition))
    }) else {
        return;
    };
    write_termination_heading(output, path, text, definition);
    writeln!(output, "termination condition goal:").ok();
    for line in active[index + 1..]
        .iter()
        .take_while(|line| !line.starts_with("holbuild "))
    {
        writeln!(output, "{line}").ok();
    }
}

fn write_termination_heading(
    output: &mut String,
    path: &Path,
    text: &str,
    definition: &ProofPosition,
) {
    let (declaration, _) = locate(text, definition.start);
    let (tactic, _) = locate(text, definition.tactic.start);
    writeln!(
        output,
        "termination: {} (line {declaration})\nproof: line {tactic}",
        definition.name
    )
    .ok();
    write_span(output, path, text, definition.tactic.clone());
}

fn append_child_failure(output: &mut String, lines: &[&str]) -> bool {
    let terminal = lines.iter().enumerate().rev().find_map(|(index, line)| {
        line.strip_prefix("holbuild failure-ready: ")
            .or_else(|| line.starts_with("Uncaught exception").then_some(*line))
            .map(|line| (index, line))
    });
    if let Some((index, line)) = terminal {
        writeln!(output, "child failure:\n{line}").ok();
        let preceding: Vec<_> = lines[..index]
            .iter()
            .rev()
            .filter(|line| !line.starts_with("holbuild "))
            .take(10)
            .collect();
        if !preceding.is_empty() {
            writeln!(output, "preceding HOL output:").ok();
            for line in preceding.into_iter().rev() {
                writeln!(output, "{line}").ok();
            }
        }
        return true;
    }
    let Some(index) = lines.iter().rposition(|line| {
        line.starts_with("Couldn't load HOL base-state")
            || line.starts_with("HOL message:")
            || line.starts_with("error in ")
            || line.contains("Exception raised")
    }) else {
        return false;
    };
    writeln!(output, "child failure:").ok();
    for line in lines[index..]
        .iter()
        .take(12)
        .filter(|line| !line.starts_with("holbuild "))
    {
        writeln!(output, "{line}").ok();
    }
    true
}
