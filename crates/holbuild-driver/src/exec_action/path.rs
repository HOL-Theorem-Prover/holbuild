use std::path::{Component, Path};

use anyhow::Result;

use super::reject;

pub(super) fn qualified(name: &str) -> Result<(&str, &str)> {
    let (package, logical) = name
        .split_once(':')
        .ok_or_else(|| reject(format!("bad theory name: {name}")))?;
    for component in [package, logical] {
        safe_relative(component)?;
        check(
            !component.contains(['/', ':']),
            format!("bad theory name: {name}"),
        )?;
    }
    Ok((package, logical))
}

pub(super) fn object(path: &str) -> Result<()> {
    safe_relative(path)?;
    check(
        path.starts_with(".holbuild/obj/") || path.starts_with(".holbuild/packages/"),
        "an object is not a canonical path under .holbuild/obj or .holbuild/packages",
    )
}

pub(super) fn safe_relative(text: &str) -> Result<()> {
    let path = Path::new(text);
    let canonical: std::path::PathBuf = path.components().collect();
    check(
        !text.is_empty()
            && path
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
            && canonical.as_os_str() == path.as_os_str(),
        format!("path {text} leaves the action root"),
    )
}

pub(super) fn hex_digest(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn check(ok: bool, message: impl Into<String>) -> Result<()> {
    if ok { Ok(()) } else { Err(reject(message)) }
}
