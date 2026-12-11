use std::path::Path;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::archive_export;
use crate::cache_gc::{self, Collection, DEFAULT_DAYS, ProjectWork};
use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::plan::{Plan, Sigobj};
use crate::project::Project;
use crate::theory_cache::TheoryCache;
use crate::{Resolved, build, default_jobs};

pub(crate) fn import(invocation: &Invocation) -> Result<()> {
    if invocation.targets.len() != 1 {
        bail!("usage: holbuild import FILE");
    }
    let root = invocation.cache_root()?;
    crate::archive::import(Path::new(&invocation.targets[0]), &root)?;
    let mode = crate::status::Mode::for_matches(&invocation.options);
    match Project::discover_optional(invocation.source_dir.clone()) {
        Ok(project) => cache_gc::automatic(&root, mode, project.as_ref().map(ProjectWork::import)),
        Err(error) => {
            let _ = mode.message_stderr(&format!(
                "holbuild: warning: automatic gc skipped: {error:#}\n"
            ));
        }
    }
    Ok(())
}

pub(crate) fn export(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    let args = &invocation.options;
    let sources_only = args.get_flag("sources-only");
    let build_first = args.get_flag("build");
    let closure = args.get_flag("closure");
    if sources_only && closure {
        bail!("export --closure and --sources-only are exclusive");
    }
    if sources_only && build_first {
        bail!("export --sources-only does not build; drop --build");
    }
    if sources_only && !invocation.targets.is_empty() {
        bail!("export --sources-only takes no targets");
    }
    let Some(path) = invocation.value("output").map(Path::new) else {
        bail!(
            "usage: holbuild export [--build] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]"
        );
    };
    if args.get_one::<String>("remote-exec").is_some() && !build_first {
        bail!("export --remote-exec requires --build");
    }
    if build_first {
        build(invocation, summary)?;
    }
    let project = Project::discover(invocation.source_dir.clone())?;
    let root = invocation.cache_root()?;
    let Resolved {
        graph,
        toolchain,
        jobs,
        remote,
    } = Resolved::new(invocation, &project, &root)?;
    let export = archive_export::Export {
        path,
        sidecar: invocation.value("metadata-out").map(Path::new),
        project: &project,
        hol: graph.hol()?,
        toolchain_key: &toolchain.action_key,
        targets: &[],
        closure,
        sources_only,
    };
    let cache = TheoryCache::new(&root, remote.as_ref());
    if sources_only {
        return export.write(&cache, &[]);
    }
    let sources = graph.sources(&toolchain)?;
    let indices = graph.targets(&sources, &invocation.targets, None)?;
    let targets: Vec<_> = indices
        .iter()
        .map(|&index| &sources[index])
        .filter(|source| closure || source.package.is_project_root)
        .map(|source| source.logical.clone())
        .collect();
    let analysis = Analysis::new(&toolchain, &root, jobs.unwrap_or_else(default_jobs));
    let plan = Plan::new(
        &sources,
        &indices,
        &analysis,
        &Sigobj(&toolchain.holdir.join("sigobj")),
    )?;
    let keys = plan.input_keys(&toolchain.action_key);
    let actions = archive_export::selected_actions(
        plan.nodes
            .iter()
            .zip(&keys)
            .filter(|(node, _)| closure || node.source.package.is_project_root)
            .map(|(node, key)| (node.source, key.as_str())),
    );
    archive_export::Export {
        targets: &targets,
        ..export
    }
    .write(&cache, &actions)
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum GcScope {
    All,
    Project,
    Cache,
    Toolchains,
    Actions,
}

pub(crate) fn gc(invocation: &Invocation) -> Result<()> {
    let (scope, options) = if invocation.command == "cache" {
        let Some((_, child)) = invocation.options.subcommand() else {
            bail!("cache command requires subcommand: gc");
        };
        (GcScope::Actions, child)
    } else {
        (gc_scope(invocation)?, &invocation.options)
    };
    let days = options
        .get_one::<String>("retention-days")
        .map(|text| {
            text.parse::<u64>()
                .map_err(|_| anyhow::anyhow!("retention days must be non-negative"))
        })
        .transpose()?
        .unwrap_or(DEFAULT_DAYS);
    let cap = invocation
        .value("max-checkpoints-gb")
        .map(|text| {
            let gb = text
                .parse::<i64>()
                .map_err(|_| anyhow::anyhow!("--max-checkpoints-gb requires an integer"))?;
            u64::try_from(gb)
                .map_err(|_| anyhow::anyhow!("--max-checkpoints-gb must be non-negative"))
        })
        .transpose()?;
    let collection = Collection::new(days, invocation.flag("quiet"));
    let root = invocation.cache_root()?;
    if matches!(scope, GcScope::All | GcScope::Project) {
        collection.project(
            &Project::discover(invocation.source_dir.clone())?,
            &root,
            cap,
        )?;
    }
    if scope != GcScope::Project {
        collection.cache(&root, scope)?;
    }
    Ok(())
}

fn gc_scope(invocation: &Invocation) -> Result<GcScope> {
    let mut chosen = None;
    for (flag, scope) in [
        ("clean-only", GcScope::Project),
        ("cache-only", GcScope::Cache),
        ("toolchains-only", GcScope::Toolchains),
    ] {
        if invocation.flag(flag) {
            if let Some((previous, _)) = chosen {
                bail!("--{previous} and --{flag} are mutually exclusive");
            }
            chosen = Some((flag, scope));
        }
    }
    Ok(chosen.map_or(GcScope::All, |(_, scope)| scope))
}
