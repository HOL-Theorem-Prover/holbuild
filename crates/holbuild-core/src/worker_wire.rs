use std::time::Duration;

use serde::de::{Error, IgnoredAny};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::InlineBlob;

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum WorkerTier {
    Standard,
    High,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum WorkerKind {
    #[default]
    Ordinary,
    Check,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct WorkerHost {
    pub id: String,
    #[serde(default)]
    pub rank: u16,
    pub cpu_idle_pct: Option<f64>,
    pub mem_total: Option<u64>,
    pub mem_available: Option<u64>,
    pub budget: Option<u64>,
    pub reserved: Option<u64>,
    pub leases: Option<u64>,
    pub memory_short: Option<bool>,
    pub disk_free: Option<u64>,
}

#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize)]
#[serde(default)]
pub struct WorkerPhases {
    pub memory_wait: f64,
    pub claim: f64,
    pub idle: f64,
    pub lease: f64,
    pub release: f64,
    pub before_hol: f64,
    pub hol: f64,
    pub after_hol: f64,
    pub exec: f64,
    pub complete: f64,
    pub after_result: f64,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct WorkerIdentity {
    pub tier: WorkerTier,
    #[serde(default)]
    pub also_claim: Vec<WorkerTier>,
    pub worker: String,
    pub host: Option<WorkerHost>,
    #[serde(default)]
    pub kind: WorkerKind,
    pub host_workers: Option<u32>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct WorkerClaimRequest {
    #[serde(flatten)]
    pub identity: WorkerIdentity,
    #[serde(default)]
    pub wait_s: f64,
    pub phases: Option<WorkerPhases>,
    #[serde(default)]
    pub ahead: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct WorkerReport {
    #[serde(flatten)]
    pub identity: WorkerIdentity,
    #[serde(default)]
    pub draining: bool,
    #[serde(default = "idle_by_default")]
    pub idle: bool,
}

fn idle_by_default() -> bool {
    true
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct WorkerHeartbeat {
    pub host: Option<WorkerHost>,
    #[serde(default)]
    pub draining: bool,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
pub struct WorkerPublished {
    pub ok: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct WorkerAheadParent {
    pub input_key: String,
    pub spec_sha256: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct WorkerClaim {
    pub attempt_token: String,
    pub spec_sha256: String,
    pub input_key: String,
    pub theory: String,
    #[serde(with = "lease_seconds")]
    pub lease_s: Duration,
    pub batch_id: Option<String>,
    pub max_heap_mb: Option<u64>,
    #[serde(default)]
    pub ahead_parents: Vec<WorkerAheadParent>,
    #[serde(default, deserialize_with = "optional_flag")]
    pub pipeline: bool,
    #[serde(default, deserialize_with = "optional_flag")]
    pub last_host: bool,
    pub checkout: Option<String>,
    #[serde(
        default,
        deserialize_with = "read_inline",
        serialize_with = "write_inline"
    )]
    pub inline: Vec<InlineBlob>,
}

fn optional_flag<'de, D: Deserializer<'de>>(input: D) -> Result<bool, D::Error> {
    Ok(Option::<bool>::deserialize(input)?.unwrap_or_default())
}

mod lease_seconds {
    use super::{Deserialize, Deserializer, Duration, Error as _, Serializer};

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(input: D) -> Result<Duration, D::Error> {
        let seconds = f64::deserialize(input)?;
        Duration::try_from_secs_f64(seconds)
            .ok()
            .filter(|value| !value.is_zero())
            .ok_or_else(|| D::Error::custom("expected a positive, finite lease duration"))
    }

    pub(super) fn serialize<S: Serializer>(value: &Duration, output: S) -> Result<S::Ok, S::Error> {
        output.serialize_f64(value.as_secs_f64())
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum InlineEntry {
    Blob { sha256: String, hex: String },
    Invalid(IgnoredAny),
}

#[derive(Deserialize)]
#[serde(untagged)]
enum InlineEntries {
    List(Vec<InlineEntry>),
    Invalid(IgnoredAny),
}

fn read_inline<'de, D: Deserializer<'de>>(input: D) -> Result<Vec<InlineBlob>, D::Error> {
    let InlineEntries::List(entries) = InlineEntries::deserialize(input)? else {
        return Ok(Vec::new());
    };
    Ok(entries
        .into_iter()
        .filter_map(|entry| {
            let blob = match entry {
                InlineEntry::Blob { sha256, hex } => InlineBlob::from_hex(&sha256, &hex).ok(),
                InlineEntry::Invalid(_) => None,
            };
            if blob.is_none() {
                eprintln!("ignoring a claim inline file that does not match its digest");
            }
            blob
        })
        .collect())
}

fn write_inline<S: Serializer>(blobs: &[InlineBlob], output: S) -> Result<S::Ok, S::Error> {
    #[derive(Serialize)]
    struct Blob<'a> {
        sha256: &'a str,
        hex: String,
    }
    output.collect_seq(blobs.iter().map(|blob| Blob {
        sha256: blob.sha256(),
        hex: hex::encode(blob.bytes()),
    }))
}

#[cfg(test)]
mod tests {
    use super::WorkerClaim;
    use crate::InlineBlob;

    #[test]
    fn old_claim_and_inline_corruption() {
        let bytes = b"spec";
        let blob = InlineBlob::new(bytes.to_vec()).unwrap();
        let base =
            r#"{"attempt_token":"a","spec_sha256":"b","input_key":"c","theory":"T","lease_s":60"#;
        let old: WorkerClaim = serde_json::from_str(&format!("{base}}}")).unwrap();
        assert_eq!(old.inline, Vec::<InlineBlob>::new());
        assert_eq!(old.lease_s.as_secs(), 60);
        let text = format!(
            r#"{base},"inline":[null,{{"sha256":"bad","hex":""}},{{"sha256":"{}","hex":"{}"}}]}}"#,
            blob.sha256(),
            hex::encode(bytes)
        );
        let claim: WorkerClaim = serde_json::from_str(&text).unwrap();
        assert_eq!(claim.inline, [blob]);
    }
}
