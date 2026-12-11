use std::borrow::Cow;
use std::fmt::{self, Write as _};
use std::ops::Range;
use std::path::{Path, PathBuf};

use crate::delimiters::{Position, append_note};
use crate::goal_diagnostic::{append_branch_note, append_goal};
use crate::proof_analysis::{ProofAnalysis, ProofPosition};
use crate::sources::Source;
use crate::statement_diagnostic;

const FAILED: &str = "hol run failed while building theory script";

#[derive(Debug)]
pub(crate) struct Failure {
    pub(crate) detail: String,
    pub(crate) retained_log: Option<PathBuf>,
    pub(crate) child_signal: bool,
}

pub(crate) struct FailureReport<'a> {
    pub(crate) source: &'a Source,
    pub(crate) source_text: &'a str,
    pub(crate) source_name: &'a str,
    pub(crate) path: &'a Path,
    pub(crate) retain_log: bool,
    pub(crate) log: &'a str,
    pub(crate) timeout: Option<&'a str>,
    pub(crate) scan: Option<&'a ProofAnalysis>,
    pub(crate) trace_steps: bool,
    pub(crate) code: i32,
}

impl FailureReport<'_> {
    pub(crate) fn render(&self, child_log: Option<&Path>) -> Failure {
        let lines: Vec<_> = self.log.lines().collect();
        let static_error = static_error(&self.source.path, self.source_text, &lines);
        let is_static = static_error.is_some();
        if let Some(path) = child_log
            && self.timeout.is_none()
            && !is_static
            && self
                .scan
                .is_none_or(|scan| scan.proofs.is_empty() && scan.terminations.is_empty())
        {
            return Failure {
                detail: format!(
                    "{FAILED}\n{}{}",
                    exit_detail(self.code, self.log),
                    log_tail(path)
                ),
                retained_log: Some(path.to_owned()),
                child_signal: self.code > 128,
            };
        }
        let failure = if let Some(timeout) = self.timeout {
            timeout_heading(timeout, &self.source.logical)
        } else {
            static_error.unwrap_or_default()
        };
        let mut detail = String::new();
        if self.trace_steps {
            append_trace(&mut detail, &lines);
        }
        detail.push_str(&failure);
        if let Some(fragment) = self
            .scan
            .and_then(|scan| Fragment::find(scan, &lines, self.source_text))
        {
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
        append_goal(&mut detail, self.log);
        if !is_static
            && self.code <= 128
            && let Some(scan) = self.scan
        {
            statement_diagnostic::append_location(
                &mut detail,
                &self.source.path,
                self.source_text,
                self.source_name,
                scan,
                &lines,
            );
        }
        let has_child_failure = !is_static && append_child_failure(&mut detail, &lines);
        if self.timeout.is_none() && !has_child_failure {
            writeln!(detail, "{FAILED}").ok();
        }
        let exit = exit_detail(self.code, self.log);
        detail.push_str(&exit);
        if self.retain_log {
            append_retained_log(&mut detail, self.path, self.log.len());
        }
        Failure {
            detail,
            retained_log: self.retain_log.then(|| self.path.to_owned()),
            child_signal: self.code > 128,
        }
    }
}

impl fmt::Display for Failure {
    fn fmt(&self, writer: &mut fmt::Formatter<'_>) -> fmt::Result {
        let heading = self.detail.lines().next().unwrap_or(FAILED);
        writer.write_str(heading)?;
        if !heading.starts_with("theorem: ")
            && let Some(theorem) = self
                .detail
                .lines()
                .find_map(|line| line.strip_prefix("theorem: "))
        {
            write!(writer, ": theorem {theorem}")?;
        }
        let additional = failure_excerpt(&self.detail);
        if additional != heading {
            write!(writer, ": {}", shorten_error(additional))?;
        }
        writer.write_str(" (full diagnostic above)")
    }
}

impl std::error::Error for Failure {}

pub(crate) fn failure_error(detail: &str) -> String {
    let detail = detail.strip_prefix("static error:\n").unwrap_or(detail);
    shorten_error(failure_excerpt(detail)).into_owned()
}

fn failure_excerpt(detail: &str) -> Cow<'_, str> {
    let excerpt = detail
        .lines()
        .skip_while(|line| *line != "child failure:")
        .skip(1)
        .take_while(|line| {
            !line.is_empty()
                && *line != "preceding HOL output:"
                && !line.starts_with("instrumented log")
        })
        .collect::<Vec<_>>()
        .join(" ");
    if excerpt.is_empty() {
        Cow::Borrowed(
            detail
                .lines()
                .find(|line| line.contains("error:"))
                .or_else(|| detail.lines().next())
                .unwrap_or(FAILED),
        )
    } else {
        Cow::Owned(excerpt)
    }
}

fn shorten_error(error: Cow<'_, str>) -> Cow<'_, str> {
    if error.len() > 300 {
        Cow::Owned(format!("{}...", &error[..error.floor_char_boundary(297)]))
    } else {
        error
    }
}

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
        .take_while(|line| {
            !line.starts_with("holbuild: pipeline: building plain:")
                && !line.starts_with("holbuild: exec-action failed:")
        })
        .position(|line| error_marker(line).is_some())?;
    let block = &lines[index..];
    let end = block
        .iter()
        .position(|line| line.starts_with("Uncaught exception"))
        .unwrap_or(block.len());
    let block = &block[..end];
    let mut text = "static error:\n".to_owned();
    for line in block {
        writeln!(text, "{line}").ok();
    }
    let max = source.lines().count();
    let location = error_location(lines[index])
        .filter(|(file, line)| {
            Path::new(file).file_name() == path.file_name() && (1..=max).contains(line)
        })
        .map(|(_, line)| line)
        .or_else(|| {
            block.iter().find_map(|line| {
                let (_, rest) = line.split_once("(*#loc ")?;
                let end = rest
                    .find(|character: char| !character.is_ascii_digit())
                    .unwrap_or(rest.len());
                rest[..end]
                    .parse::<usize>()
                    .ok()
                    .filter(|line| (1..=max).contains(line))
            })
        });
    if let Some(number) = location {
        writeln!(text, "source: {}:{number}", path.display()).ok();
        excerpt(&mut text, source, number, number, None);
    }
    if let Some((position, message)) = child_parse_error(path, lines[index]) {
        append_note(&mut text, path, source, message, &position);
    }
    Some(text)
}

struct Fragment<'a> {
    unit: &'static str,
    name: &'a str,
    label: &'a str,
    branch_close: bool,
    declaration: usize,
    tactic: Range<usize>,
    span: Range<usize>,
}

impl<'a> Fragment<'a> {
    fn find(analysis: &'a ProofAnalysis, lines: &[&'a str], source: &str) -> Option<Self> {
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
        let (unit, position, finish) = if let Some(theorem) = theorem {
            let unit = if theorem.kind == "resume" {
                "resume"
            } else {
                "theorem"
            };
            let position = &theorem.position;
            let finish = source.as_bytes().get(position.tactic.end..theorem.stop);
            (unit, position, finish)
        } else {
            let termination = analysis
                .terminations
                .iter()
                .map(|step| &step.declaration)
                .find(|definition| {
                    definition.position.name == name
                        && matches(definition.position.start, definition.position.local)
                })?;
            ("termination", &termination.position, None)
        };
        let finish = finish.filter(|_| label.ends_with(" finish"));
        let span = fragment_span(lines, position.tactic.len(), finish);
        Some(Self {
            unit,
            name,
            label,
            branch_close: label == "branch close"
                && marker(lines, "holbuild failed fragment span: ").is_some()
                && marker(lines, "holbuild plan position: ").is_some_and(|position| {
                    position
                        .split_ascii_whitespace()
                        .skip(1)
                        .take(3)
                        .eq(["end", ">-", "solved"])
                }),
            declaration: position.start,
            tactic: position.tactic.clone(),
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
        if self.branch_close {
            append_branch_note(output, text, first..end.max(first + 1), self.tactic.end);
        }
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

fn fragment_span(lines: &[&str], max: usize, finish: Option<&[u8]>) -> Range<usize> {
    if let Some((start, end)) =
        marker(lines, "holbuild failed fragment span: ").and_then(|span| span.split_once(' '))
        && let (Ok(start), Ok(end)) = (start.parse::<usize>(), end.parse::<usize>())
    {
        if start == end
            && let Some(suffix) = finish
        {
            let whitespace = suffix
                .iter()
                .take_while(|&&byte| matches!(byte, b' ' | b'\t'..=b'\r'))
                .count();
            let offset = max + whitespace;
            return offset..offset + 1;
        }
        return start.min(max)..end.min(max);
    }
    let end = marker(lines, "holbuild failed fragment end: ")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or_default();
    let start = end.saturating_sub(1).min(max);
    start..start + 1
}

pub(crate) fn locate(text: &str, offset: usize) -> (usize, usize) {
    let before = &text.as_bytes()[..offset.min(text.len())];
    let line = before.split(|&byte| byte == b'\n').count();
    let column = before
        .rsplit(|&byte| byte == b'\n')
        .next()
        .map_or(1, |line| line.len() + 1);
    (line, column)
}

pub(crate) fn excerpt(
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

fn error_marker(line: &str) -> Option<(&str, &str)> {
    line.split_once(": error: ")
        .or_else(|| line.split_once(": parse error: "))
}

fn error_location(line: &str) -> Option<(&str, usize)> {
    let (location, _) = error_marker(line)?;
    if let Some(position) = Position::parse(location) {
        return Some((position.path, position.line));
    }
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

pub(crate) fn summarize_trace(text: &str) -> String {
    let mut output = String::new();
    append_trace(&mut output, &text.lines().collect::<Vec<_>>());
    output
}

fn append_trace(output: &mut String, lines: &[&str]) {
    let events = || {
        lines
            .iter()
            .copied()
            .filter(|line| line.starts_with("holbuild proof-ir "))
    };
    let theorem = |line: &'_ str| {
        line.split_whitespace()
            .find_map(|field| field.strip_prefix("theorem="))
            .map(str::to_owned)
    };
    let failed = events()
        .rev()
        .find(|line| line.starts_with("holbuild proof-ir after ") && line.contains("status=failed"))
        .and_then(theorem);
    if events().next().is_some() {
        writeln!(output, "holbuild proof-ir trace:").ok();
        for line in events().filter(|line| {
            failed
                .as_ref()
                .is_none_or(|failed| theorem(line).as_ref() == Some(failed))
        }) {
            writeln!(output, "{line}").ok();
        }
    }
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

fn exit_detail(status: i32, log: &str) -> String {
    if status > 128 {
        let signal = status - 128;
        let name = match signal {
            2 => " (SIGINT)",
            6 => " (SIGABRT)",
            7 => " (SIGBUS)",
            9 => " (SIGKILL)",
            11 => " (SIGSEGV)",
            15 => " (SIGTERM)",
            _ => "",
        };
        format!("HOL was killed by signal {signal}{name}\n")
    } else if log.is_empty() {
        format!("HOL exited without output (exit status {status})\n")
    } else {
        String::new()
    }
}

fn append_retained_log(output: &mut String, path: &Path, size: usize) {
    if size > 65_536 {
        writeln!(output, "instrumented log warning: log is {size} bytes (>64 KiB); do not read the whole log.              Use the summary above; only read targeted ranges if explicitly needed.").ok();
    }
    writeln!(output, "instrumented log: {}", path.display()).ok();
}

pub(crate) fn log_tail(path: &Path) -> String {
    use std::io::{Read as _, Seek as _, SeekFrom};
    let contents = (|| {
        let mut file = std::fs::File::open(path)?;
        let bytes = file.metadata()?.len();
        file.seek(SeekFrom::Start(bytes.saturating_sub(65_536)))?;
        let mut tail = Vec::new();
        file.take(65_536).read_to_end(&mut tail)?;
        Ok::<_, std::io::Error>(tail)
    })();
    let Ok(tail) = contents else {
        return format!("child log was not created: {}", path.display());
    };
    let prefix = tail.strip_suffix(b"\n").unwrap_or(&tail);
    let start = prefix
        .iter()
        .enumerate()
        .rev()
        .filter(|(_, byte)| **byte == b'\n')
        .nth(79)
        .map_or(0, |(index, _)| index + 1);
    format!(
        "--- child log tail ---\n{}\n--- end child log tail ---\nchild log: {}",
        String::from_utf8_lossy(&tail[start..]),
        path.display()
    )
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::{append_retained_log, marker, static_error};

    #[test]
    fn displays_static_errors_raised_by_compiling_an_ir_fragment() {
        let output = static_error(
            Path::new("AScript.sml"),
            "tactic",
            &[
                "poly: : error: Value or constructor (missing) has not been declared",
                "Found near missing",
                "Uncaught exception while compiling tactic",
            ],
        )
        .unwrap();
        assert_eq!(
            output,
            "static error:\npoly: : error: Value or constructor (missing) has not been declared\nFound near missing\n"
        );
    }

    #[test]
    fn late_plan_position_and_large_log_reference() {
        let log = format!(
            "{}holbuild plan position: 3 tactic simp []\n",
            "metis: r[+0+12]+0+0+0+0+1+2+3+4+5#\n".repeat(3_000)
        );
        let lines: Vec<_> = log.lines().collect();
        assert_eq!(
            marker(&lines, "holbuild plan position: "),
            Some("3 tactic simp []")
        );
        let mut reference = String::new();
        append_retained_log(&mut reference, Path::new("instrumented.log"), log.len());
        assert!(reference.contains("instrumented log warning: log is "));
        assert!(reference.contains("do not read the whole log"));
        assert!(reference.contains("only read targeted ranges if explicitly needed"));
    }
}
