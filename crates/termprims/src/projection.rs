// SPDX-License-Identifier: MIT OR Apache-2.0

//! Whole-buffer sanitization and plain-text projection (`PRJ-01`..`PRJ-06`, `QRY-02`).

use std::collections::BTreeMap;

use crate::observer::StreamObserver;
use crate::paste::is_bidi_override;
use crate::types::{ByteRange, C1Mode, DiagnosticCode, Error, Event, InitialKnowledge, Limits};

const UTF8_REPLACEMENT_CHAR: &[u8] = &[0xEF, 0xBF, 0xBD];

/// Handling of ill-formed UTF-8 spans in whole-buffer projection (`PRJ-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum InvalidUtf8Mode {
    #[default]
    Replace,
    Omit,
}

/// Sanitization policy (`PRJ-03`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SanitizePolicy {
    pub allow_sgr: bool,
    pub invalid_utf8_mode: InvalidUtf8Mode,
    pub strip_bidi: bool,
}

impl Default for SanitizePolicy {
    fn default() -> Self {
        Self {
            allow_sgr: true,
            invalid_utf8_mode: InvalidUtf8Mode::Replace,
            strip_bidi: true,
        }
    }
}

/// Canonical projection discard reasons (`PRJ-05`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum DiscardReason {
    SuppressedQuery,
    SuppressedClipboard,
    SuppressedTitle,
    SuppressedBell,
    SuppressedC0,
    SuppressedC1,
    SuppressedBidi,
    SuppressedControl,
    InvalidUtf8,
    IncompleteUtf8,
    IncompleteControl,
    ControlOverflow,
    ParamOverflow,
    MalformedControl,
}

impl DiscardReason {
    pub const fn as_str(self) -> &'static str {
        match self {
            DiscardReason::SuppressedQuery => "suppressed_query",
            DiscardReason::SuppressedClipboard => "suppressed_clipboard",
            DiscardReason::SuppressedTitle => "suppressed_title",
            DiscardReason::SuppressedBell => "suppressed_bell",
            DiscardReason::SuppressedC0 => "suppressed_c0",
            DiscardReason::SuppressedC1 => "suppressed_c1",
            DiscardReason::SuppressedBidi => "suppressed_bidi",
            DiscardReason::SuppressedControl => "suppressed_control",
            DiscardReason::InvalidUtf8 => "invalid_utf8",
            DiscardReason::IncompleteUtf8 => "incomplete_utf8",
            DiscardReason::IncompleteControl => "incomplete_control",
            DiscardReason::ControlOverflow => "control_overflow",
            DiscardReason::ParamOverflow => "param_overflow",
            DiscardReason::MalformedControl => "malformed_control",
        }
    }
}

/// One discarded source range (`PRJ-05`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DiscardedRange {
    pub start: u64,
    pub end: u64,
    pub reason: DiscardReason,
}

/// Caller-visible result of `sanitize_buffer` and `project_plain_text` (`QRY-02`, `PRJ-05`).
///
/// Intentionally carries no `query` event objects and no discarded payload bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProjectionResult {
    pub output_bytes: Vec<u8>,
    pub discarded_ranges: Vec<DiscardedRange>,
    pub reason_counts: BTreeMap<DiscardReason, usize>,
    pub had_incomplete_tail: bool,
}

/// Sanitize a whole buffer under restricted display policy (`PRJ-01`..`PRJ-06`).
pub fn sanitize_buffer(
    bytes: &[u8],
    policy: SanitizePolicy,
    limits: Limits,
) -> Result<ProjectionResult, Error> {
    limits.validate()?;
    if bytes.len() > limits.max_buffer_bytes {
        return Err(Error::BufferOversize);
    }

    let mut observer = StreamObserver::with_origin(
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        false,
        limits,
    )?;
    let feed_events = observer.feed(bytes)?;
    let finish_events = observer.finish();

    let mut tagged: Vec<(Event, bool)> =
        Vec::with_capacity(feed_events.len() + finish_events.len());
    for ev in feed_events {
        tagged.push((ev, false));
    }
    for ev in finish_events {
        tagged.push((ev, true));
    }

    // Collect enclosing suppressed control ranges so embedded C0 events inside
    // them are owned by the enclosing span (PRJ-05).
    let mut enclosing_ranges: Vec<ByteRange> = Vec::new();
    for (ev, _) in &tagged {
        match ev {
            Event::Esc { range, .. }
            | Event::Osc { range, .. }
            | Event::Dcs { range, .. }
            | Event::ControlString { range, .. }
            | Event::Query { range, .. } => enclosing_ranges.push(*range),
            Event::Csi {
                range,
                private_marker,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
                ..
            } => {
                let admitted_sgr = policy.allow_sgr
                    && private_marker.is_none()
                    && intermediates.is_empty()
                    && *final_byte == b'm'
                    && !*had_embedded_c0_or_del;
                if !admitted_sgr {
                    enclosing_ranges.push(*range);
                }
            }
            Event::Diagnostic { range, code } => {
                if !matches!(
                    code,
                    DiagnosticCode::InvalidUtf8 | DiagnosticCode::IncompleteUtf8
                ) {
                    enclosing_ranges.push(*range);
                }
            }
            _ => {}
        }
    }

    let is_inside_enclosing = |r: ByteRange| -> bool {
        enclosing_ranges
            .iter()
            .any(|enc| enc.start <= r.start && r.end <= enc.end && *enc != r)
    };

    let mut output_bytes = Vec::with_capacity(bytes.len());
    let mut discarded_ranges: Vec<DiscardedRange> = Vec::new();
    let mut reason_counts: BTreeMap<DiscardReason, usize> = BTreeMap::new();
    let mut had_incomplete_tail = false;

    let mut record_discard = |start: u64, end: u64, reason: DiscardReason| {
        discarded_ranges.push(DiscardedRange { start, end, reason });
        *reason_counts.entry(reason).or_insert(0) += 1;
    };

    let mut idx = 0usize;
    while idx < tagged.len() {
        let (ev, from_finish) = &tagged[idx];
        match ev {
            Event::Text { range, bytes: text } => {
                if !policy.strip_bidi {
                    output_bytes.extend_from_slice(text);
                } else {
                    let s = std::str::from_utf8(text).unwrap_or("");
                    let mut byte_off = range.start;
                    for ch in s.chars() {
                        let clen = ch.len_utf8() as u64;
                        if is_bidi_override(ch as u32) {
                            record_discard(
                                byte_off,
                                byte_off + clen,
                                DiscardReason::SuppressedBidi,
                            );
                        } else {
                            let mut buf = [0u8; 4];
                            output_bytes.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        byte_off += clen;
                    }
                }
            }
            Event::C0 { range, byte } => {
                if !is_inside_enclosing(*range) {
                    match *byte {
                        b'\t' | b'\n' | b'\r' => output_bytes.push(*byte),
                        0x07 => {
                            record_discard(range.start, range.end, DiscardReason::SuppressedBell)
                        }
                        _ => record_discard(range.start, range.end, DiscardReason::SuppressedC0),
                    }
                }
            }
            Event::C1Scalar { range, .. } | Event::C1Raw { range, .. } => {
                record_discard(range.start, range.end, DiscardReason::SuppressedC1);
            }
            Event::Csi {
                range,
                private_marker,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
                ..
            } => {
                let admitted_sgr = policy.allow_sgr
                    && private_marker.is_none()
                    && intermediates.is_empty()
                    && *final_byte == b'm'
                    && !*had_embedded_c0_or_del;
                if admitted_sgr {
                    let s = range.start as usize;
                    let e = range.end as usize;
                    output_bytes.extend_from_slice(&bytes[s..e]);
                } else {
                    record_discard(range.start, range.end, DiscardReason::SuppressedControl);
                }
            }
            Event::Osc { range, code, .. } => {
                let reason = match code {
                    Some(52) => DiscardReason::SuppressedClipboard,
                    Some(0 | 2) => DiscardReason::SuppressedTitle,
                    _ => DiscardReason::SuppressedControl,
                };
                record_discard(range.start, range.end, reason);
            }
            Event::Esc { range, .. }
            | Event::Dcs { range, .. }
            | Event::ControlString { range, .. } => {
                record_discard(range.start, range.end, DiscardReason::SuppressedControl);
            }
            Event::Query { range, .. } => {
                record_discard(range.start, range.end, DiscardReason::SuppressedQuery);
            }
            Event::ModeChange { .. } => {}
            Event::Diagnostic { range, code } => {
                match code {
                    DiagnosticCode::InvalidUtf8 => {
                        if policy.invalid_utf8_mode == InvalidUtf8Mode::Replace {
                            output_bytes.extend_from_slice(UTF8_REPLACEMENT_CHAR);
                        }
                        record_discard(range.start, range.end, DiscardReason::InvalidUtf8);
                    }
                    DiagnosticCode::IncompleteUtf8 => {
                        if *from_finish {
                            had_incomplete_tail = true;
                        }
                        if policy.invalid_utf8_mode == InvalidUtf8Mode::Replace {
                            output_bytes.extend_from_slice(UTF8_REPLACEMENT_CHAR);
                        }
                        record_discard(range.start, range.end, DiscardReason::IncompleteUtf8);
                    }
                    DiagnosticCode::IncompleteControl => {
                        if *from_finish {
                            had_incomplete_tail = true;
                        }
                        record_discard(range.start, range.end, DiscardReason::IncompleteControl);
                    }
                    DiagnosticCode::CancelledControl => {
                        record_discard(range.start, range.end, DiscardReason::IncompleteControl);
                    }
                    DiagnosticCode::ControlOverflow
                    | DiagnosticCode::ParamOverflow
                    | DiagnosticCode::MalformedControl => {
                        let primary = match code {
                            DiagnosticCode::ControlOverflow => DiscardReason::ControlOverflow,
                            DiagnosticCode::ParamOverflow => DiscardReason::ParamOverflow,
                            DiagnosticCode::MalformedControl => DiscardReason::MalformedControl,
                            _ => unreachable!(),
                        };
                        // Collapse paired [primary, IncompleteControl] on the exact same span (PRJ-05).
                        if let Some((
                            Event::Diagnostic {
                                range: next_range,
                                code: DiagnosticCode::IncompleteControl,
                            },
                            next_from_finish,
                        )) = tagged.get(idx + 1)
                        {
                            if next_range == range {
                                if *next_from_finish {
                                    had_incomplete_tail = true;
                                }
                                idx += 1;
                            }
                        }
                        record_discard(range.start, range.end, primary);
                    }
                }
            }
        }
        idx += 1;
    }

    discarded_ranges.sort_by_key(|r| (r.start, r.end));

    Ok(ProjectionResult {
        output_bytes,
        discarded_ranges,
        reason_counts,
        had_incomplete_tail,
    })
}

/// Project a whole buffer to plain text (`PRJ-03`: identical to `sanitize_buffer` with `allow_sgr = false`).
pub fn project_plain_text(bytes: &[u8], limits: Limits) -> Result<ProjectionResult, Error> {
    sanitize_buffer(
        bytes,
        SanitizePolicy {
            allow_sgr: false,
            invalid_utf8_mode: InvalidUtf8Mode::Replace,
            strip_bidi: true,
        },
        limits,
    )
}
