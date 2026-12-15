//! Wire protocol types, JSON Schema definitions, binary data-plane framing,
//! and a blocking Unix-socket client for `nd7d`.
//!
//! This crate intentionally uses plain blocking `std` I/O with no async runtime
//! (`tokio` is confined exclusively to `crates/nd7d`, per ADR-0003).

pub mod client;
pub mod control;
pub mod data;
pub mod id;
pub mod layout;
pub mod methods;
pub mod permissions;

pub const PROTOCOL_VERSION: u32 = 1;
