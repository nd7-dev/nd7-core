//! `aimd`: persistent terminal multiplexer daemon owning PTYs, tiled split
//! layouts, `nd7term` screen state, and per-block Seatbelt sandboxes.

pub mod audit;
pub mod file_staging;
pub mod keys;
pub mod peer;
pub mod permissions;
pub mod proc_inspect;
pub mod pty;
pub mod remote;
pub mod server;
pub mod snapshot;
pub mod state;
pub mod tree;
