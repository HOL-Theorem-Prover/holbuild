use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use crate::cancellation::Cancellation;
use crate::files::write_atomic;
use crate::kv;
use crate::machine_memory::MemoryEvents;
use crate::toolchain::Toolchain;
use crate::worker_phases::WorkerPhases;
use holbuild_core::sha256_hex;

const CACHE_VERSION: &str = "holbuild-dependencies-cache-v4";
const EXTRACTOR_VERSION: &str = "holbuild-hol-analyser-deps-v3";
const PROTOCOL_VERSION: &str = "1";
/// Starting an analyser costs about as much as analysing two or three files.
const MIN_FILES_PER_ANALYSER: usize = 8;
const KILL_RETRIES: u32 = 2;
const SIGKILL_STATUS: i32 = 137;
/// Response field and dependency-cache key of each kind of fact.
const FIELDS: [(&str, &str); 5] = [
    ("load", "load"),
    ("use", "use"),
    ("extra-dep", "extra_dep"),
    ("extra-output", "extra_output"),
    ("mention", "mention"),
];

/// What a source file loads, uses and mentions, sorted and unique.
#[derive(Default, Clone, Debug, PartialEq, Eq)]
pub(crate) struct Facts {
    pub(crate) loads: BTreeSet<String>,
    pub(crate) uses: BTreeSet<String>,
    pub(crate) extra_deps: BTreeSet<String>,
    pub(crate) extra_outputs: BTreeSet<String>,
    pub(crate) mentions: BTreeSet<String>,
}

impl Facts {
    fn sets(&self) -> [&BTreeSet<String>; 5] {
        [
            &self.loads,
            &self.uses,
            &self.extra_deps,
            &self.extra_outputs,
            &self.mentions,
        ]
    }

    fn sets_mut(&mut self) -> [&mut BTreeSet<String>; 5] {
        [
            &mut self.loads,
            &mut self.uses,
            &mut self.extra_deps,
            &mut self.extra_outputs,
            &mut self.mentions,
        ]
    }

    fn add_response_field(&mut self, field: &str, value: String) -> Option<()> {
        let index = FIELDS.iter().position(|(name, _)| *name == field)?;
        self.sets_mut()[index].insert(value);
        Some(())
    }
}

/// One file to analyse: its source, its hash and the project's cache copy.
pub(crate) struct Request {
    pub(crate) source: PathBuf,
    pub(crate) source_hash: String,
    pub(crate) cache: PathBuf,
}

/// Dependency facts from the project's cache, the shared cache or the analyser.
pub(crate) struct Analysis<'a> {
    toolchain: &'a Toolchain,
    worker_env: Option<&'a [(OsString, OsString)]>,
    worker_phases: Option<&'a WorkerPhases>,
    shared_dir: PathBuf,
    jobs: usize,
}

impl<'a> Analysis<'a> {
    pub(crate) fn new(toolchain: &'a Toolchain, cache_root: &Path, jobs: usize) -> Self {
        Self {
            toolchain,
            worker_env: None,
            worker_phases: None,
            shared_dir: cache_root.join("analysis"),
            jobs,
        }
    }

    pub(crate) fn on_worker(
        mut self,
        env: &'a [(OsString, OsString)],
        phases: &'a WorkerPhases,
    ) -> Self {
        self.worker_env = Some(env);
        self.worker_phases = Some(phases);
        self
    }

    /// The facts of each request, in order.
    pub(crate) fn deps(&self, requests: &[Request]) -> Result<Vec<Facts>> {
        let mut results: Vec<Option<Facts>> = requests
            .iter()
            .map(|request| self.cached(request))
            .collect();
        let missing: Vec<usize> = (0..requests.len())
            .filter(|&i| results[i].is_none())
            .collect();
        let analysed = self.analyse(&missing.iter().map(|&i| &requests[i]).collect::<Vec<_>>())?;
        for (index, deps) in missing.into_iter().zip(analysed) {
            let request = &requests[index];
            let text = self.cache_text(&request.source_hash, &deps);
            write_atomic(&request.cache, &text).ok();
            write_atomic(&self.shared_path(&request.source_hash), &text).ok();
            results[index] = Some(deps);
        }
        Ok(results.into_iter().flatten().collect())
    }

    fn cached(&self, request: &Request) -> Option<Facts> {
        if let Some(deps) = self.read_cache(&request.cache, &request.source_hash) {
            return Some(deps);
        }
        let shared = self.shared_path(&request.source_hash);
        let deps = self.read_cache(&shared, &request.source_hash)?;
        fs::File::options()
            .append(true)
            .open(&shared)
            .and_then(|file| file.set_modified(std::time::SystemTime::now()))
            .ok();
        write_atomic(
            &request.cache,
            &self.cache_text(&request.source_hash, &deps),
        )
        .ok();
        Some(deps)
    }

    fn shared_path(&self, source_hash: &str) -> PathBuf {
        let identity = &self.toolchain.analyser_identity;
        self.shared_dir.join(sha256_hex(format!(
            "{CACHE_VERSION}\n{EXTRACTOR_VERSION}\n{identity}\n{source_hash}"
        )))
    }

    fn cache_header(&self, source_hash: &str) -> [String; 4] {
        [
            CACHE_VERSION.to_owned(),
            format!("extractor={EXTRACTOR_VERSION}"),
            format!("analyser={}", self.toolchain.analyser_identity),
            format!("source_sha256={source_hash}"),
        ]
    }

    fn cache_text(&self, source_hash: &str, deps: &Facts) -> String {
        let mut lines = self.cache_header(source_hash).to_vec();
        for ((_, key), set) in FIELDS.iter().zip(deps.sets()) {
            lines.extend(set.iter().map(|value| format!("{key}={value}")));
        }
        kv::render(&lines)
    }

    fn read_cache(&self, path: &Path, source_hash: &str) -> Option<Facts> {
        let text = fs::read_to_string(path).ok()?;
        let lines: Vec<&str> = text.split('\n').filter(|line| !line.is_empty()).collect();
        if lines.get(..4)? != self.cache_header(source_hash) {
            return None;
        }
        let mut deps = Facts::default();
        for ((_, key), set) in FIELDS.iter().zip(deps.sets_mut()) {
            set.extend(kv::values(&text, key).map(str::to_owned));
        }
        Some(deps)
    }

    /// Runs up to `jobs` analysers, the files dealt round-robin.
    fn analyse(&self, requests: &[&Request]) -> Result<Vec<Facts>> {
        let processes = self
            .jobs
            .min(requests.len() / MIN_FILES_PER_ANALYSER)
            .max(1);
        if requests.is_empty() {
            return Ok(Vec::new());
        }
        let chunks: Vec<Vec<&Path>> = (0..processes)
            .map(|chunk| {
                requests
                    .iter()
                    .skip(chunk)
                    .step_by(processes)
                    .map(|request| request.source.as_path())
                    .collect()
            })
            .collect();
        let outcomes: Vec<Result<Vec<Facts>>> = thread::scope(|scope| {
            let running: Vec<_> = chunks
                .iter()
                .map(|files| scope.spawn(|| self.run(files)))
                .collect();
            running
                .into_iter()
                .map(|handle| {
                    handle
                        .join()
                        .unwrap_or_else(|_| Err(anyhow!("analyser thread panicked")))
                })
                .collect()
        });
        let mut per_chunk = outcomes
            .into_iter()
            .map(|outcome| outcome.map(Vec::into_iter))
            .collect::<Result<Vec<_>>>()?;
        Ok((0..requests.len())
            .filter_map(|i| per_chunk[i % processes].next())
            .collect())
    }

    fn run(&self, files: &[&Path]) -> Result<Vec<Facts>> {
        parse_response(&self.request(files, &["deps"], None)?, files)
    }

    pub(crate) fn request(
        &self,
        files: &[&Path],
        wants: &[&str],
        cancel: Option<&Cancellation>,
    ) -> Result<String> {
        let mut request = ProtocolRequest::new("analyse");
        for (index, file) in files.iter().enumerate() {
            let id = (index + 1).to_string();
            let path = file.to_string_lossy();
            let mut fields = vec!["file", id.as_str(), &path];
            fields.extend_from_slice(wants);
            request.line(&fields);
        }
        self.response(request, cancel)
    }

    pub(crate) fn inspect(
        &self,
        command: &str,
        record: &[&str],
        source: &Path,
    ) -> Result<Vec<Vec<String>>> {
        let mut request = ProtocolRequest::new(command);
        request.line(record);
        let text = self.response(request, None).map_err(|error| {
            let mut message = error.to_string();
            if let Ok(text) = fs::read_to_string(source) {
                crate::diagnostics::annotate_analysed_error(source, &text, &mut message);
            }
            anyhow!(
                "holbuild-hol-analyser failed for {}\n{message}",
                source.display()
            )
        })?;
        let mut lines = text.lines().map(split);
        if lines.next() != Some(vec!["version".to_owned(), PROTOCOL_VERSION.to_owned()]) {
            bail!("analyser response missing version header");
        }
        if lines.next() != Some(vec!["ok".to_owned()]) {
            let message = lines.next().unwrap_or_default().join(" ");
            bail!("analyser response missing ok header: {message}");
        }
        Ok(lines.collect())
    }

    fn response(
        &self,
        mut request: ProtocolRequest,
        cancel: Option<&Cancellation>,
    ) -> Result<String> {
        request.line(&["end"]);
        for attempt in 0..=KILL_RETRIES {
            if let Some(cancel) = cancel {
                cancel.check()?;
            }
            match self.attempt(&request.0, cancel)? {
                Ok(text) => return Ok(text),
                Err(failure) if failure.killed() && attempt < KILL_RETRIES => {
                    eprintln!(
                        "{failure}\nretrying analyser ({}/{KILL_RETRIES})",
                        attempt + 1
                    );
                    thread::sleep(Duration::from_millis(100 * u64::from(attempt + 1)));
                }
                Err(failure) => bail!("{failure}"),
            }
        }
        bail!("holbuild-hol-analyser failed after {KILL_RETRIES} retries")
    }

    fn attempt(
        &self,
        request: &str,
        cancel: Option<&Cancellation>,
    ) -> Result<std::result::Result<String, AttemptFailure>> {
        let before = MemoryEvents::read();
        let dir = tempfile::Builder::new()
            .prefix("holbuild-analyser")
            .tempdir()?;
        let (request_path, response_path, log) = (
            dir.path().join("request"),
            dir.path().join("response"),
            dir.path().join("stderr"),
        );
        fs::write(&request_path, request)?;
        let args = [
            "--minheap",
            "128",
            "--maxheap",
            "4096",
            "--gcpercent",
            "30",
            "--request",
        ]
        .map(OsString::from)
        .into_iter()
        .chain([
            request_path.into_os_string(),
            "--response".into(),
            response_path.clone().into_os_string(),
        ])
        .collect();
        let spec = ChildSpec {
            program: self.toolchain.analyser.clone().into_os_string(),
            args,
            env: self.worker_env.unwrap_or_default().to_vec(),
            dir: dir.path().to_path_buf(),
            output: ChildOutput::CaptureSeparate {
                stderr: log.clone(),
                wait_status: dir.path().join("wait-status"),
            },
            oom_score: None,
            mutation_lease: None,
        };
        let spawn = || {
            if self.worker_env.is_some() {
                Supervised::spawn_isolated(&spec, None)
            } else {
                Supervised::spawn(&spec)
            }
        };
        let started = self.worker_phases.map(|_| Instant::now());
        let (child, registration) = if let Some(cancel) = cancel {
            let (child, registration) = cancel.launch(dir.path(), spawn)?;
            (child, Some(registration))
        } else {
            (spawn()?, None)
        };
        let finished = child.wait();
        if let Some((phases, started)) = self.worker_phases.zip(started) {
            phases.ran_analyser(started.elapsed());
        }
        let finished = finished?;
        drop(registration);
        if let Some(cancel) = cancel {
            cancel.check()?;
        }
        std::io::stdout().write_all(&finished.output).ok();
        let stderr = fs::read(&log).unwrap_or_default();
        if finished.code != 0 {
            return Ok(Err(AttemptFailure {
                code: finished.code,
                signal: finished.signal,
                pressure: before.change(&MemoryEvents::read()),
                detail: String::from_utf8_lossy(&stderr).into_owned(),
            }));
        }
        if cancel.is_none() {
            std::io::stderr().write_all(&stderr).ok();
        }
        let response = fs::read_to_string(&response_path).context("analyser wrote no response")?;
        Ok(Ok(response))
    }
}

struct AttemptFailure {
    code: i32,
    signal: Option<i32>,
    pressure: String,
    detail: String,
}

impl AttemptFailure {
    fn killed(&self) -> bool {
        self.code == SIGKILL_STATUS
    }
}

impl std::fmt::Display for AttemptFailure {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(out, "holbuild-hol-analyser failed: ")?;
        if let Some(signal) = self.signal {
            write!(out, "signal {signal}")?;
            if self.killed() {
                write!(out, " (SIGKILL)")?;
            }
        } else {
            write!(out, "exit status {}", self.code)?;
            if self.killed() {
                write!(out, " (SIGKILL-compatible shell status)")?;
            }
        }
        if self.killed() {
            write!(out, "; kill cause unknown")?;
        }
        write!(out, "\n{}", self.pressure)?;
        if !self.detail.is_empty() {
            write!(out, "\n{}", self.detail)?;
        }
        Ok(())
    }
}

struct ProtocolRequest(String);

impl ProtocolRequest {
    fn new(command: &str) -> Self {
        Self(format!("version {PROTOCOL_VERSION}\ncommand {command}\n"))
    }

    fn line(&mut self, fields: &[&str]) {
        self.0.push_str(
            &fields
                .iter()
                .map(|field| escape(field))
                .collect::<Vec<_>>()
                .join(" "),
        );
        self.0.push('\n');
    }
}

fn parse_response(text: &str, files: &[&Path]) -> Result<Vec<Facts>> {
    let mut lines = text.split('\n').filter(|line| !line.is_empty());
    match lines.next().map(split).as_deref() {
        Some([tag, version]) if tag == "version" && version == PROTOCOL_VERSION => {}
        Some([tag, version]) if tag == "version" => {
            bail!("unsupported analyser protocol version: {version}")
        }
        _ => bail!("analyser response missing version header"),
    }
    if lines.next() != Some("ok") {
        bail!("analyser response missing ok header");
    }
    let mut batch = ResponseFiles {
        files,
        results: vec![None; files.len()],
        open: None,
    };
    while let Some(line) = lines.next() {
        match split(line).as_slice() {
            [tag, id] if tag == "begin-file" => batch.begin(id)?,
            [tag, id] if tag == "end-file" => batch.close(id)?,
            [tag] if tag == "end" => return batch.finish(lines.next().is_some()),
            [field, value] => batch.field(field, value)?,
            _ => bail!("bad analyser response line: {line}"),
        }
    }
    bail!("analyser response missing end")
}

struct ResponseFiles<'a> {
    files: &'a [&'a Path],
    results: Vec<Option<Facts>>,
    open: Option<(usize, Facts)>,
}

impl ResponseFiles<'_> {
    fn begin(&mut self, id: &str) -> Result<()> {
        if let Some((index, _)) = &self.open {
            bail!(
                "analyser response missing end-file for {}",
                self.files[*index].display()
            );
        }
        let index = id
            .parse::<usize>()
            .ok()
            .filter(|n| n.to_string() == id)
            .and_then(|n| n.checked_sub(1))
            .filter(|&i| i < self.results.len())
            .ok_or_else(|| anyhow!("analyser response has unknown file id: {id}"))?;
        if self.results[index].is_some() {
            bail!("analyser response has duplicate file id: {id}");
        }
        self.open = Some((index, Facts::default()));
        Ok(())
    }

    fn close(&mut self, id: &str) -> Result<()> {
        let Some((index, deps)) = self.open.take() else {
            bail!("analyser response end-file without begin-file: {id}");
        };
        if id != (index + 1).to_string() {
            bail!(
                "analyser response end-file mismatch: {}",
                self.files[index].display()
            );
        }
        self.results[index] = Some(deps);
        Ok(())
    }

    fn field(&mut self, field: &str, value: &str) -> Result<()> {
        let Some((index, deps)) = &mut self.open else {
            bail!("analyser response field outside file: {field}");
        };
        deps.add_response_field(field, value.to_owned())
            .ok_or_else(|| {
                anyhow!(
                    "bad analyser response field for {}: {field}",
                    self.files[*index].display()
                )
            })
    }

    fn finish(self, trailing_records: bool) -> Result<Vec<Facts>> {
        if let Some((index, _)) = &self.open {
            bail!(
                "analyser response missing end-file for {}",
                self.files[*index].display()
            );
        }
        if trailing_records {
            bail!("analyser response has trailing records after end");
        }
        self.files
            .iter()
            .zip(self.results)
            .map(|(path, result)| {
                result.ok_or_else(|| anyhow!("analyser response missing file: {}", path.display()))
            })
            .collect()
    }
}

pub(crate) fn escape(field: &str) -> String {
    let mut text = String::with_capacity(field.len());
    for c in field.chars() {
        match c {
            '\\' => text.push_str("\\\\"),
            '\n' => text.push_str("\\n"),
            '\t' => text.push_str("\\t"),
            ' ' => text.push_str("\\s"),
            c => text.push(c),
        }
    }
    text
}

pub(crate) fn split(line: &str) -> Vec<String> {
    line.split(' ').map(unescape).collect()
}

pub(crate) fn unescape(field: &str) -> String {
    let mut text = String::with_capacity(field.len());
    let mut chars = field.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            text.push(c);
            continue;
        }
        match chars.next() {
            Some('\\') | None => text.push('\\'),
            Some('n') => text.push('\n'),
            Some('t') => text.push('\t'),
            Some('s') => text.push(' '),
            Some(other) => {
                text.push('\\');
                text.push(other);
            }
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::{escape, parse_response, unescape};

    #[test]
    fn escaping_round_trips_separators() {
        let field = "a b\\c\nd\te";
        assert_eq!(escape(field), "a\\sb\\\\c\\nd\\te");
        assert_eq!(unescape(&escape(field)), field);
        assert_eq!(unescape("\\q"), "\\q");
        assert_eq!(unescape("x\\"), "x\\");
    }

    #[test]
    fn responses_parse_per_file_in_order() {
        let response = r"version 1
ok
begin-file 1
load Z
load A
load A
use other\sfile.sml
extra-dep config\sfile
extra-output result\sfile.nsv
mention arithTheory
end-file 1
begin-file 2
end-file 2
begin-file 3
load B
end-file 3
end";
        let files = ["AScript.sml", "EmptyScript.sml", "BScript.sml"].map(Path::new);
        let deps = parse_response(response, &files).unwrap();
        assert_eq!(deps[0].loads.iter().collect::<Vec<_>>(), ["A", "Z"]);
        assert_eq!(deps[0].uses.iter().collect::<Vec<_>>(), ["other file.sml"]);
        assert_eq!(
            deps[0].extra_deps.iter().collect::<Vec<_>>(),
            ["config file"]
        );
        assert_eq!(
            deps[0].extra_outputs.iter().collect::<Vec<_>>(),
            ["result file.nsv"]
        );
        assert_eq!(deps[0].mentions.iter().collect::<Vec<_>>(), ["arithTheory"]);
        assert_eq!(deps[1], super::Facts::default());
        assert_eq!(deps[2].loads.iter().collect::<Vec<_>>(), ["B"]);
    }

    #[test]
    fn a_missing_file_is_an_error() {
        let error = parse_response("version 1\nok\nend\n", &[Path::new("/a.sml")]).unwrap_err();
        assert_eq!(error.to_string(), "analyser response missing file: /a.sml");
    }

    #[test]
    fn malformed_responses_are_rejected() {
        let cases = [
            ("ok\nend\n", "missing version header"),
            ("version 1\nend\n", "missing ok header"),
            ("version 1\nok\nbegin-file 1\nend-file 1\n", "missing end"),
            (
                "version 1\nok\nbegin-file 1\nload A\nend\n",
                "missing end-file",
            ),
            ("version 1\nok\nend\nbegin-file 1\n", "trailing records"),
            (
                "version 1\nok\nbegin-file 2\nend-file 2\nend\n",
                "unknown file id",
            ),
            (
                "version 1\nok\nbegin-file 1\nend-file 1\nbegin-file 1\nend-file 1\nend\n",
                "duplicate file id",
            ),
            ("version 1\nok\nend-file 1\nend\n", "without begin-file"),
        ];
        for (text, expected) in cases {
            let error = parse_response(text, &[Path::new("AScript.sml")]).unwrap_err();
            assert!(error.to_string().contains(expected), "{error}");
        }
    }
}
