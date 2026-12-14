// SPDX-License-Identifier: MIT OR Apache-2.0

//! Portable terminal byte-stream interpretation, paste policy checks, and
//! bounded output projection.
//!
//! Bootstrap placeholder: Slice 1 implementation starts once the specification
//! and frozen conformance suite clear their gates.

#![forbid(unsafe_code)]

/// Crate version synchronized with the repository `VERSION` file.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Default Slice 1 profile identifier.
pub const DEFAULT_PROFILE: &str = "unix-pty-xterm-v1";

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bootstrap_constants_are_non_empty() {
        assert_eq!(VERSION, "0.1.0");
        assert_eq!(DEFAULT_PROFILE, "unix-pty-xterm-v1");
    }
}
