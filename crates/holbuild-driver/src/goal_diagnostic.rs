use std::fmt::Write as _;
use std::ops::Range;

use crate::delimiters::comment_end;
use crate::diagnostics::locate;

const START: &str = "holbuild failed tactic top input goal:";
const END: &str = "holbuild end failed tactic top input goal";
const COUNT: &str = "holbuild failed tactic input goal count: ";

struct Goal<'a> {
    remaining: Option<usize>,
    text: &'a str,
    truncated: bool,
}

impl<'a> Goal<'a> {
    fn read(log: &'a str) -> Option<Self> {
        let (_, after) = log.split_once(START)?;
        let after = after.strip_prefix('\n').unwrap_or(after);
        let (text, truncated) = after
            .split_once(END)
            .map_or((after, true), |(text, _)| (text, text.is_empty()));
        let remaining = log
            .lines()
            .find_map(|line| line.strip_prefix(COUNT)?.parse().ok());
        Some(Self {
            remaining,
            text,
            truncated,
        })
    }

    fn write(&self, output: &mut String, limit: usize) {
        writeln!(output, "failed tactic top input goal:").ok();
        if let Some(count) = self.remaining {
            writeln!(output, "failed tactic input goals: {count}").ok();
            if count > 1 {
                writeln!(
                    output,
                    "all failed tactic input goals are in the instrumented log"
                )
                .ok();
            }
        }
        let max = if limit == 0 {
            self.text.len()
        } else {
            self.text.len().min(limit)
        };
        let preview = &self.text[..self.text.floor_char_boundary(max)];
        if self.truncated || max < self.text.len() {
            write!(
                output,
                "top goal truncated; showing first {} bytes",
                preview.len()
            )
            .ok();
            if preview.is_empty() {
                output.push('\n');
            } else {
                output.push_str("; full top goal is in the instrumented log referenced below\n");
            }
        }
        output.push_str(preview);
        if !preview.ends_with('\n') {
            output.push('\n');
        }
    }
}

pub(crate) fn validate_limits() -> anyhow::Result<()> {
    for name in ["HOLBUILD_FAILED_GOALS_LIMIT", "HOLBUILD_GOAL_STATE_LIMIT"] {
        read_limit(name)?;
    }
    Ok(())
}

pub(crate) fn append_goal(output: &mut String, log: &str) {
    if let Some(goal) = Goal::read(log) {
        goal.write(
            output,
            read_limit("HOLBUILD_GOAL_STATE_LIMIT").unwrap_or(4096),
        );
    }
}

fn read_limit(name: &str) -> anyhow::Result<usize> {
    let Some(value) = std::env::var_os(name) else {
        return Ok(4096);
    };
    let value = value.to_string_lossy();
    if value == "unlimited" {
        return Ok(0);
    }
    if !value.is_empty()
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && let Ok(limit) = value.parse()
    {
        return Ok(limit);
    }
    anyhow::bail!("{name}={value}: expected a nonnegative integer byte limit or unlimited");
}

pub(crate) fn append_branch_note(
    output: &mut String,
    source: &str,
    span: Range<usize>,
    limit: usize,
) {
    if let Some(op) = continuation(source, span.end, limit) {
        let (line, col) = locate(source, span.end);
        writeln!(output,
            "note: this 'by'/'suffices_by'/'>-' branch body ended at {line}:{col} with unsolved goal(s); \
             the '{op} ...' tactics after it are outside this branch and did not run. \
             Wrap a multi-step branch proof in parentheses: P by (tac1 >> tac2) or >- (tac1 >> tac2)."
        ).ok();
    } else {
        let (first, col) = locate(source, span.start);
        let (last, end) = locate(source, span.end);
        writeln!(
            output,
            "note: branch body at {first}:{col}-{last}:{end} left unsolved goal(s); \
             if preceding steps were meant to stay inside one branch, \
             check grouping: '>>' and '>-' associate left as (tac1 >> tac2) >- tac3."
        )
        .ok();
    }
}

fn continuation(source: &str, mut from: usize, limit: usize) -> Option<&'static str> {
    let source = source.as_bytes().get(..limit)?;
    let mut tail = source.get(from..)?;
    loop {
        if tail.starts_with(b"(*") {
            from = comment_end(source, from + 2);
        } else if tail.first().is_some_and(|byte| space(*byte)) {
            from += 1;
        } else {
            break;
        }
        tail = &source[from..];
    }
    let syms = [">>>", ">>", "\\\\", ">-", ">|"];
    let names = ["THEN_LT", "THEN1", "THENL", "THEN"];
    syms.into_iter()
        .find(|symbol| {
            tail.strip_prefix(symbol.as_bytes())
                .is_some_and(symbol_boundary)
        })
        .or_else(|| {
            names.into_iter().find(|name| {
                tail.strip_prefix(name.as_bytes())
                    .is_some_and(|rest| rest.first().is_none_or(|&byte| !word(byte)))
            })
        })
}

fn space(byte: u8) -> bool {
    byte.is_ascii_whitespace() || byte == 11
}

fn word(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'\'')
}

fn symbol_boundary(rest: &[u8]) -> bool {
    rest.first()
        .is_none_or(|&byte| space(byte) || word(byte) || b"()[]{},;\"`".contains(&byte))
        || ["‘", "’", "“", "”"]
            .iter()
            .any(|quote| rest.starts_with(quote.as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::{COUNT, END, Goal, START, append_branch_note};

    #[test]
    fn large_goal_preview_is_bounded_without_truncating_the_marker_reader() {
        let body = "p".repeat(70_000);
        let open = format!("{COUNT}1\n{START}\n{body}\n");
        let truncated = Goal::read(&open).unwrap();
        let mut summary = String::new();
        truncated.write(&mut summary, 4096);
        assert!(summary.contains("failed tactic input goals: 1"));
        assert!(
            summary.contains("showing first 4096 bytes; full top goal is in the instrumented log")
        );
        let closed = format!("{open}{END}\n");
        let goal = Goal::read(&closed).unwrap();
        assert_eq!(goal.text.len(), 70_001);
        assert!(!goal.truncated);
        for limit in [100_000, 0] {
            let mut summary = String::new();
            goal.write(&mut summary, limit);
            assert!(!summary.contains("top goal truncated"));
        }
    }

    #[test]
    fn scans_for_markers_after_arbitrary_child_output() {
        let chatter = "metis: r[+0+12]+0+0+0+0+1+2+3+4+5#\n".repeat(3000);
        let log = format!("{chatter}{COUNT}2\n{START}\n    late goal\n{END}\n");
        let goal = Goal::read(&log).unwrap();
        assert_eq!(goal.remaining, Some(2));
        assert_eq!(goal.text, "    late goal\n");
        assert!(!goal.truncated);
    }

    #[test]
    fn identifies_only_complete_continuation_tokens_within_the_tactic() {
        let cases = [
            ("ALL_TAC THEN", None, Some("THEN")),
            ("ALL_TAC THEN_FOO", None, None),
            (
                "ALL_TAC (* outer (* nested *) comment *) >>",
                None,
                Some(">>"),
            ),
            ("ALL_TAC >>~", None, None),
            ("ALL_TAC >>‘T’", None, Some(">>")),
            ("ALL_TAC >>“T”", None, Some(">>")),
            ("ALL_TAC >> ACCEPT_TAC TRUTH", Some(7), None),
        ];
        for (text, limit, continuation) in cases {
            let mut note = String::new();
            append_branch_note(&mut note, text, 0..7, limit.unwrap_or(text.len()));
            if let Some(op) = continuation {
                assert!(
                    note.contains(&format!(
                        "the '{op} ...' tactics after it are outside this branch"
                    )),
                    "{note}"
                );
            } else {
                assert!(note.contains("branch body at 1:1-1:8"), "{note}");
                assert!(
                    !note.contains("tactics after it are outside this branch"),
                    "{note}"
                );
            }
        }
    }
}
