use std::fmt;
use std::str::FromStr;

/// A holbuild release number, `MAJOR.MINOR.PATCH`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct ReleaseVersion {
    major: u64,
    minor: u64,
    patch: u64,
}

impl ReleaseVersion {
    /// Construct a release from its numeric components.
    #[must_use]
    pub const fn new(major: u64, minor: u64, patch: u64) -> Self {
        Self {
            major,
            minor,
            patch,
        }
    }

    /// This build's release.
    pub const CURRENT: Self = Self {
        major: cargo_component(env!("CARGO_PKG_VERSION_MAJOR")),
        minor: cargo_component(env!("CARGO_PKG_VERSION_MINOR")),
        patch: cargo_component(env!("CARGO_PKG_VERSION_PATCH")),
    };
}

const fn cargo_component(text: &str) -> u64 {
    match u64::from_str_radix(text, 10) {
        Ok(value) => value,
        Err(_) => panic!("Cargo gives numeric version components"),
    }
}

impl FromStr for ReleaseVersion {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        let parts: Vec<&str> = text.split('.').collect();
        let [major, minor, patch] = parts.as_slice() else {
            let quoted = text.replace('\'', "'\\''");
            return Err(format!("expected MAJOR.MINOR.PATCH, got '{quoted}'"));
        };
        Ok(Self {
            major: component("major", major)?,
            minor: component("minor", minor)?,
            patch: component("patch", patch)?,
        })
    }
}

fn component(label: &str, text: &str) -> Result<u64, String> {
    text.bytes()
        .all(|byte| byte.is_ascii_digit())
        .then(|| text.parse().ok())
        .flatten()
        .ok_or_else(|| format!("invalid semver {label}: {text}"))
}

impl fmt::Display for ReleaseVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}.{}", self.major, self.minor, self.patch)
    }
}

#[cfg(test)]
mod tests {
    use super::ReleaseVersion;

    #[test]
    fn versions_compare_numerically() {
        let older: ReleaseVersion = "0.9.10".parse().unwrap();
        let newer: ReleaseVersion = "0.10.0".parse().unwrap();
        assert!(older < newer);
        assert_eq!(newer.to_string(), "0.10.0");
    }

    #[test]
    fn malformed_versions_name_the_bad_part() {
        assert_eq!(
            "1.2".parse::<ReleaseVersion>().unwrap_err(),
            "expected MAJOR.MINOR.PATCH, got '1.2'"
        );
        assert_eq!(
            "1.x.3".parse::<ReleaseVersion>().unwrap_err(),
            "invalid semver minor: x"
        );
        assert_eq!(
            "1.+2.3".parse::<ReleaseVersion>().unwrap_err(),
            "invalid semver minor: +2"
        );
    }
}
