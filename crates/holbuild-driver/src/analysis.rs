use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use crate::files::write_atomic;
use crate::kv;
use crate::toolchain::Toolchain;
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
    shared_dir: PathBuf,
    jobs: usize,
}

impl<'a> Analysis<'a> {
    pub(crate) fn new(toolchain: &'a Toolchain, cache_root: &Path, jobs: usize) -> Self {
        Self {
            toolchain,
            shared_dir: cache_root.join("analysis"),
            jobs,
        }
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
        parse_response(&self.request(files, &["deps"])?, files)
    }

    pub(crate) fn request(&self, files: &[&Path], wants: &[&str]) -> Result<String> {
        let mut request = ProtocolRequest::new("analyse");
        for (index, file) in files.iter().enumerate() {
            let id = (index + 1).to_string();
            let path = file.to_string_lossy();
            let mut fields = vec!["file", id.as_str(), &path];
            fields.extend_from_slice(wants);
            request.line(&fields);
        }
        self.response(request)
    }

    pub(crate) fn inspect(&self, command: &str, record: &[&str]) -> Result<Vec<Vec<String>>> {
        let mut request = ProtocolRequest::new(command);
        request.line(record);
        let text = self.response(request)?;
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

    fn response(&self, mut request: ProtocolRequest) -> Result<String> {
        request.line(&["end"]);
        for attempt in 0..=KILL_RETRIES {
            let (code, response) = self.attempt(&request.0)?;
            match response {
                Some(text) => return Ok(text),
                None if code == SIGKILL_STATUS && attempt < KILL_RETRIES => {
                    eprintln!(
                        "holbuild-hol-analyser was killed; retrying analyser ({}/{KILL_RETRIES})",
                        attempt + 1
                    );
                    thread::sleep(Duration::from_millis(100 * u64::from(attempt + 1)));
                }
                None => bail!("holbuild-hol-analyser failed: exit status {code}"),
            }
        }
        bail!("holbuild-hol-analyser failed after {KILL_RETRIES} retries")
    }

    /// The exit code, and the response if the analyser succeeded.
    fn attempt(&self, request: &str) -> Result<(i32, Option<String>)> {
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
        let finished = Supervised::spawn(&ChildSpec {
            program: self.toolchain.analyser.clone().into_os_string(),
            args,
            env: Vec::new(),
            dir: dir.path().to_path_buf(),
            output: ChildOutput::File(log.clone()),
            oom_score: None,
            mutation_lease: None,
        })?
        .wait()?;
        let output = fs::read(&log).unwrap_or_default();
        std::io::stderr().write_all(&output).ok();
        if finished.code != 0 {
            return Ok((finished.code, None));
        }
        let response = fs::read_to_string(&response_path).context("analyser wrote no response")?;
        Ok((0, Some(response)))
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
    let mut lines = text.split('\n').filter(|line| !line.is_empty()).map(split);
    if lines.next() != Some(vec!["version".to_owned(), PROTOCOL_VERSION.to_owned()]) {
        bail!("analyser response missing version header");
    }
    if lines.next() != Some(vec!["ok".to_owned()]) {
        bail!("analyser response missing ok header");
    }
    let mut results = Vec::with_capacity(files.len());
    let mut current: Option<Facts> = None;
    for fields in lines.by_ref() {
        match (fields.as_slice(), current.as_mut()) {
            ([tag, id], None) if tag == "begin-file" && *id == (results.len() + 1).to_string() => {
                current = Some(Facts::default());
            }
            ([tag, id], Some(_)) if tag == "end-file" && *id == (results.len() + 1).to_string() => {
                results.extend(current.take());
            }
            ([tag], None) if tag == "end" => break,
            ([field, value], Some(deps)) => deps
                .add_response_field(field, value.clone())
                .ok_or_else(|| anyhow!("bad analyser response field: {field}"))?,
            _ => bail!("bad analyser response line: {}", fields.join(" ")),
        }
    }
    if lines.next().is_some() {
        bail!("analyser response has trailing records after end");
    }
    if results.len() != files.len() {
        bail!(
            "analyser response missing file: {}",
            files[results.len()].display()
        );
    }
    Ok(results)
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
        let response = "version 1\nok\nbegin-file 1\nload bossLib\nload bossLib\nmention fooTheory\nend-file 1\nbegin-file 2\nend-file 2\nend\n";
        let deps = parse_response(response, &[Path::new("/a.sml"), Path::new("/b.sml")]).unwrap();
        assert_eq!(deps[0].loads.iter().collect::<Vec<_>>(), ["bossLib"]);
        assert_eq!(deps[0].mentions.iter().collect::<Vec<_>>(), ["fooTheory"]);
        assert_eq!(deps[1], super::Facts::default());
    }

    #[test]
    fn a_missing_file_is_an_error() {
        let error = parse_response("version 1\nok\nend\n", &[Path::new("/a.sml")]).unwrap_err();
        assert_eq!(error.to_string(), "analyser response missing file: /a.sml");
    }
}
