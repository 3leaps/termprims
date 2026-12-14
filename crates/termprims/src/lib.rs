// SPDX-License-Identifier: MIT OR Apache-2.0

//! Portable, zero-dependency terminal byte-stream interpretation, paste policy
//! assessment, bounded output projection, and detached-session replay.

#![forbid(unsafe_code)]

pub mod decoder;
pub mod detached_types;
pub mod inbound;
pub mod keyboard;
pub mod observer;
pub mod paste;
pub mod projection;
pub mod session;
pub mod titles;
pub mod types;

pub use decoder::StreamDecoder;
pub use detached_types::{
    Continuity, DetachedError, DetachedLimits, Dimensions, HandoffResult, InboundEvent,
    KeyboardState, KittyStack, ModifyOtherKeys, ModifyOtherKeysValue, RepaintReason,
    ReplayDiscardReason, ReplayDiscardedRange, ReplayPolicy, SnapshotResult, TitleDelivery,
    TitleUpdate, CEILING_CHECKPOINTS, CEILING_INBOUND_PASTE_BYTES, CEILING_KEYBOARD_STACK_DEPTH,
    CEILING_RESIZES, CEILING_RING_CAPACITY_BYTES, CEILING_TITLE_BYTES, CEILING_VIEWERS,
    MAX_VIEWER_ID_BYTES,
};
pub use inbound::InboundSplitter;
pub use keyboard::KeyboardTracker;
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
pub use session::{filter_live_handoff, CompletedUnit, SessionRing};
pub use titles::{extract_title, TitleCoalescer};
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

/// Normative Slice 1 contract revision implemented by this crate.
pub const CONTRACT_REVISION: &str = "v1-draft-07";

/// Normative Slice 2 contract revision implemented by this crate.
pub const SLICE2_CONTRACT_REVISION: &str = "v2-draft-05";
