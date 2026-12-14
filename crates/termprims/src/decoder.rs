// SPDX-License-Identifier: MIT OR Apache-2.0

//! Incremental UTF-8-aware terminal stream decoder (`DEC-01`..`DEC-17`, `CNT-02`..`CNT-05`).

use crate::types::{
    ByteRange, C1Mode, ControlStringKind, DiagnosticCode, Error, Event, Limits, OscTerminator,
    ParamSlot, StringTerminator, MAX_OFFSET,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Ground,
    Utf8Pending,
    Escape,
    EscapeIntermediate,
    CsiEntry,
    CsiParam,
    CsiIntermediate,
    CsiIgnore,
    OscString,
    OscEsc,
    OscDiscard,
    OscDiscardEsc,
    DcsEntry,
    DcsParam,
    DcsIntermediate,
    DcsPassthrough,
    DcsEsc,
    DcsDiscard,
    DcsDiscardEsc,
    DcsIgnore,
    DcsIgnoreEsc,
    SosPmApcString,
    SosPmApcEsc,
    SosPmApcDiscard,
    SosPmApcDiscardEsc,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IgnoreCause {
    ParamOverflow,
    MalformedControl,
}

impl IgnoreCause {
    fn to_diagnostic(self) -> DiagnosticCode {
        match self {
            IgnoreCause::ParamOverflow => DiagnosticCode::ParamOverflow,
            IgnoreCause::MalformedControl => DiagnosticCode::MalformedControl,
        }
    }
}

/// Incremental terminal byte-stream decoder with checked `u64` offsets and bounded state.
#[derive(Debug, Clone)]
pub struct StreamDecoder {
    limits: Limits,
    c1_mode: C1Mode,
    state: State,
    offset: u64,
    finished: bool,

    // UTF-8 pending state
    utf8_buf: [u8; 4],
    utf8_len: usize,
    utf8_expected: usize,
    utf8_start: u64,

    // Active control sequence state
    seq_start: u64,
    esc_pos: u64,
    private_marker: Option<u8>,
    params: Vec<ParamSlot>,
    in_subparam: bool,
    intermediates: Vec<u8>,
    dcs_final: u8,
    payload: Vec<u8>,
    control_string_kind: ControlStringKind,
    had_embedded_c0_or_del: bool,
    ignore_cause: Option<IgnoreCause>,
}

impl StreamDecoder {
    /// Create a new decoder at byte offset `0`.
    pub fn new(c1_mode: C1Mode, limits: Limits) -> Result<Self, Error> {
        Self::with_origin(0, c1_mode, limits)
    }

    /// Create a new decoder at an explicit `initial_offset` (`CNT-05`).
    pub fn with_origin(
        initial_offset: u64,
        c1_mode: C1Mode,
        limits: Limits,
    ) -> Result<Self, Error> {
        limits.validate()?;
        Ok(Self {
            limits,
            c1_mode,
            state: State::Ground,
            offset: initial_offset,
            finished: false,
            utf8_buf: [0; 4],
            utf8_len: 0,
            utf8_expected: 0,
            utf8_start: 0,
            seq_start: 0,
            esc_pos: 0,
            private_marker: None,
            params: Vec::new(),
            in_subparam: false,
            intermediates: Vec::new(),
            dcs_final: 0,
            payload: Vec::new(),
            control_string_kind: ControlStringKind::Sos,
            had_embedded_c0_or_del: false,
            ignore_cause: None,
        })
    }

    /// Current consumed stream byte offset.
    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// Whether `finish()` has been called.
    pub fn is_finished(&self) -> bool {
        self.finished
    }

    /// Configured limits.
    pub fn limits(&self) -> Limits {
        self.limits
    }

    /// Whether the decoder is currently in `State::Ground`.
    pub fn is_ground(&self) -> bool {
        self.state == State::Ground
    }

    /// Start offset of the currently pending unfinished unit, if not in `State::Ground`.
    pub fn pending_start(&self) -> Option<u64> {
        match self.state {
            State::Ground => None,
            State::Utf8Pending => Some(self.utf8_start),
            _ => Some(self.seq_start),
        }
    }

    /// Reset parser to `ground` without emitting an incomplete diagnostic (`MOD-05`).
    pub fn mark_gap(&mut self) {
        self.clear_seq();
        self.utf8_len = 0;
        self.utf8_expected = 0;
        self.state = State::Ground;
    }

    /// Feed a chunk of bytes into the decoder (`DEC-13`, `DEC-14`, `CNT-04`).
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<Event>, Error> {
        if self.finished {
            return Err(Error::StreamFinished);
        }
        if chunk.is_empty() {
            return Ok(Vec::new());
        }
        let chunk_len_u64 = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
        if chunk_len_u64 > MAX_OFFSET - self.offset {
            return Err(Error::OffsetOverflow {
                current_offset: self.offset,
                attempted_bytes: chunk.len(),
                max_offset: MAX_OFFSET,
            });
        }

        let mut events = Vec::new();
        for &b in chunk {
            let pos = self.offset;
            self.offset += 1;
            self.step(pos, b, &mut events);
        }
        Ok(events)
    }

    /// Signal explicit end-of-stream (`DEC-15`). Idempotent on repeated calls.
    pub fn finish(&mut self) -> Vec<Event> {
        if self.finished {
            return Vec::new();
        }
        self.finished = true;
        let mut events = Vec::new();
        let eof = self.offset;
        match self.state {
            State::Ground => {}
            State::Utf8Pending => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.utf8_start, eof),
                    code: DiagnosticCode::IncompleteUtf8,
                });
                self.utf8_len = 0;
                self.utf8_expected = 0;
                self.state = State::Ground;
            }
            State::OscDiscard
            | State::OscDiscardEsc
            | State::DcsDiscard
            | State::DcsDiscardEsc
            | State::SosPmApcDiscard
            | State::SosPmApcDiscardEsc => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, eof),
                    code: DiagnosticCode::ControlOverflow,
                });
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, eof),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            State::CsiIgnore | State::DcsIgnore | State::DcsIgnoreEsc => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, eof),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, eof),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            State::EscapeIntermediate => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, eof),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, eof),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            State::Escape
            | State::CsiEntry
            | State::CsiParam
            | State::CsiIntermediate
            | State::OscString
            | State::OscEsc
            | State::DcsEntry
            | State::DcsParam
            | State::DcsIntermediate
            | State::DcsPassthrough
            | State::DcsEsc
            | State::SosPmApcString
            | State::SosPmApcEsc => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, eof),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
        }
        events
    }

    fn clear_seq(&mut self) {
        self.private_marker = None;
        self.params.clear();
        self.in_subparam = false;
        self.intermediates.clear();
        self.dcs_final = 0;
        self.payload.clear();
        self.had_embedded_c0_or_del = false;
        self.ignore_cause = None;
    }

    fn begin_seq(&mut self, pos: u64, next: State) {
        self.clear_seq();
        self.seq_start = pos;
        self.state = next;
    }

    fn push_text(events: &mut Vec<Event>, range: ByteRange, bytes: &[u8]) {
        if let Some(Event::Text {
            range: prev_range,
            bytes: prev_bytes,
        }) = events.last_mut()
        {
            if prev_range.end == range.start {
                prev_range.end = range.end;
                prev_bytes.extend_from_slice(bytes);
                return;
            }
        }
        events.push(Event::Text {
            range,
            bytes: bytes.to_vec(),
        });
    }

    fn step(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        match self.state {
            State::Ground => self.step_ground(pos, b, events),
            State::Utf8Pending => self.step_utf8_pending(pos, b, events),
            State::Escape => self.step_escape(pos, b, events),
            State::EscapeIntermediate => self.step_escape_intermediate(pos, b, events),
            State::CsiEntry => self.step_csi_entry(pos, b, events),
            State::CsiParam => self.step_csi_param(pos, b, events),
            State::CsiIntermediate => self.step_csi_intermediate(pos, b, events),
            State::CsiIgnore => self.step_csi_ignore(pos, b, events),
            State::OscString => self.step_osc_string(pos, b, events),
            State::OscEsc => self.step_osc_esc(pos, b, events),
            State::OscDiscard => self.step_osc_discard(pos, b, events),
            State::OscDiscardEsc => self.step_osc_discard_esc(pos, b, events),
            State::DcsEntry => self.step_dcs_entry(pos, b, events),
            State::DcsParam => self.step_dcs_param(pos, b, events),
            State::DcsIntermediate => self.step_dcs_intermediate(pos, b, events),
            State::DcsPassthrough => self.step_dcs_passthrough(pos, b, events),
            State::DcsEsc => self.step_dcs_esc(pos, b, events),
            State::DcsDiscard => self.step_dcs_discard(pos, b, events),
            State::DcsDiscardEsc => self.step_dcs_discard_esc(pos, b, events),
            State::DcsIgnore => self.step_dcs_ignore(pos, b, events),
            State::DcsIgnoreEsc => self.step_dcs_ignore_esc(pos, b, events),
            State::SosPmApcString => self.step_sos_pm_apc_string(pos, b, events),
            State::SosPmApcEsc => self.step_sos_pm_apc_esc(pos, b, events),
            State::SosPmApcDiscard => self.step_sos_pm_apc_discard(pos, b, events),
            State::SosPmApcDiscardEsc => self.step_sos_pm_apc_discard_esc(pos, b, events),
        }
    }

    fn step_ground(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        match b {
            0x20..=0x7E => Self::push_text(events, ByteRange::new(pos, pos + 1), &[b]),
            0x1B => self.begin_seq(pos, State::Escape),
            0x00..=0x1A | 0x1C..=0x1F | 0x7F => {
                events.push(Event::C0 {
                    range: ByteRange::new(pos, pos + 1),
                    byte: b,
                });
            }
            0xC2..=0xDF => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 2;
                self.utf8_start = pos;
                self.state = State::Utf8Pending;
            }
            0xE0..=0xEF => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 3;
                self.utf8_start = pos;
                self.state = State::Utf8Pending;
            }
            0xF0..=0xF4 => {
                self.utf8_buf[0] = b;
                self.utf8_len = 1;
                self.utf8_expected = 4;
                self.utf8_start = pos;
                self.state = State::Utf8Pending;
            }
            0x80..=0x9F => match self.c1_mode {
                C1Mode::Utf8Only => {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(pos, pos + 1),
                        code: DiagnosticCode::InvalidUtf8,
                    });
                }
                C1Mode::Raw8BitC1 => match b {
                    0x9B => self.begin_seq(pos, State::CsiEntry),
                    0x9D => self.begin_seq(pos, State::OscString),
                    0x90 => self.begin_seq(pos, State::DcsEntry),
                    0x98 => {
                        self.begin_seq(pos, State::SosPmApcString);
                        self.control_string_kind = ControlStringKind::Sos;
                    }
                    0x9E => {
                        self.begin_seq(pos, State::SosPmApcString);
                        self.control_string_kind = ControlStringKind::Pm;
                    }
                    0x9F => {
                        self.begin_seq(pos, State::SosPmApcString);
                        self.control_string_kind = ControlStringKind::Apc;
                    }
                    _ => {
                        events.push(Event::C1Raw {
                            range: ByteRange::new(pos, pos + 1),
                            byte: b,
                        });
                    }
                },
            },
            0xA0..=0xC1 | 0xF5..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(pos, pos + 1),
                    code: DiagnosticCode::InvalidUtf8,
                });
            }
        }
    }

    fn is_valid_utf8_cont(&self, b: u8) -> bool {
        if self.utf8_len == 1 {
            match self.utf8_buf[0] {
                0xE0 => (0xA0..=0xBF).contains(&b),
                0xED => (0x80..=0x9F).contains(&b),
                0xF0 => (0x90..=0xBF).contains(&b),
                0xF4 => (0x80..=0x8F).contains(&b),
                _ => (0x80..=0xBF).contains(&b),
            }
        } else {
            (0x80..=0xBF).contains(&b)
        }
    }

    fn step_utf8_pending(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if self.is_valid_utf8_cont(b) {
            self.utf8_buf[self.utf8_len] = b;
            self.utf8_len += 1;
            if self.utf8_len == self.utf8_expected {
                let start = self.utf8_start;
                let len = self.utf8_len;
                let buf = self.utf8_buf;
                self.utf8_len = 0;
                self.utf8_expected = 0;
                self.state = State::Ground;
                // Check for UTF-8 C1 scalar U+0080..=U+009F (\xC2\x80..\xC2\x9F)
                if len == 2 && buf[0] == 0xC2 && (0x80..=0x9F).contains(&buf[1]) {
                    events.push(Event::C1Scalar {
                        range: ByteRange::new(start, pos + 1),
                        codepoint: buf[1],
                    });
                } else {
                    Self::push_text(events, ByteRange::new(start, pos + 1), &buf[..len]);
                }
            }
        } else {
            let start = self.utf8_start;
            self.utf8_len = 0;
            self.utf8_expected = 0;
            self.state = State::Ground;
            events.push(Event::Diagnostic {
                range: ByteRange::new(start, pos),
                code: DiagnosticCode::InvalidUtf8,
            });
            self.step_ground(pos, b, events);
        }
    }

    #[inline]
    fn is_c0_exec(b: u8) -> bool {
        matches!(b, 0x00..=0x17 | 0x19 | 0x1C..=0x1F)
    }

    fn push_param_byte(&mut self, b: u8) -> bool {
        let next_slots = if b == b';' {
            if self.params.is_empty() {
                2
            } else {
                self.params.len() + 1
            }
        } else if self.params.is_empty() {
            1
        } else {
            self.params.len()
        };

        let cur_subparams = self.params.last().map_or(0, |s| s.subparams.len());
        let next_subparams = if b == b':' {
            cur_subparams + 1
        } else if b == b';' {
            0
        } else {
            cur_subparams
        };

        if next_slots > self.limits.max_csi_params || next_subparams > self.limits.max_csi_subparams
        {
            return false;
        }

        match b {
            b';' => {
                if self.params.is_empty() {
                    self.params.push(ParamSlot {
                        value: None,
                        subparams: Vec::new(),
                    });
                }
                self.params.push(ParamSlot {
                    value: None,
                    subparams: Vec::new(),
                });
                self.in_subparam = false;
            }
            b':' => {
                if self.params.is_empty() {
                    self.params.push(ParamSlot {
                        value: None,
                        subparams: Vec::new(),
                    });
                }
                if let Some(slot) = self.params.last_mut() {
                    slot.subparams.push(None);
                }
                self.in_subparam = true;
            }
            b'0'..=b'9' => {
                let digit = u16::from(b - b'0');
                if self.params.is_empty() {
                    self.params.push(ParamSlot {
                        value: Some(digit),
                        subparams: Vec::new(),
                    });
                    self.in_subparam = false;
                } else if let Some(slot) = self.params.last_mut() {
                    if self.in_subparam {
                        if let Some(sub) = slot.subparams.last_mut() {
                            let cur = sub.unwrap_or(0);
                            *sub = Some(cur.saturating_mul(10).saturating_add(digit));
                        }
                    } else {
                        let cur = slot.value.unwrap_or(0);
                        slot.value = Some(cur.saturating_mul(10).saturating_add(digit));
                    }
                }
            }
            _ => unreachable!(),
        }
        true
    }

    fn step_escape(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => {
                self.had_embedded_c0_or_del = true;
            }
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                }
                self.state = State::EscapeIntermediate;
            }
            0x5B => self.state = State::CsiEntry,
            0x5D => self.state = State::OscString,
            0x50 => self.state = State::DcsEntry,
            0x58 => {
                self.control_string_kind = ControlStringKind::Sos;
                self.state = State::SosPmApcString;
            }
            0x5E => {
                self.control_string_kind = ControlStringKind::Pm;
                self.state = State::SosPmApcString;
            }
            0x5F => {
                self.control_string_kind = ControlStringKind::Apc;
                self.state = State::SosPmApcString;
            }
            0x30..=0x7E => {
                let ev = Event::Esc {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    intermediates: Vec::new(),
                    final_byte: b,
                    had_embedded_c0_or_del: self.had_embedded_c0_or_del,
                };
                self.clear_seq();
                self.state = State::Ground;
                events.push(ev);
            }
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_escape_intermediate(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => {
                self.had_embedded_c0_or_del = true;
            }
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, pos),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x20..=0x2F => {
                if self.ignore_cause.is_none()
                    && self.intermediates.len() < self.limits.max_intermediates
                {
                    self.intermediates.push(b);
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                }
            }
            0x30..=0x7E => {
                let range = ByteRange::new(self.seq_start, pos + 1);
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range,
                        code: cause.to_diagnostic(),
                    });
                } else {
                    events.push(Event::Esc {
                        range,
                        intermediates: std::mem::take(&mut self.intermediates),
                        final_byte: b,
                        had_embedded_c0_or_del: self.had_embedded_c0_or_del,
                    });
                }
                self.clear_seq();
                self.state = State::Ground;
            }
            0x80..=0xFF => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, pos),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_csi_entry(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x3C..=0x3F => {
                self.private_marker = Some(b);
                self.state = State::CsiParam;
            }
            0x30..=0x3B => {
                if self.push_param_byte(b) {
                    self.state = State::CsiParam;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::CsiIgnore;
                }
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                    self.state = State::CsiIntermediate;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::CsiIgnore;
                }
            }
            0x40..=0x7E => self.emit_csi(pos, b, events),
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_csi_param(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x30..=0x3B => {
                if !self.push_param_byte(b) {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::CsiIgnore;
                }
            }
            0x3C..=0x3F => {
                self.ignore_cause = Some(IgnoreCause::MalformedControl);
                self.state = State::CsiIgnore;
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                    self.state = State::CsiIntermediate;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::CsiIgnore;
                }
            }
            0x40..=0x7E => self.emit_csi(pos, b, events),
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_csi_intermediate(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::CsiIgnore;
                }
            }
            0x30..=0x3F => {
                self.ignore_cause = Some(IgnoreCause::MalformedControl);
                self.state = State::CsiIgnore;
            }
            0x40..=0x7E => self.emit_csi(pos, b, events),
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_csi_ignore(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, pos),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x20..=0x3F => {}
            0x40..=0x7E => {
                let code = self
                    .ignore_cause
                    .unwrap_or(IgnoreCause::MalformedControl)
                    .to_diagnostic();
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x80..=0xFF => {
                if let Some(cause) = self.ignore_cause {
                    events.push(Event::Diagnostic {
                        range: ByteRange::new(self.seq_start, pos),
                        code: cause.to_diagnostic(),
                    });
                }
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn emit_csi(&mut self, pos: u64, final_byte: u8, events: &mut Vec<Event>) {
        let ev = Event::Csi {
            range: ByteRange::new(self.seq_start, pos + 1),
            private_marker: self.private_marker,
            params: std::mem::take(&mut self.params),
            intermediates: std::mem::take(&mut self.intermediates),
            final_byte,
            had_embedded_c0_or_del: self.had_embedded_c0_or_del,
        };
        self.clear_seq();
        self.state = State::Ground;
        events.push(ev);
    }

    fn parse_osc_code_and_payload(body: Vec<u8>) -> (Option<u16>, Vec<u8>) {
        let semi = body.iter().position(|&x| x == b';');
        let head = match semi {
            Some(idx) => &body[..idx],
            None => &body[..],
        };
        if !head.is_empty() && head.iter().all(|b| b.is_ascii_digit()) {
            let mut val: u32 = 0;
            let mut overflow = false;
            for &d in head {
                val = val * 10 + u32::from(d - b'0');
                if val > u32::from(u16::MAX) {
                    overflow = true;
                    break;
                }
            }
            if !overflow {
                let payload = match semi {
                    Some(idx) => body[idx + 1..].to_vec(),
                    None => Vec::new(),
                };
                return (Some(val as u16), payload);
            }
        }
        (None, body)
    }

    fn emit_osc(&mut self, pos: u64, terminator: OscTerminator, events: &mut Vec<Event>) {
        let body = std::mem::take(&mut self.payload);
        let (code, payload) = Self::parse_osc_code_and_payload(body);
        events.push(Event::Osc {
            range: ByteRange::new(self.seq_start, pos + 1),
            code,
            payload,
            terminator,
        });
        self.clear_seq();
        self.state = State::Ground;
    }

    fn step_osc_string(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x07 {
            self.emit_osc(pos, OscTerminator::Bel, events);
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::OscEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            self.emit_osc(pos, OscTerminator::C1St, events);
        } else if self.payload.len() < self.limits.max_control_string_bytes {
            self.payload.push(b);
        } else {
            self.payload.clear();
            self.state = State::OscDiscard;
        }
    }

    fn step_osc_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x5C {
            self.emit_osc(pos, OscTerminator::St, events);
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(esc_pos, pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(pos, State::Escape);
        } else {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(esc_pos, State::Escape);
            self.step_escape(pos, b, events);
        }
    }

    fn step_osc_discard(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x07 || (b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1) {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::ControlOverflow,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::OscDiscardEsc;
        }
    }

    fn step_osc_discard_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        self.step_string_discard_esc(pos, b, DiagnosticCode::ControlOverflow, events);
    }

    fn step_string_discard_esc(
        &mut self,
        pos: u64,
        b: u8,
        cause: DiagnosticCode,
        events: &mut Vec<Event>,
    ) {
        if b == 0x5C {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: cause,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: cause,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(esc_pos, pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(pos, State::Escape);
        } else {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: cause,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(esc_pos, State::Escape);
            self.step_escape(pos, b, events);
        }
    }

    fn step_dcs_entry(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x3C..=0x3F => {
                self.private_marker = Some(b);
                self.state = State::DcsParam;
            }
            0x30..=0x3B => {
                if self.push_param_byte(b) {
                    self.state = State::DcsParam;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::DcsIgnore;
                }
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                    self.state = State::DcsIntermediate;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::DcsIgnore;
                }
            }
            0x40..=0x7E => {
                self.dcs_final = b;
                self.state = State::DcsPassthrough;
            }
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_dcs_param(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x30..=0x3B => {
                if !self.push_param_byte(b) {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::DcsIgnore;
                }
            }
            0x3C..=0x3F => {
                self.ignore_cause = Some(IgnoreCause::MalformedControl);
                self.state = State::DcsIgnore;
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                    self.state = State::DcsIntermediate;
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::DcsIgnore;
                }
            }
            0x40..=0x7E => {
                self.dcs_final = b;
                self.state = State::DcsPassthrough;
            }
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn step_dcs_intermediate(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if Self::is_c0_exec(b) {
            self.had_embedded_c0_or_del = true;
            events.push(Event::C0 {
                range: ByteRange::new(pos, pos + 1),
                byte: b,
            });
            return;
        }
        match b {
            0x7F => self.had_embedded_c0_or_del = true,
            0x18 | 0x1A => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos + 1),
                    code: DiagnosticCode::CancelledControl,
                });
                self.clear_seq();
                self.state = State::Ground;
            }
            0x1B => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.begin_seq(pos, State::Escape);
            }
            0x20..=0x2F => {
                if self.intermediates.len() < self.limits.max_intermediates {
                    self.intermediates.push(b);
                } else {
                    self.ignore_cause = Some(IgnoreCause::ParamOverflow);
                    self.state = State::DcsIgnore;
                }
            }
            0x30..=0x3F => {
                self.ignore_cause = Some(IgnoreCause::MalformedControl);
                self.state = State::DcsIgnore;
            }
            0x40..=0x7E => {
                self.dcs_final = b;
                self.state = State::DcsPassthrough;
            }
            0x80..=0xFF => {
                events.push(Event::Diagnostic {
                    range: ByteRange::new(self.seq_start, pos),
                    code: DiagnosticCode::IncompleteControl,
                });
                self.clear_seq();
                self.state = State::Ground;
                self.step_ground(pos, b, events);
            }
            _ => unreachable!(),
        }
    }

    fn emit_dcs(&mut self, pos: u64, terminator: StringTerminator, events: &mut Vec<Event>) {
        let ev = Event::Dcs {
            range: ByteRange::new(self.seq_start, pos + 1),
            private_marker: self.private_marker,
            params: std::mem::take(&mut self.params),
            intermediates: std::mem::take(&mut self.intermediates),
            final_byte: self.dcs_final,
            payload: std::mem::take(&mut self.payload),
            terminator,
            had_embedded_c0_or_del: self.had_embedded_c0_or_del,
        };
        self.clear_seq();
        self.state = State::Ground;
        events.push(ev);
    }

    fn step_dcs_passthrough(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::DcsEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            self.emit_dcs(pos, StringTerminator::C1St, events);
        } else if self.payload.len() < self.limits.max_control_string_bytes {
            self.payload.push(b);
        } else {
            self.payload.clear();
            self.state = State::DcsDiscard;
        }
    }

    fn step_dcs_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x5C {
            self.emit_dcs(pos, StringTerminator::St, events);
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(esc_pos, pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(pos, State::Escape);
        } else {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(esc_pos, State::Escape);
            self.step_escape(pos, b, events);
        }
    }

    fn step_dcs_discard(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::DcsDiscardEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::ControlOverflow,
            });
            self.clear_seq();
            self.state = State::Ground;
        }
    }

    fn step_dcs_discard_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        self.step_string_discard_esc(pos, b, DiagnosticCode::ControlOverflow, events);
    }

    fn step_dcs_ignore(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::DcsIgnoreEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            let cause = self
                .ignore_cause
                .unwrap_or(IgnoreCause::MalformedControl)
                .to_diagnostic();
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: cause,
            });
            self.clear_seq();
            self.state = State::Ground;
        }
    }

    fn step_dcs_ignore_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        let cause = self
            .ignore_cause
            .unwrap_or(IgnoreCause::MalformedControl)
            .to_diagnostic();
        self.step_string_discard_esc(pos, b, cause, events);
    }

    fn emit_control_string(
        &mut self,
        pos: u64,
        terminator: StringTerminator,
        events: &mut Vec<Event>,
    ) {
        let ev = Event::ControlString {
            range: ByteRange::new(self.seq_start, pos + 1),
            kind: self.control_string_kind,
            payload: std::mem::take(&mut self.payload),
            terminator,
        };
        self.clear_seq();
        self.state = State::Ground;
        events.push(ev);
    }

    fn step_sos_pm_apc_string(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::SosPmApcEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            self.emit_control_string(pos, StringTerminator::C1St, events);
        } else if self.payload.len() < self.limits.max_control_string_bytes {
            self.payload.push(b);
        } else {
            self.payload.clear();
            self.state = State::SosPmApcDiscard;
        }
    }

    fn step_sos_pm_apc_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x5C {
            self.emit_control_string(pos, StringTerminator::St, events);
        } else if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            events.push(Event::Diagnostic {
                range: ByteRange::new(esc_pos, pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(pos, State::Escape);
        } else {
            let esc_pos = self.esc_pos;
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, esc_pos),
                code: DiagnosticCode::IncompleteControl,
            });
            self.begin_seq(esc_pos, State::Escape);
            self.step_escape(pos, b, events);
        }
    }

    fn step_sos_pm_apc_discard(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        if b == 0x18 || b == 0x1A {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::CancelledControl,
            });
            self.clear_seq();
            self.state = State::Ground;
        } else if b == 0x1B {
            self.esc_pos = pos;
            self.state = State::SosPmApcDiscardEsc;
        } else if b == 0x9C && self.c1_mode == C1Mode::Raw8BitC1 {
            events.push(Event::Diagnostic {
                range: ByteRange::new(self.seq_start, pos + 1),
                code: DiagnosticCode::ControlOverflow,
            });
            self.clear_seq();
            self.state = State::Ground;
        }
    }

    fn step_sos_pm_apc_discard_esc(&mut self, pos: u64, b: u8, events: &mut Vec<Event>) {
        self.step_string_discard_esc(pos, b, DiagnosticCode::ControlOverflow, events);
    }
}
