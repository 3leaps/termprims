// SPDX-License-Identifier: MIT OR Apache-2.0

//! Stream observer combining `StreamDecoder`, exact `QRY-01` query
//! classification, and `MOD-01`..`MOD-06` mode tracking.

use crate::decoder::StreamDecoder;
use crate::types::{
    ByteRange, C1Mode, Error, Event, InitialKnowledge, Limits, ModeChangeSource, ModeId, ModeState,
    ParamSlot, QueryKind, TriState,
};

/// Incremental stream observer with typed query classification and mode tracking.
#[derive(Debug, Clone)]
pub struct StreamObserver {
    decoder: StreamDecoder,
    observe_modes: bool,
    modes: ModeState,
}

impl StreamObserver {
    /// Create a new stream observer at offset `0`.
    pub fn new(
        c1_mode: C1Mode,
        knowledge: InitialKnowledge,
        observe_modes: bool,
        limits: Limits,
    ) -> Result<Self, Error> {
        Self::with_origin(0, c1_mode, knowledge, observe_modes, limits)
    }

    /// Create a new stream observer at an explicit `initial_offset` (`CNT-05`).
    pub fn with_origin(
        initial_offset: u64,
        c1_mode: C1Mode,
        knowledge: InitialKnowledge,
        observe_modes: bool,
        limits: Limits,
    ) -> Result<Self, Error> {
        let decoder = StreamDecoder::with_origin(initial_offset, c1_mode, limits)?;
        Ok(Self {
            decoder,
            observe_modes,
            modes: ModeState::new(knowledge),
        })
    }

    /// Create an observer starting from an explicit ground-state `ModeState`.
    pub(crate) fn from_ground_state(
        initial_offset: u64,
        c1_mode: C1Mode,
        modes: ModeState,
        observe_modes: bool,
        limits: Limits,
    ) -> Result<Self, Error> {
        let decoder = StreamDecoder::with_origin(initial_offset, c1_mode, limits)?;
        Ok(Self {
            decoder,
            observe_modes,
            modes,
        })
    }

    /// Whether the underlying decoder is in `State::Ground`.
    pub fn is_ground(&self) -> bool {
        self.decoder.is_ground()
    }

    /// Start offset of the currently pending unfinished unit, if any.
    pub fn pending_start(&self) -> Option<u64> {
        self.decoder.pending_start()
    }

    /// Current consumed stream byte offset.
    pub fn offset(&self) -> u64 {
        self.decoder.offset()
    }

    /// Whether `finish()` has been called.
    pub fn is_finished(&self) -> bool {
        self.decoder.is_finished()
    }

    /// Whether mode observation is enabled.
    pub fn observes_modes(&self) -> bool {
        self.observe_modes
    }

    /// Current mode state snapshot.
    pub fn modes(&self) -> ModeState {
        self.modes
    }

    /// Mark an ingestion gap at the current stream offset (`MOD-05`).
    pub fn mark_gap(&mut self) {
        self.decoder.mark_gap();
        if self.observe_modes {
            let offset = self.decoder.offset();
            for mode in ModeId::ALL {
                let obs = self.modes.get_mut(mode);
                obs.value = TriState::Unknown;
                obs.source_offset = Some(offset);
            }
        }
    }

    /// Feed a chunk of bytes and return classified events.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<Event>, Error> {
        let raw = self.decoder.feed(chunk)?;
        Ok(self.process_events(raw))
    }

    /// Signal explicit end-of-stream (`DEC-15`).
    pub fn finish(&mut self) -> Vec<Event> {
        let raw = self.decoder.finish();
        self.process_events(raw)
    }

    fn process_events(&mut self, raw: Vec<Event>) -> Vec<Event> {
        let mut out = Vec::with_capacity(raw.len());
        for ev in raw {
            match ev {
                Event::Csi {
                    range,
                    private_marker,
                    params,
                    intermediates,
                    final_byte,
                    had_embedded_c0_or_del,
                } => {
                    if let Some(kind) = classify_csi_query(
                        private_marker,
                        &params,
                        &intermediates,
                        final_byte,
                        had_embedded_c0_or_del,
                    ) {
                        out.push(Event::Query { range, kind });
                        continue;
                    }
                    let mut mode_events = Vec::new();
                    if self.observe_modes && !had_embedded_c0_or_del {
                        if private_marker == Some(b'?')
                            && intermediates.is_empty()
                            && (final_byte == b'h' || final_byte == b'l')
                        {
                            let enable = final_byte == b'h';
                            self.apply_dec_private(range, &params, enable, &mut mode_events);
                        } else if private_marker.is_none()
                            && params.is_empty()
                            && intermediates.as_slice() == b"!"
                            && final_byte == b'p'
                        {
                            self.apply_decstr(range, &mut mode_events);
                        }
                    }
                    out.push(Event::Csi {
                        range,
                        private_marker,
                        params,
                        intermediates,
                        final_byte,
                        had_embedded_c0_or_del,
                    });
                    out.extend(mode_events);
                }
                Event::Esc {
                    range,
                    intermediates,
                    final_byte,
                    had_embedded_c0_or_del,
                } => {
                    let mut mode_events = Vec::new();
                    if self.observe_modes
                        && !had_embedded_c0_or_del
                        && intermediates.is_empty()
                        && final_byte == b'c'
                    {
                        self.apply_ris(range, &mut mode_events);
                    }
                    out.push(Event::Esc {
                        range,
                        intermediates,
                        final_byte,
                        had_embedded_c0_or_del,
                    });
                    out.extend(mode_events);
                }
                Event::Osc {
                    range,
                    code,
                    payload,
                    terminator,
                } => {
                    if let Some(kind) = classify_osc_query(code, &payload) {
                        out.push(Event::Query { range, kind });
                    } else {
                        out.push(Event::Osc {
                            range,
                            code,
                            payload,
                            terminator,
                        });
                    }
                }
                Event::Dcs {
                    range,
                    private_marker,
                    params,
                    intermediates,
                    final_byte,
                    payload,
                    terminator,
                    had_embedded_c0_or_del,
                } => {
                    if let Some(kind) = classify_dcs_query(
                        private_marker,
                        &params,
                        &intermediates,
                        final_byte,
                        &payload,
                        had_embedded_c0_or_del,
                    ) {
                        out.push(Event::Query { range, kind });
                    } else {
                        out.push(Event::Dcs {
                            range,
                            private_marker,
                            params,
                            intermediates,
                            final_byte,
                            payload,
                            terminator,
                            had_embedded_c0_or_del,
                        });
                    }
                }
                other => out.push(other),
            }
        }
        out
    }

    fn apply_dec_private(
        &mut self,
        range: ByteRange,
        params: &[ParamSlot],
        enable: bool,
        out: &mut Vec<Event>,
    ) {
        for slot in params {
            if !slot.subparams.is_empty() {
                continue;
            }
            let Some(val) = slot.value else {
                continue;
            };
            let mode = match val {
                2004 => ModeId::BracketedPaste,
                1049 | 1047 | 47 => ModeId::AlternateScreen,
                25 => ModeId::CursorVisible,
                1004 => ModeId::FocusReporting,
                2026 => ModeId::SyncOutput,
                1000 => ModeId::MouseX10Normal,
                1002 => ModeId::MouseButtonEvent,
                1003 => ModeId::MouseAnyEvent,
                1006 => ModeId::MouseSgr,
                _ => continue,
            };
            let obs = self.modes.get_mut(mode);
            let previous = obs.value;
            let next = TriState::Known(enable);
            obs.value = next;
            obs.source_offset = Some(range.start);
            out.push(Event::ModeChange {
                range,
                mode,
                previous,
                value: next,
                source: ModeChangeSource::DecPrivate,
            });

            if enable
                && matches!(
                    mode,
                    ModeId::MouseX10Normal | ModeId::MouseButtonEvent | ModeId::MouseAnyEvent
                )
            {
                for sibling in [
                    ModeId::MouseX10Normal,
                    ModeId::MouseButtonEvent,
                    ModeId::MouseAnyEvent,
                ] {
                    if sibling == mode {
                        continue;
                    }
                    let sib_obs = self.modes.get_mut(sibling);
                    if sib_obs.value != TriState::Known(false) {
                        let prev = sib_obs.value;
                        sib_obs.value = TriState::Known(false);
                        sib_obs.source_offset = Some(range.start);
                        out.push(Event::ModeChange {
                            range,
                            mode: sibling,
                            previous: prev,
                            value: TriState::Known(false),
                            source: ModeChangeSource::DecPrivate,
                        });
                    }
                }
            }
        }
    }

    fn apply_ris(&mut self, range: ByteRange, out: &mut Vec<Event>) {
        for mode in ModeId::ALL {
            let target = TriState::Known(mode.fresh_default());
            let obs = self.modes.get_mut(mode);
            let previous = obs.value;
            obs.value = target;
            obs.source_offset = Some(range.start);
            if previous != target {
                out.push(Event::ModeChange {
                    range,
                    mode,
                    previous,
                    value: target,
                    source: ModeChangeSource::Reset,
                });
            }
        }
    }

    fn apply_decstr(&mut self, range: ByteRange, out: &mut Vec<Event>) {
        let reset_modes = [
            ModeId::CursorVisible,
            ModeId::FocusReporting,
            ModeId::SyncOutput,
            ModeId::MouseX10Normal,
            ModeId::MouseButtonEvent,
            ModeId::MouseAnyEvent,
            ModeId::MouseSgr,
        ];
        for mode in reset_modes {
            let target = TriState::Known(mode.fresh_default());
            let obs = self.modes.get_mut(mode);
            let previous = obs.value;
            obs.value = target;
            obs.source_offset = Some(range.start);
            if previous != target {
                out.push(Event::ModeChange {
                    range,
                    mode,
                    previous,
                    value: target,
                    source: ModeChangeSource::Reset,
                });
            }
        }
    }
}

fn is_empty_or_zero_param(params: &[ParamSlot]) -> bool {
    params.is_empty()
        || (params.len() == 1
            && params[0].subparams.is_empty()
            && matches!(params[0].value, None | Some(0)))
}

fn single_clean_param(params: &[ParamSlot]) -> Option<u16> {
    if params.len() == 1 && params[0].subparams.is_empty() {
        params[0].value
    } else {
        None
    }
}

pub(crate) fn classify_csi_query(
    private_marker: Option<u8>,
    params: &[ParamSlot],
    intermediates: &[u8],
    final_byte: u8,
    had_embedded_c0_or_del: bool,
) -> Option<QueryKind> {
    if had_embedded_c0_or_del {
        return None;
    }
    match (private_marker, intermediates, final_byte) {
        (None, b"", b'c') if is_empty_or_zero_param(params) => Some(QueryKind::Da1),
        (Some(b'>'), b"", b'c') if is_empty_or_zero_param(params) => Some(QueryKind::Da2),
        (Some(b'='), b"", b'c') if is_empty_or_zero_param(params) => Some(QueryKind::Da3),
        (None, b"", b'n') if single_clean_param(params) == Some(5) => Some(QueryKind::DsrStatus),
        (None, b"", b'n') if single_clean_param(params) == Some(6) => Some(QueryKind::DsrCpr),
        (Some(b'?'), b"", b'n') if single_clean_param(params) == Some(6) => {
            Some(QueryKind::Decxcpr)
        }
        (None, b"$", b'p') => single_clean_param(params).map(|param| QueryKind::Decrqm {
            private: false,
            param,
        }),
        (Some(b'?'), b"$", b'p') => single_clean_param(params).map(|param| QueryKind::Decrqm {
            private: true,
            param,
        }),
        (Some(b'>'), b"", b'q') if is_empty_or_zero_param(params) => Some(QueryKind::Xtversion),
        (Some(b'?'), b"", b'u') if params.is_empty() => Some(QueryKind::KittyKeyboardQuery),
        (None, b"", b't') => match single_clean_param(params) {
            Some(op @ (14 | 16 | 18 | 19 | 20 | 21)) => Some(QueryKind::WindowOpsQuery { op }),
            _ => None,
        },
        _ => None,
    }
}

pub(crate) fn classify_osc_query(code: Option<u16>, payload: &[u8]) -> Option<QueryKind> {
    let code = code?;
    match code {
        10..=12 if payload == b"?" => Some(QueryKind::OscColorQuery {
            osc_code: code,
            color_index: None,
        }),
        4 => {
            let semi = payload.iter().position(|&b| b == b';')?;
            let idx_bytes = &payload[..semi];
            let rest = &payload[semi + 1..];
            if rest != b"?" || idx_bytes.is_empty() || !idx_bytes.iter().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            let mut val: u32 = 0;
            for &d in idx_bytes {
                val = val * 10 + u32::from(d - b'0');
                if val > u32::from(u16::MAX) {
                    return None;
                }
            }
            Some(QueryKind::OscColorQuery {
                osc_code: 4,
                color_index: Some(val as u16),
            })
        }
        52 => {
            let semi = payload.iter().position(|&b| b == b';')?;
            let selection = &payload[..semi];
            let rest = &payload[semi + 1..];
            if rest == b"?" {
                Some(QueryKind::OscClipboardQuery {
                    selection: selection.to_vec(),
                })
            } else {
                None
            }
        }
        _ => None,
    }
}

pub(crate) fn classify_dcs_query(
    private_marker: Option<u8>,
    params: &[ParamSlot],
    intermediates: &[u8],
    final_byte: u8,
    payload: &[u8],
    had_embedded_c0_or_del: bool,
) -> Option<QueryKind> {
    if had_embedded_c0_or_del
        || private_marker.is_some()
        || !params.is_empty()
        || final_byte != b'q'
    {
        return None;
    }
    match intermediates {
        b"+" => Some(QueryKind::Xtgettcap {
            payload: payload.to_vec(),
        }),
        b"$" => Some(QueryKind::Decrqss {
            payload: payload.to_vec(),
        }),
        _ => None,
    }
}
