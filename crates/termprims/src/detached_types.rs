// SPDX-License-Identifier: MIT OR Apache-2.0

//! Types, limits, and error codes for Slice 2 (detached-session primitives).

use std::collections::BTreeMap;
use std::fmt;

use crate::projection::InvalidUtf8Mode;
use crate::types::{ByteRange, ModeState, MAX_SAFE_CAPACITY};

pub const CEILING_RING_CAPACITY_BYTES: usize = 16_777_216;
pub const CEILING_CHECKPOINTS: usize = 16_384;
pub const CEILING_RESIZES: usize = 16_384;
pub const CEILING_VIEWERS: usize = 1_024;
pub const CEILING_TITLE_BYTES: usize = 4_096;
pub const CEILING_KEYBOARD_STACK_DEPTH: usize = 64;
pub const CEILING_INBOUND_PASTE_BYTES: usize = 16_777_216;
pub const MAX_VIEWER_ID_BYTES: usize = 128;

/// Explicit resource bounds for detached-session primitives (`DLIM-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DetachedLimits {
    pub ring_capacity_bytes: usize,
    pub max_checkpoints: usize,
    pub max_resizes: usize,
    pub max_viewers: usize,
    pub max_title_bytes: usize,
    pub max_keyboard_stack_depth: usize,
    pub max_inbound_paste_bytes: usize,
}

impl Default for DetachedLimits {
    fn default() -> Self {
        Self {
            ring_capacity_bytes: 65_536,
            max_checkpoints: 256,
            max_resizes: 256,
            max_viewers: 64,
            max_title_bytes: 256,
            max_keyboard_stack_depth: 16,
            max_inbound_paste_bytes: 1_048_576,
        }
    }
}

impl DetachedLimits {
    /// Validate that every limit is `>= 1` and `<=` its contract ceiling (`DLIM-01`).
    pub fn validate(&self) -> Result<(), DetachedError> {
        if self.ring_capacity_bytes == 0
            || self.ring_capacity_bytes > CEILING_RING_CAPACITY_BYTES
            || self.max_checkpoints == 0
            || self.max_checkpoints > CEILING_CHECKPOINTS
            || self.max_resizes == 0
            || self.max_resizes > CEILING_RESIZES
            || self.max_viewers == 0
            || self.max_viewers > CEILING_VIEWERS
            || self.max_title_bytes == 0
            || self.max_title_bytes > CEILING_TITLE_BYTES
            || self.max_keyboard_stack_depth == 0
            || self.max_keyboard_stack_depth > CEILING_KEYBOARD_STACK_DEPTH
            || self.max_inbound_paste_bytes == 0
            || self.max_inbound_paste_bytes > CEILING_INBOUND_PASTE_BYTES
        {
            return Err(DetachedError::InvalidLimits);
        }
        Ok(())
    }
}

/// Terminal dimensions (`RNG-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Dimensions {
    pub cols: u16,
    pub rows: u16,
}

impl Dimensions {
    pub fn new(cols: u16, rows: u16) -> Result<Self, DetachedError> {
        if cols == 0 || rows == 0 {
            return Err(DetachedError::InvalidDimensions);
        }
        Ok(Self { cols, rows })
    }
}

/// Slice 2 error codes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DetachedError {
    InvalidLimits,
    InvalidOrigin,
    InvalidClock,
    InvalidDimensions,
    InvalidViewerId,
    UnknownViewer,
    DuplicateViewer,
    ViewerLimitExceeded,
    InvalidTitle,
    BackwardClock,
    StreamFinished,
    OffsetOverflow {
        current_offset: u64,
        attempted_bytes: usize,
        max_offset: u64,
    },
}

impl DetachedError {
    pub const fn code(&self) -> &'static str {
        match self {
            DetachedError::InvalidLimits => "invalid_limits",
            DetachedError::InvalidOrigin => "invalid_origin",
            DetachedError::InvalidClock => "invalid_clock",
            DetachedError::InvalidDimensions => "invalid_dimensions",
            DetachedError::InvalidViewerId => "invalid_viewer_id",
            DetachedError::UnknownViewer => "unknown_viewer",
            DetachedError::DuplicateViewer => "duplicate_viewer",
            DetachedError::ViewerLimitExceeded => "viewer_limit_exceeded",
            DetachedError::InvalidTitle => "invalid_title",
            DetachedError::BackwardClock => "backward_clock",
            DetachedError::StreamFinished => "stream_finished",
            DetachedError::OffsetOverflow { .. } => "offset_overflow",
        }
    }
}

impl fmt::Display for DetachedError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.code())
    }
}

impl std::error::Error for DetachedError {}

/// Validate a clock/interval value against `MAX_SAFE_CAPACITY` (`DLIM-02`).
pub fn validate_clock(ms: u64) -> Result<u64, DetachedError> {
    if ms > MAX_SAFE_CAPACITY {
        return Err(DetachedError::InvalidClock);
    }
    Ok(ms)
}

/// Kitty keyboard flag stack state for one screen (`KBD-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KittyStack {
    Unknown {
        source_offset: Option<u64>,
    },
    Known {
        entries: Vec<u8>,
        overflowed: bool,
        source_offset: Option<u64>,
    },
}

impl KittyStack {
    /// Compare stack contents ignoring `source_offset` (`SNP-04`).
    pub fn content_eq(&self, other: &Self) -> bool {
        match (self, other) {
            (KittyStack::Unknown { .. }, KittyStack::Unknown { .. }) => true,
            (
                KittyStack::Known {
                    entries: a,
                    overflowed: oa,
                    ..
                },
                KittyStack::Known {
                    entries: b,
                    overflowed: ob,
                    ..
                },
            ) => a == b && oa == ob,
            _ => false,
        }
    }
}

/// Tri-state level for `modifyOtherKeys` (`KBD-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModifyOtherKeysValue {
    Unknown,
    Known(u8),
}

/// Observation for `modifyOtherKeys` (`KBD-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ModifyOtherKeys {
    pub value: ModifyOtherKeysValue,
    pub source_offset: Option<u64>,
}

/// Full keyboard protocol state (`KBD-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyboardState {
    pub main_stack: KittyStack,
    pub alt_stack: KittyStack,
    pub modify_other_keys: ModifyOtherKeys,
}

/// Bounded plain-text title update (`TTL-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TitleUpdate {
    pub text_bytes: Vec<u8>,
    pub truncated: bool,
    pub source_offset: u64,
}

impl TitleUpdate {
    /// Consecutive-duplicate equality (`TTL-02`: compares `text_bytes` and `truncated`).
    pub fn dup_eq(&self, other: &Self) -> bool {
        self.text_bytes == other.text_bytes && self.truncated == other.truncated
    }
}

/// Result of `on_title` or `tick` (`TTL-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TitleDelivery {
    pub delivered: Option<TitleUpdate>,
    pub next_due_ms: Option<u64>,
}

/// Inbound bracketed-paste splitter event (`INB-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InboundEvent {
    Keystrokes {
        range: ByteRange,
        bytes: Vec<u8>,
    },
    BracketedPaste {
        range: ByteRange,
        payload: Vec<u8>,
        had_nested_start: bool,
    },
    PasteOverflow {
        range: ByteRange,
    },
    UnmatchedPasteEnd {
        range: ByteRange,
    },
    IncompletePaste {
        range: ByteRange,
        overflowed: bool,
    },
}

/// Continuity status of a snapshot (`SNP-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Continuity {
    Complete,
    Gap,
    ResyncRequired,
    StaleGeneration,
}

impl Continuity {
    pub const fn as_str(self) -> &'static str {
        match self {
            Continuity::Complete => "complete",
            Continuity::Gap => "gap",
            Continuity::ResyncRequired => "resync_required",
            Continuity::StaleGeneration => "stale_generation",
        }
    }
}

/// Canonical repaint reasons in priority order (`SNP-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum RepaintReason {
    StaleGeneration = 1,
    NoProvenBoundary = 2,
    SizeMismatch = 3,
    HistoryGap = 4,
    AlternateScreen = 5,
    UnsupportedStateChange = 6,
}

impl RepaintReason {
    pub const fn as_str(self) -> &'static str {
        match self {
            RepaintReason::StaleGeneration => "stale_generation",
            RepaintReason::NoProvenBoundary => "no_proven_boundary",
            RepaintReason::SizeMismatch => "size_mismatch",
            RepaintReason::HistoryGap => "history_gap",
            RepaintReason::AlternateScreen => "alternate_screen",
            RepaintReason::UnsupportedStateChange => "unsupported_state_change",
        }
    }
}

/// Replay policy (`SNP-04`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReplayPolicy {
    pub strip_bidi: bool,
    pub invalid_utf8_mode: InvalidUtf8Mode,
}

impl Default for ReplayPolicy {
    fn default() -> Self {
        Self {
            strip_bidi: true,
            invalid_utf8_mode: InvalidUtf8Mode::Replace,
        }
    }
}

/// Canonical discard reasons for historical replay and handoff (`SNP-04`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ReplayDiscardReason {
    SuppressedQuery,
    SuppressedClipboard,
    SuppressedTitle,
    SuppressedBell,
    SuppressedC0,
    SuppressedC1,
    SuppressedBidi,
    SuppressedModeChange,
    SuppressedAlternateScreen,
    SuppressedControl,
    InvalidUtf8,
    IncompleteUtf8,
    IncompleteControl,
    ControlOverflow,
    ParamOverflow,
    MalformedControl,
}

impl ReplayDiscardReason {
    pub const fn as_str(self) -> &'static str {
        match self {
            ReplayDiscardReason::SuppressedQuery => "suppressed_query",
            ReplayDiscardReason::SuppressedClipboard => "suppressed_clipboard",
            ReplayDiscardReason::SuppressedTitle => "suppressed_title",
            ReplayDiscardReason::SuppressedBell => "suppressed_bell",
            ReplayDiscardReason::SuppressedC0 => "suppressed_c0",
            ReplayDiscardReason::SuppressedC1 => "suppressed_c1",
            ReplayDiscardReason::SuppressedBidi => "suppressed_bidi",
            ReplayDiscardReason::SuppressedModeChange => "suppressed_mode_change",
            ReplayDiscardReason::SuppressedAlternateScreen => "suppressed_alternate_screen",
            ReplayDiscardReason::SuppressedControl => "suppressed_control",
            ReplayDiscardReason::InvalidUtf8 => "invalid_utf8",
            ReplayDiscardReason::IncompleteUtf8 => "incomplete_utf8",
            ReplayDiscardReason::IncompleteControl => "incomplete_control",
            ReplayDiscardReason::ControlOverflow => "control_overflow",
            ReplayDiscardReason::ParamOverflow => "param_overflow",
            ReplayDiscardReason::MalformedControl => "malformed_control",
        }
    }
}

/// One discarded source span during replay or handoff.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReplayDiscardedRange {
    pub start: u64,
    pub end: u64,
    pub reason: ReplayDiscardReason,
}

/// Full result of `SessionRing::snapshot` (`SNP-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SnapshotResult {
    pub generation: u64,
    pub earliest_retained: u64,
    pub attach_offset: u64,
    pub continuity: Continuity,
    pub selected_interval: Option<ByteRange>,
    pub lost_interval: Option<ByteRange>,
    pub modes_at_start: Option<ModeState>,
    pub modes_at_end: ModeState,
    pub keyboard_at_start: Option<KeyboardState>,
    pub keyboard_at_end: KeyboardState,
    pub replay_bytes: Vec<u8>,
    pub reconciliation_bytes: Vec<u8>,
    pub next_cursor: u64,
    pub pending_suffix_start: Option<u64>,
    pub repaint_required: bool,
    pub repaint_reasons: Vec<RepaintReason>,
    pub discarded_ranges: Vec<ReplayDiscardedRange>,
    pub reason_counts: BTreeMap<ReplayDiscardReason, usize>,
}

/// Result of `filter_live_handoff` (`SNP-02`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HandoffResult {
    pub emit_bytes: Vec<u8>,
    pub reconciliation_bytes: Vec<u8>,
    pub repaint_required: bool,
    pub repaint_reasons: Vec<RepaintReason>,
    pub discarded_range: Option<ReplayDiscardedRange>,
    pub suppressed: bool,
}
