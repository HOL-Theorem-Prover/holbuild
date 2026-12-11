//! The `key=value` line files holbuild writes: lines joined by newlines with
//! a final newline, empty lines ignored when read.

pub(crate) fn render<S: AsRef<str>>(lines: &[S]) -> String {
    let mut text = lines
        .iter()
        .map(AsRef::as_ref)
        .collect::<Vec<&str>>()
        .join("\n");
    text.push('\n');
    text
}

pub(crate) fn values<'a>(text: &'a str, key: &'a str) -> impl Iterator<Item = &'a str> {
    text.split('\n')
        .filter_map(move |line| line.strip_prefix(key)?.strip_prefix('='))
}

pub(crate) fn find<'a>(text: &'a str, key: &'a str) -> Option<&'a str> {
    values(text, key).next()
}
