use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::fmt::Write as _;
use std::fs;
use std::path::{Component, Path};

use anyhow::{Context, Result, anyhow, bail};
use indexmap::IndexSet;

use super::Entry;
use crate::files::write_atomic;

pub(super) const HEADER: &str = "# holbuild-hol-source-manifest-v4\n";
pub(super) const SEQUENCE: &str = "tools/sequences/upto-hol";

pub(super) fn generate(entry: &Entry) -> Result<()> {
    let (members, loads) = discover(entry)?;
    let member_lines = members.iter().fold(String::new(), |mut lines, member| {
        lines.push_str(member);
        lines.push('\n');
        lines
    });
    write_atomic(&entry.dir.join("hol-source.members"), &member_lines)?;
    let mut manifest = manifest_text(members);
    for (name, prerequisites) in loads {
        let prerequisites = prerequisites
            .iter()
            .map(|name| quoted(name))
            .collect::<Vec<_>>()
            .join(", ");
        writeln!(
            manifest,
            "\n[actions.{}]\nloads = [{prerequisites}]",
            quoted(&name)
        )?;
    }
    write_atomic(&entry.dir.join("hol-source.manifest.toml"), &manifest)?;
    Ok(())
}

pub(crate) fn read_package_manifest(holdir: &Path) -> Result<(std::path::PathBuf, String)> {
    let path = holdir
        .parent()
        .unwrap_or(holdir)
        .join("hol-source.manifest.toml");
    match fs::read_to_string(&path) {
        Ok(text) => Ok((path, text)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            Ok(("builtin:HOLDIR".into(), manifest_text(IndexSet::new())))
        }
        Err(error) => Err(error.into()),
    }
}

fn manifest_text(members: IndexSet<String>) -> String {
    let entries = members
        .into_iter()
        .fold(String::new(), |mut entries, member| {
            writeln!(entries, "  {},", quoted(&member)).ok();
            entries
        });
    format!(
        "{HEADER}# Built-in manifest for the reserved HOL dependency.\n\
         # The shared toolchain builds the configured HOL sequence into sigobj;\n\
         # remaining default-build source directories are generated per toolchain.\n\n\
         [holbuild]\nschema = 2\nminimum_version = \"0.10.0\"\n\n\
         [project]\nname = \"hol\"\nversion = \"builtin-implicit-hol\"\n\n\
         [build]\nmembers = [\n{entries}]\nexclude_globs = [\n\
         \x20 \"*/selftest.sml\",\n\
         \x20 \"*/test.sml\",\n\
         \x20 \"*/tests/*\",\n\
         \x20 \"*/theory_tests/*\",\n\
         \x20 \"*/examples/*\",\n\
         \x20 \"*/Manual/*\",\n\
         \x20 \"src/emit/MLton/*\",\n\
         \x20 \"src/portableML/mlton/*\",\n\
         \x20 \"src/portableML/mosml/*\",\n\
         \x20 \"src/simp/src/mosml/*\",\n\
         \x20 \"src/tracing/no/*\",\n\
         \x20 \"src/num/reduce/conv-old/*\",\n]\n"
    )
}

fn quoted(value: &str) -> String {
    format!("\"{}\"", value.replace('\\', "\\\\").replace('"', "\\\""))
}

type CompilerLoads = Vec<(String, IndexSet<String>)>;

fn discover(entry: &Entry) -> Result<(IndexSet<String>, CompilerLoads)> {
    let hol = &entry.holdir;
    let has_sequence = hol.join(SEQUENCE).is_file();
    if !has_sequence {
        return Ok((IndexSet::new(), Vec::new()));
    }
    let built = sequence(hol, SEQUENCE)?;
    let mut roots = sequence(hol, "tools/build/build-sequence")?;
    roots.retain(|root| !built.contains(root));
    if hol.join("src/sort").is_dir() {
        roots.insert("src/sort".to_owned());
    }
    if roots.is_empty() {
        return Ok((roots, Vec::new()));
    }
    let mut args = ["--no-project", "--dirs", "--json"]
        .map(OsString::from)
        .to_vec();
    args.extend(roots.iter().map(OsString::from));
    let text = entry.run(&hol.join("bin/Holmake"), args, hol, Vec::new(), None)?;
    graph_manifest(hol, roots, &built, &text)
}

fn graph_manifest(
    hol: &Path,
    roots: IndexSet<String>,
    built: &IndexSet<String>,
    text: &str,
) -> Result<(IndexSet<String>, CompilerLoads)> {
    let physical = fs::canonicalize(hol)?;
    let records = HolmakeGraph::parse(text, hol, &physical)?;
    let mut members = roots.into_iter().rev().collect::<IndexSet<_>>();
    members.retain(|dir| !built.contains(dir));
    for target in &records.targets {
        let path = Path::new(target);
        if is_source(path) {
            let dir = path.parent().unwrap_or(Path::new("")).to_string_lossy();
            if !built.contains(dir.as_ref()) {
                members.insert(dir.into_owned());
            }
        }
    }
    let loads = records.compile_loads(hol, &members, built);
    Ok((members, loads))
}

fn sequence(hol: &Path, file: &str) -> Result<IndexSet<String>> {
    let mut dirs = IndexSet::new();
    read_sequence(hol, &hol.join(file), &mut BTreeSet::new(), &mut dirs)?;
    Ok(dirs)
}

fn read_sequence(
    hol: &Path,
    path: &Path,
    active: &mut BTreeSet<std::path::PathBuf>,
    dirs: &mut IndexSet<String>,
) -> Result<()> {
    if !active.insert(path.to_owned()) {
        bail!("recursive HOL build sequence include: {}", path.display());
    }
    let text = fs::read_to_string(path)
        .with_context(|| format!("could not read HOL build sequence file: {}", path.display()))?;
    for line in text.lines().map(str::trim) {
        if let Some(include) = line.strip_prefix("#include ") {
            let include = include.trim();
            let abs = normalize_include(hol, include)?;
            read_sequence(hol, &abs, active, dirs)?;
        } else if let Some(dir) = sequence_directory(line)?
            && hol.join(dir).is_dir()
        {
            dirs.insert(dir.to_owned());
        }
    }
    active.remove(path);
    Ok(())
}

fn normalize_include(hol: &Path, include: &str) -> Result<std::path::PathBuf> {
    let inside = Path::new("tools").join(include);
    let mut path = std::path::PathBuf::new();
    for component in inside.components() {
        match component {
            Component::Normal(name) => path.push(name),
            Component::CurDir => {}
            Component::ParentDir if path.pop() => {}
            _ => bail!("HOL build sequence include leaves the HOL tree: {include}"),
        }
    }
    Ok(hol.join(path))
}

fn sequence_directory(line: &str) -> Result<Option<&str>> {
    let body = line.split('#').next().unwrap_or_default().trim();
    if body.is_empty() {
        return Ok(None);
    }
    let (ml, rest) = annotation(body, '[', ']')?;
    let (kernel, path) = annotation(rest, '(', ')')?;
    let dir = path.trim_start_matches('!');
    if escapes(dir) {
        bail!("HOL build sequence directory leaves the HOL tree: {dir}");
    }
    Ok((matches!(ml, "" | "poly")
        && matches!(kernel, "" | "stdknl")
        && dir == path
        && dir != "**KERNEL**")
        .then_some(dir))
}

fn annotation(line: &str, left: char, right: char) -> Result<(&str, &str)> {
    match line.strip_prefix(left) {
        None => Ok(("", line)),
        Some(rest) => rest
            .split_once(right)
            .ok_or_else(|| anyhow!("malformed HOL build sequence annotation: {line}")),
    }
}

fn escapes(path: &str) -> bool {
    Path::new(path).is_absolute() || path.split('/').any(|part| part == "..")
}

fn is_source(path: &Path) -> bool {
    matches!(
        path.extension().and_then(std::ffi::OsStr::to_str),
        Some("sml" | "sig")
    ) && !path
        .components()
        .any(|part| matches!(part.as_os_str().to_str(), Some(".hol" | "sigobj")))
}

#[derive(Default)]
struct HolmakeGraph {
    targets: Vec<String>,
    nodes: Vec<HolmakeNode>,
}

#[derive(Default)]
struct HolmakeNode {
    id: Option<usize>,
    target: Option<String>,
    deps: Vec<usize>,
    toplevel: bool,
}

impl HolmakeGraph {
    // Older Holmake versions emit unescaped command text. Read the fields
    // the manifest needs, without attempting to decode commands as JSON.
    fn parse(text: &str, hol: &Path, physical: &Path) -> Result<Self> {
        let mut graph = Self::default();
        let mut node = HolmakeNode::default();
        for line in text.lines().map(str::trim) {
            if let Some(target) = line
                .strip_prefix("\"target\" : \"")
                .and_then(|line| line.split_once('"'))
            {
                node.target = relative_target(target.0, hol, physical)?;
                graph.targets.extend(node.target.clone());
            } else if let Some(value) = line.strip_prefix("\"node_id\" : ") {
                node.id = value.trim_end_matches(',').parse().ok();
            } else if let Some(value) = line.strip_prefix("\"dependencies\" : ") {
                node.deps = value
                    .split(|c: char| !c.is_ascii_digit())
                    .filter_map(|word| word.parse().ok())
                    .collect();
            } else if let Some(value) = line.strip_prefix("\"command\" : \"%%MOSCOWML_INDICATOR%% ")
            {
                let mut words = value.split_ascii_whitespace();
                node.toplevel =
                    words.clone().any(|word| word == "-c") && words.any(|word| word == "-toplevel");
            } else if matches!(line, "}" | "},") {
                if node.id.is_some() {
                    graph.nodes.push(std::mem::take(&mut node));
                } else {
                    node = HolmakeNode::default();
                }
            }
        }
        Ok(graph)
    }

    fn compile_loads(
        &self,
        hol: &Path,
        members: &IndexSet<String>,
        built: &IndexSet<String>,
    ) -> CompilerLoads {
        let objects: BTreeMap<_, _> = self
            .nodes
            .iter()
            .filter_map(|node| Some((node.id?, node.target.as_deref()?)))
            .collect();
        self.nodes
            .iter()
            .filter(|node| node.toplevel)
            .filter_map(|node| {
                let target = node.target.as_deref()?;
                if !source_object(hol, members, target) {
                    return None;
                }
                let loads: IndexSet<_> = node
                    .deps
                    .iter()
                    .filter_map(|id| objects.get(id).copied())
                    .filter(|target| {
                        source_object(hol, members, target)
                            || source_object(hol, built, target)
                            || Path::new(target).parent() == Some(Path::new("sigobj"))
                                && Path::new(target).extension().is_some_and(|ext| ext == "uo")
                    })
                    .filter_map(|path| Path::new(path).file_stem()?.to_str().map(str::to_owned))
                    .collect();
                let name = Path::new(target).file_stem()?.to_str()?.to_owned();
                (!loads.is_empty()).then_some((name, loads))
            })
            .collect()
    }
}

fn relative_target(target: &str, hol: &Path, physical: &Path) -> Result<Option<String>> {
    let path = Path::new(target);
    let Ok(relative) = path
        .strip_prefix(physical)
        .or_else(|_| path.strip_prefix(hol))
    else {
        return Ok(None);
    };
    let relative = relative.to_string_lossy();
    if escapes(&relative) {
        bail!("HOL target leaves the HOL tree: {target}");
    }
    Ok(Some(relative.into_owned()))
}

fn source_object(hol: &Path, dirs: &IndexSet<String>, relative: &str) -> bool {
    let path = Path::new(relative);
    let Some(stem) = path.file_stem().and_then(std::ffi::OsStr::to_str) else {
        return false;
    };
    let dir = path.parent().unwrap_or(Path::new(""));
    if path.extension().is_none_or(|ext| ext != "uo")
        || !dirs.contains(dir.to_string_lossy().as_ref())
    {
        return false;
    }
    hol.join(path.with_extension("sml")).is_file()
        || stem
            .strip_suffix("Theory")
            .is_some_and(|name| hol.join(dir).join(format!("{name}Script.sml")).is_file())
}

#[cfg(test)]
mod tests {
    use super::{graph_manifest, read_package_manifest};
    use indexmap::IndexSet;
    use std::fs;

    #[test]
    fn toplevel_compiler_edges_supply_loads_without_readding_toolchain_sources()
    -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let hol = dir.path();
        for path in [
            "src/interface.sml",
            "src/factory.sml",
            "src/FixtureSyntax.sml",
            "src/BuildOnly.sml",
            "src/simp/src/BoolconvContextScript.sml",
            "src/simp/src/Traverse.sml",
        ] {
            let path = hol.join(path);
            fs::create_dir_all(path.parent().unwrap())?;
            fs::write(path, "")?;
        }
        let root = hol.display();
        let graph = format!(
            r#"
[
{{
  "node_id" : 1,
  "target" : "{root}/src/interface.uo",
  "dependencies" : [],
  "command" : "%%MOSCOWML_INDICATOR%% -c -toplevel interface.sml"
}},
{{
  "node_id" : 2,
  "target" : "{root}/src/factory.uo",
  "dependencies" : [1],
  "command" : "%%MOSCOWML_INDICATOR%% -c -toplevel interface.ui factory.sml"
}},
{{
  "node_id" : 3,
  "target" : "{root}/src/FixtureSyntax.uo",
  "dependencies" : [2, 6],
  "command" : "%%MOSCOWML_INDICATOR%% -toplevel -c interface.ui factory.ui FixtureSyntax.sml"
}},
{{
  "node_id" : 4,
  "target" : "{root}/src/BuildOnly.uo",
  "dependencies" : [3],
  "command" : "echo "build-only dependency""
}},
{{
  "node_id" : 5,
  "target" : "{root}/src/simp/src/BoolconvContextScript.sml",
  "dependencies" : []
}},
{{
  "node_id" : 6,
  "target" : "{root}/src/simp/src/Traverse.uo",
  "dependencies" : [1],
  "command" : "%%MOSCOWML_INDICATOR%% -c -toplevel Traverse.sml"
}}
]"#
        );
        let roots = IndexSet::from(["src".to_owned()]);
        let built = IndexSet::from(["src/simp/src".to_owned()]);
        let (members, loads) = graph_manifest(hol, roots.clone(), &built, &graph)?;
        assert_eq!(members, roots);
        assert_eq!(
            loads,
            [
                (
                    "factory".to_owned(),
                    IndexSet::from(["interface".to_owned()])
                ),
                (
                    "FixtureSyntax".to_owned(),
                    IndexSet::from(["factory".to_owned(), "Traverse".to_owned()])
                ),
            ]
        );
        Ok(())
    }

    #[test]
    fn cold_context_has_an_empty_hol_manifest() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let (path, text) = read_package_manifest(&dir.path().join("hol"))?;
        assert_eq!(path.to_string_lossy(), "builtin:HOLDIR");
        assert!(text.contains(
            "members = [
]"
        ));
        Ok(())
    }
}
