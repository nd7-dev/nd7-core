//! `nd7-render`: GPU terminal renderer, font stack, and C ABI over `libnd7term`.
//!
//! Used by native clients (`apps/macos/` on macOS, future native shell on Linux);
//! never linked into `nd7d` (ADR-0009).

pub mod atlas;
mod builtin;
pub mod context;
pub mod cursor_anim;
pub mod ffi;
pub mod font;
pub mod gpu;
mod layout;
pub mod scene;
mod shaper;
pub mod surface;

/// Crate version exposed to native clients.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(test)]
mod tests {
    use nd7term::{Config, Terminal};

    #[test]
    fn links_nd7term_cleanly() {
        let mut term = Terminal::new(Config::new(80, 24));
        term.feed(b"hello nd7-render");
        assert_eq!(term.format_text(true, true), "hello nd7-render");
    }
}
