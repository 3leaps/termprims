// SPDX-License-Identifier: MIT OR Apache-2.0

//! Core types, limits, events, modes, and errors for `termprims`.

use std::fmt;

/// Maximum stream byte offset (`2^64 - 1`).
pub const MAX_OFFSET: u64 = u64::MAX;

/// Maximum safe capacity/clock value (`2^53 - 1`, IEEE 754 safe integer).
pub const MAX_SAFE_CAPACITY: u64 = 9_007_199_254_740_991;

/// Hard ceiling for `Limits::max_csi_params`.
pub const CEILING_CSI_PARAMS: usize = 64;
/// Hard ceiling for `Limits::max_csi_subparams`.
pub const CEILING_CSI_SUBPARAMS: usize = 64;
/// Hard ceiling for `Limits::max_intermediates`.
pub const CEILING_INTERMEDIATES: usize = 16;
/// Hard ceiling for `Limits::max_control_string_bytes`.
pub const CEILING_CONTROL_STRING_BYTES: usize = 65_536;
/// Hard ceiling for `Limits::max_paste_bytes`.
pub const CEILING_PASTE_BYTES: usize = 16_777_216;
/// Hard ceiling for `Limits::max_buffer_bytes`.
pub const CEILING_BUFFER_BYTES: usize = 67_108_864;

/// Explicit resource bounds required by every public entry point (`LIM-01`..`LIM-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub max_csi_params: usize,
    pub max_csi_subparams: usize,
    pub max_intermediates: usize,
    pub max_control_string_bytes: usize,
    pub max_paste_bytes: usize,
    pub max_buffer_bytes: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_csi_params: 16,
            max_csi_subparams: 16,
            max_intermediates: 4,
            max_control_string_bytes: 4_096,
            max_paste_bytes: 1_048_576,
            max_buffer_bytes: 16_777_216,
        }
    }
}

impl Limits {
    /// Validate that every field is `>= 1` and `<=` its contract ceiling (`LIM-03`).
    pub fn validate(&self) -> Result<(), Error> {
        if self.max_csi_params == 0
            || self.max_csi_params > CEILING_CSI_PARAMS
            || self.max_csi_subparams == 0
            || self.max_csi_subparams > CEILING_CSI_SUBPARAMS
            || self.max_intermediates == 0
            || self.max_intermediates > CEILING_INTERMEDIATES
            || self.max_control_string_bytes == 0
            || self.max_control_string_bytes > CEILING_CONTROL_STRING_BYTES
            || self.max_paste_bytes == 0
            || self.max_paste_bytes > CEILING_PASTE_BYTES
            || self.max_buffer_bytes == 0
            || self.max_buffer_bytes > CEILING_BUFFER_BYTES
        {
            return Err(Error::InvalidLimits);
        }
        Ok(())
    }
}

/// Contract error codes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    InvalidLimits,
    InvalidOrigin,
    StreamFinished,
    BufferOversize,
    OffsetOverflow {
        current_offset: u64,
        attempted_bytes: usize,
        max_offset: u64,
    },
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::InvalidLimits => write!(f, "invalid_limits"),
            Error::InvalidOrigin => write!(f, "invalid_origin"),
            Error::StreamFinished => write!(f, "stream_finished"),
            Error::BufferOversize => write!(f, "buffer_oversize"),
            Error::OffsetOverflow {
                current_offset,
                attempted_bytes,
                max_offset,
            } => write!(
                f,
                "offset_overflow(current={current_offset}, attempted={attempted_bytes}, max={max_offset})"
            ),
        }
    }
}

impl std::error::Error for Error {}

/// Zero-based half-open byte range `[start, end)` in the original stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct ByteRange {
    pub start: u64,
    pub end: u64,
}

impl ByteRange {
    #[inline]
    pub const fn new(start: u64, end: u64) -> Self {
        Self { start, end }
    }
}

/// C1 interpretation mode (`DEC-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum C1Mode {
    #[default]
    Utf8Only,
    Raw8BitC1,
}

/// Starting terminal mode knowledge (`MOD-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum InitialKnowledge {
    #[default]
    FreshTerminal,
    LateAttach,
}

/// Tagged tri-state for mode observations (`MOD-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TriState {
    Unknown,
    Known(bool),
}

/// Structured CSI/DCS parameter slot (`DEC-17`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParamSlot {
    pub value: Option<u16>,
    pub subparams: Vec<Option<u16>>,
}

/// Terminator kind for OSC strings (`DEC-09`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OscTerminator {
    Bel,
    St,
    C1St,
}

/// Terminator kind for DCS and SOS/PM/APC strings (`DEC-09`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StringTerminator {
    St,
    C1St,
}

/// Control string family (`DEC-16`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlStringKind {
    Sos,
    Pm,
    Apc,
}

/// Decoder diagnostic codes (`DEC-16`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiagnosticCode {
    InvalidUtf8,
    IncompleteUtf8,
    IncompleteControl,
    CancelledControl,
    ControlOverflow,
    ParamOverflow,
    MalformedControl,
}

/// Tracked Slice 1 modes in canonical table order (`MOD-01`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModeId {
    BracketedPaste,
    AlternateScreen,
    CursorVisible,
    FocusReporting,
    SyncOutput,
    MouseX10Normal,
    MouseButtonEvent,
    MouseAnyEvent,
    MouseSgr,
}

impl ModeId {
    /// Canonical table order from `MOD-01`.
    pub const ALL: [ModeId; 9] = [
        ModeId::BracketedPaste,
        ModeId::AlternateScreen,
        ModeId::CursorVisible,
        ModeId::FocusReporting,
        ModeId::SyncOutput,
        ModeId::MouseX10Normal,
        ModeId::MouseButtonEvent,
        ModeId::MouseAnyEvent,
        ModeId::MouseSgr,
    ];

    /// Fresh-terminal default for this mode (`MOD-01`).
    pub const fn fresh_default(self) -> bool {
        matches!(self, ModeId::CursorVisible)
    }
}

/// Observation for a single mode (`MOD-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ModeObservation {
    pub value: TriState,
    pub source_offset: Option<u64>,
}

/// Snapshot of all tracked Slice 1 modes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ModeState {
    pub bracketed_paste: ModeObservation,
    pub alternate_screen: ModeObservation,
    pub cursor_visible: ModeObservation,
    pub focus_reporting: ModeObservation,
    pub sync_output: ModeObservation,
    pub mouse_x10_normal: ModeObservation,
    pub mouse_button_event: ModeObservation,
    pub mouse_any_event: ModeObservation,
    pub mouse_sgr: ModeObservation,
}

impl ModeState {
    pub fn new(knowledge: InitialKnowledge) -> Self {
        let obs = |mode: ModeId| match knowledge {
            InitialKnowledge::FreshTerminal => ModeObservation {
                value: TriState::Known(mode.fresh_default()),
                source_offset: None,
            },
            InitialKnowledge::LateAttach => ModeObservation {
                value: TriState::Unknown,
                source_offset: None,
            },
        };
        Self {
            bracketed_paste: obs(ModeId::BracketedPaste),
            alternate_screen: obs(ModeId::AlternateScreen),
            cursor_visible: obs(ModeId::CursorVisible),
            focus_reporting: obs(ModeId::FocusReporting),
            sync_output: obs(ModeId::SyncOutput),
            mouse_x10_normal: obs(ModeId::MouseX10Normal),
            mouse_button_event: obs(ModeId::MouseButtonEvent),
            mouse_any_event: obs(ModeId::MouseAnyEvent),
            mouse_sgr: obs(ModeId::MouseSgr),
        }
    }

    pub fn get(&self, mode: ModeId) -> ModeObservation {
        match mode {
            ModeId::BracketedPaste => self.bracketed_paste,
            ModeId::AlternateScreen => self.alternate_screen,
            ModeId::CursorVisible => self.cursor_visible,
            ModeId::FocusReporting => self.focus_reporting,
            ModeId::SyncOutput => self.sync_output,
            ModeId::MouseX10Normal => self.mouse_x10_normal,
            ModeId::MouseButtonEvent => self.mouse_button_event,
            ModeId::MouseAnyEvent => self.mouse_any_event,
            ModeId::MouseSgr => self.mouse_sgr,
        }
    }

    pub fn get_mut(&mut self, mode: ModeId) -> &mut ModeObservation {
        match mode {
            ModeId::BracketedPaste => &mut self.bracketed_paste,
            ModeId::AlternateScreen => &mut self.alternate_screen,
            ModeId::CursorVisible => &mut self.cursor_visible,
            ModeId::FocusReporting => &mut self.focus_reporting,
            ModeId::SyncOutput => &mut self.sync_output,
            ModeId::MouseX10Normal => &mut self.mouse_x10_normal,
            ModeId::MouseButtonEvent => &mut self.mouse_button_event,
            ModeId::MouseAnyEvent => &mut self.mouse_any_event,
            ModeId::MouseSgr => &mut self.mouse_sgr,
        }
    }
}

/// Source of a `mode_change` event (`MOD-03`, `MOD-06`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModeChangeSource {
    DecPrivate,
    Reset,
}

/// Typed terminal query variants (`QRY-01`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum QueryKind {
    Da1,
    Da2,
    Da3,
    DsrStatus,
    DsrCpr,
    Decxcpr,
    Decrqm {
        private: bool,
        param: u16,
    },
    Xtversion,
    KittyKeyboardQuery,
    OscColorQuery {
        osc_code: u16,
        color_index: Option<u16>,
    },
    OscClipboardQuery {
        selection: Vec<u8>,
    },
    Xtgettcap {
        payload: Vec<u8>,
    },
    Decrqss {
        payload: Vec<u8>,
    },
    WindowOpsQuery {
        op: u16,
    },
}

/// Canonical stream event (`DEC-16`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Text {
        range: ByteRange,
        bytes: Vec<u8>,
    },
    C0 {
        range: ByteRange,
        byte: u8,
    },
    C1Scalar {
        range: ByteRange,
        codepoint: u8,
    },
    C1Raw {
        range: ByteRange,
        byte: u8,
    },
    Esc {
        range: ByteRange,
        intermediates: Vec<u8>,
        final_byte: u8,
        had_embedded_c0_or_del: bool,
    },
    Csi {
        range: ByteRange,
        private_marker: Option<u8>,
        params: Vec<ParamSlot>,
        intermediates: Vec<u8>,
        final_byte: u8,
        had_embedded_c0_or_del: bool,
    },
    Osc {
        range: ByteRange,
        code: Option<u16>,
        payload: Vec<u8>,
        terminator: OscTerminator,
    },
    Dcs {
        range: ByteRange,
        private_marker: Option<u8>,
        params: Vec<ParamSlot>,
        intermediates: Vec<u8>,
        final_byte: u8,
        payload: Vec<u8>,
        terminator: StringTerminator,
        had_embedded_c0_or_del: bool,
    },
    ControlString {
        range: ByteRange,
        kind: ControlStringKind,
        payload: Vec<u8>,
        terminator: StringTerminator,
    },
    Query {
        range: ByteRange,
        kind: QueryKind,
    },
    ModeChange {
        range: ByteRange,
        mode: ModeId,
        previous: TriState,
        value: TriState,
        source: ModeChangeSource,
    },
    Diagnostic {
        range: ByteRange,
        code: DiagnosticCode,
    },
}
