// SPDX-License-Identifier: MIT OR Apache-2.0

//! Portable, zero-dependency terminal byte-stream interpretation, paste policy
//! assessment, and bounded output projection.

#![forbid(unsafe_code)]

pub mod decoder;
pub mod observer;
pub mod paste;
pub mod projection;
pub mod types;

pub use decoder::StreamDecoder;
pub use observer::StreamObserver;
pub use paste::{
    assess_paste, prepare_paste, AffectedRange, CharPolicy, ObservedPasteMode, PasteAssessment,
    PasteConfirmation, PasteDecision, PasteFraming, PastePolicy, PasteReason, PasteRefusalCode,
    PasteWritePlan, PreparePasteResult, UnknownModeMultiline,
};
pub use projection::{
    project_plain_text, sanitize_buffer, DiscardReason, DiscardedRange, InvalidUtf8Mode,
    ProjectionResult, SanitizePolicy,
};
pub use types::{
    ByteRange, C1Mode, ControlStringKind, DiagnosticCode, Error, Event, InitialKnowledge, Limits,
    ModeChangeSource, ModeId, ModeObservation, ModeState, OscTerminator, ParamSlot, QueryKind,
    StringTerminator, TriState, CEILING_BUFFER_BYTES, CEILING_CONTROL_STRING_BYTES,
    CEILING_CSI_PARAMS, CEILING_CSI_SUBPARAMS, CEILING_INTERMEDIATES, CEILING_PASTE_BYTES,
    MAX_OFFSET, MAX_SAFE_CAPACITY,
};

/// Crate version synchronized with the repository `VERSION` file.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Default Slice 1 profile identifier.
pub const DEFAULT_PROFILE: &str = "unix-pty-xterm-v1";

/// Normative contract revision implemented by this crate.
pub const CONTRACT_REVISION: &str = "v1-draft-07";
