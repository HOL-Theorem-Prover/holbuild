use anyhow::{Result, bail};

use crate::cli::Invocation;

pub(crate) fn import(invocation: &Invocation) -> Result<()> {
    if invocation.targets.len() != 1 {
        bail!("usage: holbuild import FILE");
    }
    bail!("holbuild import: not supported by this build yet")
}

pub(crate) fn export(invocation: &Invocation) -> Result<()> {
    let args = &invocation.options;
    let sources_only = args.get_flag("sources-only");
    let build = args.get_flag("build");
    if sources_only && args.get_flag("closure") {
        bail!("export --closure and --sources-only are exclusive");
    }
    if sources_only && build {
        bail!("export --sources-only does not build; drop --build");
    }
    if sources_only && !invocation.targets.is_empty() {
        bail!("export --sources-only takes no targets");
    }
    if args.get_one::<String>("output").is_none() {
        bail!(
            "usage: holbuild export [--build] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]"
        );
    }
    if args.get_one::<String>("remote-exec").is_some() && !build {
        bail!("export --remote-exec requires --build");
    }
    bail!("holbuild export: not supported by this build yet")
}
