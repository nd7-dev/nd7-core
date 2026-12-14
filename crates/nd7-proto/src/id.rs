//! Typed UUIDv7 identifiers and validated mutable labels.

use std::{fmt, str::FromStr};

use schemars::{JsonSchema, r#gen::SchemaGenerator, schema::Schema};
use serde::{Deserialize, Deserializer, Serialize, Serializer, de};
use uuid::Uuid;

/// Maximum label length in Unicode scalar values.
pub const MAX_LABEL_LEN: usize = 128;

/// Error parsing a typed identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IdError {
    pub expected_prefix: &'static str,
    pub message: String,
}

impl fmt::Display for IdError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "invalid {} ID: {}", self.expected_prefix, self.message)
    }
}

impl std::error::Error for IdError {}

/// Error validating a mutable label.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LabelError {
    TooLong(usize),
    ControlChar(char),
}

impl fmt::Display for LabelError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            LabelError::TooLong(n) => {
                write!(f, "label length {n} exceeds maximum {MAX_LABEL_LEN} chars")
            }
            LabelError::ControlChar(c) => {
                write!(
                    f,
                    "label must not contain control character U+{:04X}",
                    *c as u32
                )
            }
        }
    }
}

impl std::error::Error for LabelError {}

/// Validates a label: at most 128 characters, no control characters.
pub fn validate_label(label: &str) -> Result<(), LabelError> {
    let mut count = 0usize;
    for c in label.chars() {
        if c.is_control() {
            return Err(LabelError::ControlChar(c));
        }
        count += 1;
        if count > MAX_LABEL_LEN {
            return Err(LabelError::TooLong(label.chars().count()));
        }
    }
    Ok(())
}

macro_rules! define_typed_id {
    ($(#[$meta:meta])* $name:ident, $prefix:literal) => {
        $(#[$meta])*
        #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(Uuid);

        impl $name {
            /// Prefix identifying this resource kind.
            pub const PREFIX: &'static str = $prefix;

            /// Generates a fresh, monotonically ordered UUIDv7 identifier.
            pub fn new_v7() -> Self {
                Self(Uuid::now_v7())
            }

            /// Wraps an existing UUID.
            pub const fn from_uuid(uuid: Uuid) -> Self {
                Self(uuid)
            }

            /// Returns the underlying UUID.
            pub const fn uuid(self) -> Uuid {
                self.0
            }

            /// Returns the canonical lowercase hyphenated UUID string without prefix.
            pub fn uuid_string(self) -> String {
                self.0.hyphenated().to_string()
            }

            /// Returns the last 8 lowercase hex characters (compact display form).
            pub fn short(self) -> String {
                let simple = self.0.simple().to_string();
                simple[simple.len() - 8..].to_owned()
            }

            /// Returns whether the UUID ends with the given hex suffix (case-insensitive,
            /// ignoring hyphens in both the UUID and suffix).
            pub fn matches_hex_suffix(self, suffix: &str) -> bool {
                let clean: String = suffix
                    .chars()
                    .filter(|c| *c != '-')
                    .map(|c| c.to_ascii_lowercase())
                    .collect();
                if clean.len() < 4 || !clean.chars().all(|c| c.is_ascii_hexdigit()) {
                    return false;
                }
                let simple = self.0.simple().to_string();
                simple.ends_with(&clean)
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}:{}", Self::PREFIX, self.0.hyphenated())
            }
        }

        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}({})", stringify!($name), self)
            }
        }

        impl FromStr for $name {
            type Err = IdError;

            fn from_str(s: &str) -> Result<Self, Self::Err> {
                let Some((prefix, rest)) = s.split_once(':') else {
                    return Err(IdError {
                        expected_prefix: Self::PREFIX,
                        message: format!("missing `{}:` prefix in `{s}`", Self::PREFIX),
                    });
                };
                if prefix != Self::PREFIX {
                    return Err(IdError {
                        expected_prefix: Self::PREFIX,
                        message: format!("expected prefix `{}`, got `{prefix}`", Self::PREFIX),
                    });
                }
                // Enforce canonical 36-char lowercase hyphenated UUID format.
                if rest.len() != 36
                    || !rest
                        .bytes()
                        .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f' | b'-'))
                {
                    return Err(IdError {
                        expected_prefix: Self::PREFIX,
                        message: format!("malformed UUID `{rest}`"),
                    });
                }
                let uuid = Uuid::parse_str(rest).map_err(|e| IdError {
                    expected_prefix: Self::PREFIX,
                    message: e.to_string(),
                })?;
                Ok(Self(uuid))
            }
        }

        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.collect_str(self)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let s = String::deserialize(deserializer)?;
                s.parse().map_err(de::Error::custom)
            }
        }

        impl JsonSchema for $name {
            fn schema_name() -> String {
                stringify!($name).to_owned()
            }

            fn json_schema(_gen: &mut SchemaGenerator) -> Schema {
                let mut obj = schemars::schema::SchemaObject {
                    instance_type: Some(schemars::schema::InstanceType::String.into()),
                    ..Default::default()
                };
                obj.string().pattern = Some(format!("^{}:[0-9a-f-]{{36}}$", Self::PREFIX));
                Schema::Object(obj)
            }
        }
    };
}

define_typed_id!(
    /// Immutable session identifier (`session:<uuidv7>`).
    SessionId,
    "session"
);
define_typed_id!(
    /// Immutable window (tab) identifier (`window:<uuidv7>`).
    WindowId,
    "window"
);
define_typed_id!(
    /// Immutable block (pane) identifier (`block:<uuidv7>`).
    BlockId,
    "block"
);
define_typed_id!(
    /// Immutable split node identifier (`split:<uuidv7>`).
    SplitId,
    "split"
);
define_typed_id!(
    /// Immutable permission request identifier (`req:<uuidv7>`).
    PermissionRequestId,
    "req"
);
define_typed_id!(
    /// Immutable permission grant identifier (`grant:<uuidv7>`).
    PermissionGrantId,
    "grant"
);
define_typed_id!(
    /// Immutable approve-delegate token identifier (`delegate:<uuidv7>`).
    DelegateId,
    "delegate"
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typed_ids_format_and_parse_canonically() {
        let s = SessionId::new_v7();
        let w = WindowId::new_v7();
        let b = BlockId::new_v7();
        let sp = SplitId::new_v7();

        for (id, prefix) in [
            (s.to_string(), "session:"),
            (w.to_string(), "window:"),
            (b.to_string(), "block:"),
            (sp.to_string(), "split:"),
        ] {
            assert!(id.starts_with(prefix), "{id}");
            let rest = &id[prefix.len()..];
            assert_eq!(rest.len(), 36, "{id}");
            assert!(
                rest.bytes()
                    .all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f' | b'-')),
                "{id}"
            );
        }

        assert_eq!(s.to_string().parse::<SessionId>().unwrap(), s);
        assert_eq!(w.to_string().parse::<WindowId>().unwrap(), w);
        assert_eq!(b.to_string().parse::<BlockId>().unwrap(), b);
        assert_eq!(sp.to_string().parse::<SplitId>().unwrap(), sp);

        // Wrong prefix is rejected.
        assert!(s.to_string().parse::<BlockId>().is_err());
        assert!("not-an-id".parse::<SessionId>().is_err());
    }

    #[test]
    fn hex_suffix_requires_at_least_four_hex_chars() {
        let b = BlockId::new_v7();
        let short = b.short();
        assert!(b.matches_hex_suffix(&short));
        assert!(b.matches_hex_suffix(&short[4..]));
        assert!(b.matches_hex_suffix(&short[4..].to_ascii_uppercase()));
        assert!(!b.matches_hex_suffix(&short[5..]));
        assert!(!b.matches_hex_suffix("zzzz"));
    }

    #[test]
    fn label_validation_enforces_length_and_no_control_chars() {
        assert!(validate_label("").is_ok());
        assert!(validate_label("main-agent").is_ok());
        assert!(validate_label(&"a".repeat(MAX_LABEL_LEN)).is_ok());
        assert!(matches!(
            validate_label(&"a".repeat(MAX_LABEL_LEN + 1)),
            Err(LabelError::TooLong(129))
        ));
        assert!(matches!(
            validate_label("bad\nlabel"),
            Err(LabelError::ControlChar('\n'))
        ));
        assert!(matches!(
            validate_label("bad\x1blabel"),
            Err(LabelError::ControlChar('\x1b'))
        ));
    }
}
