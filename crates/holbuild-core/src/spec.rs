macro_rules! tokens {
    ($(#[$meta:meta])* $name:ident { $($variant:ident = $text:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        pub enum $name { $($variant),+ }

        impl fmt::Display for $name {
            fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
                out.write_str(match self { $(Self::$variant => $text),+ })
            }
        }

        impl FromStr for $name {
            type Err = String;

            fn from_str(text: &str) -> Result<Self, String> {
                match text {
                    $($text => Ok(Self::$variant),)+
                    _ => Err(format!("unexpected {} {text:?}", stringify!($name))),
                }
            }
        }
    }
}

mod action;
mod batch;
mod result;

pub use action::{
    ActionSpec, LibraryObject, SpecDirective, SpecFile, SpecFileRole, SpecHead, SpecIdentity,
    SpecLoad, SpecOption, SpecOutput, SpecSwitch, SpecTheory, SpecToolchain,
};
pub use batch::{BatchAction, BatchEdge, BatchSubmission, InlineBlob};
pub use result::{
    ActionFailure, ActionResult, MissingInput, MissingKind, Publication, ResultLog,
    ResultStartMemory, ResultStatus,
};

use crate::hash::sha256_hex;

/// The Bazel action-cache address for a holbuild input key.
#[must_use]
pub fn remote_action_key(key: &str) -> String {
    sha256_hex(format!("holbuild-remote-ac-v1\n{key}\n"))
}

/// How holbuild may reuse an action's result, from the project's `[actions]`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ActionPolicy {
    pub cache: bool,
    pub always_reexecute: bool,
}

impl ActionPolicy {
    /// The policy of a source no `[actions]` entry names.
    pub const DEFAULT: Self = Self {
        cache: true,
        always_reexecute: false,
    };

    /// The policy's lines in action texts and key records.
    #[must_use]
    pub fn lines(self) -> [String; 2] {
        [
            format!("cache={}", self.cache),
            format!("always_reexecute={}", self.always_reexecute),
        ]
    }
}

/// What an action loads before its source, named in its input key.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum ActionDep {
    /// A theory HOL provides, named but not hashed.
    HolTheory(String),
    /// A library HOL provides, named but not hashed.
    HolLibrary(String),
    /// A source of the build, by its own input key.
    Source {
        package: String,
        logical: String,
        key: String,
    },
}

impl ActionDep {
    fn line(&self, keyed: bool) -> String {
        match self {
            Self::HolTheory(name) => format!("dep=HOL:{name}"),
            Self::HolLibrary(name) => format!("dep=HOLLIB:{name}"),
            Self::Source {
                package,
                logical,
                key,
            } if keyed => format!("dep={package}:{logical}@{key}"),
            Self::Source {
                package, logical, ..
            } => format!("dep={package}:{logical}"),
        }
    }
}

/// Everything an action's input key covers.
pub struct ActionText<'a> {
    pub toolchain: &'a str,
    pub kind: &'a str,
    pub package: &'a str,
    pub logical: &'a str,
    pub source: &'a str,
    pub source_sha256: &'a str,
    pub policy: ActionPolicy,
    /// Build-wide configuration lines, the same for every action.
    pub config: &'a [&'a str],
    /// In load order: a change of order changes the key.
    pub deps: &'a [ActionDep],
}

impl ActionText<'_> {
    #[must_use]
    pub fn render(&self) -> String {
        self.render_with_deps(true)
    }

    fn render_with_deps(&self, keyed: bool) -> String {
        let mut lines = vec![
            "holbuild-action-v1".to_owned(),
            format!("toolchain={}", self.toolchain),
            format!("kind={}", self.kind),
            format!("package={}", self.package),
            format!("logical={}", self.logical),
            format!("source={}", self.source),
            format!("source-sha256={}", self.source_sha256),
        ];
        lines.extend(self.policy.lines());
        lines.extend(self.config.iter().map(|line| (*line).to_owned()));
        lines.extend(self.deps.iter().map(|dep| dep.line(keyed)));
        lines.push(String::new());
        lines.join("\n")
    }

    /// The cutoff identity includes the load names and omits their input keys.
    #[must_use]
    pub fn self_key(&self) -> String {
        sha256_hex(format!(
            "holbuild-self-input-v1\n{}",
            self.render_with_deps(false)
        ))
    }

    #[must_use]
    pub fn key(&self) -> String {
        sha256_hex(self.render())
    }
}

fn valid_sha256(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
}

fn require_sha256(what: &str, text: &str) -> Result<(), String> {
    if valid_sha256(text) {
        Ok(())
    } else {
        Err(format!("bad {what}: {text:?}"))
    }
}

fn record_body<'a>(text: &'a str, header: &str) -> Result<std::str::Lines<'a>, String> {
    let mut lines = text.lines();
    let first = lines.next().unwrap_or_default();
    if first != header {
        return Err(format!("expected header {header:?}, got {first:?}"));
    }
    Ok(lines)
}

#[cfg(test)]
mod tests {
    use super::{ActionDep, ActionPolicy, ActionText};

    #[test]
    fn text_lists_fields_policy_config_then_deps_in_the_given_order() {
        let deps = [
            ActionDep::HolTheory("listTheory".to_owned()),
            ActionDep::HolLibrary("bossLib".to_owned()),
            ActionDep::Source {
                package: "p".to_owned(),
                logical: "B".to_owned(),
                key: "k".to_owned(),
            },
        ];
        let text = ActionText {
            toolchain: "t",
            kind: "sml",
            package: "p",
            logical: "A",
            source: "src/A.sml",
            source_sha256: "h",
            policy: ActionPolicy::DEFAULT,
            config: &["theory_manifest_version=5"],
            deps: &deps,
        };
        assert_eq!(
            text.render(),
            "holbuild-action-v1\ntoolchain=t\nkind=sml\npackage=p\nlogical=A\nsource=src/A.sml\n\
             source-sha256=h\ncache=true\nalways_reexecute=false\ntheory_manifest_version=5\n\
             dep=HOL:listTheory\ndep=HOLLIB:bossLib\ndep=p:B@k\n"
        );
    }
}
