// SPDX-License-Identifier: MIT OR Apache-2.0

//! Paste assessment and write-plan preparation (`PST-01`..`PST-08`).

use crate::types::{Error, Limits, TriState};

/// Policy for multiline paste when bracketed paste mode is unknown (`PST-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum UnknownModeMultiline {
    #[default]
    Reject,
    Confirm,
}

/// Policy for bidi override or invisible formatting characters (`PST-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CharPolicy {
    Allow,
    #[default]
    Confirm,
    Reject,
}

/// Paste assessment policy (`PST-02`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PastePolicy {
    pub unknown_mode_multiline: UnknownModeMultiline,
    pub allow_unbracketed_multiline: bool,
    pub confirm_multiline_bracketed: bool,
    pub bidi_policy: CharPolicy,
    pub invisible_format_policy: CharPolicy,
}

impl Default for PastePolicy {
    fn default() -> Self {
        Self {
            unknown_mode_multiline: UnknownModeMultiline::Reject,
            allow_unbracketed_multiline: true,
            confirm_multiline_bracketed: false,
            bidi_policy: CharPolicy::Confirm,
            invisible_format_policy: CharPolicy::Confirm,
        }
    }
}

/// Observed terminal mode relevant to paste framing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ObservedPasteMode {
    pub bracketed_paste: TriState,
}

/// Assessment decision (`PST-04`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum PasteDecision {
    Allow,
    Confirm,
    Reject,
}

/// Canonical paste reason codes in exact priority order (`PST-04`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum PasteReason {
    PasteOversize = 1,
    InvalidUtf8 = 2,
    EmbeddedBracketedPasteMarker = 3,
    ForbiddenC0Control = 4,
    ForbiddenC1Control = 5,
    MultilineUnknownMode = 6,
    MultilineUnbracketed = 7,
    TrailingNewlineUnbracketed = 8,
    BidiOverride = 9,
    InvisibleFormatChar = 10,
    MultilineBracketed = 11,
}

/// Framing mode for a paste write plan (`PST-05`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PasteFraming {
    None,
    Unframed,
    Bracketed,
}

/// Offending byte span in a paste assessment (`PST-04`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AffectedRange {
    pub start: u64,
    pub end: u64,
    pub reason: PasteReason,
}

/// Result of `assess_paste` (`PST-03`..`PST-05`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasteAssessment {
    pub decision: PasteDecision,
    pub reasons: Vec<PasteReason>,
    pub affected_ranges: Vec<AffectedRange>,
    pub line_count: usize,
    pub line_break_count: usize,
    pub has_trailing_newline: bool,
    pub proposed_content: Option<Vec<u8>>,
    pub framing: PasteFraming,
}

/// Primitive-observable confirmation from a prior assessment (`PST-07`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasteConfirmation {
    pub expected_decision: PasteDecision,
    pub expected_framing: PasteFraming,
    pub expected_reasons: Vec<PasteReason>,
}

/// Admitted paste write plan (`PST-08`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PasteWritePlan {
    pub bytes: Vec<u8>,
    pub framing: PasteFraming,
}

/// Refusal codes for `prepare_paste` (`PST-06`, `PST-07`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PasteRefusalCode {
    Rejected,
    ConfirmationRequired,
    ConfirmationStale,
    ModeChanged,
}

/// Outcome of `prepare_paste` (`PST-06`..`PST-08`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreparePasteResult {
    Admitted {
        assessment: PasteAssessment,
        plan: PasteWritePlan,
    },
    Refused {
        assessment: PasteAssessment,
        code: PasteRefusalCode,
    },
}

pub(crate) fn is_bidi_override(cp: u32) -> bool {
    matches!(
        cp,
        0x202A..=0x202E | 0x2066..=0x2069 | 0x200E | 0x200F | 0x061C
    )
}

fn is_invisible_format_char(cp: u32, start: usize) -> bool {
    matches!(cp, 0x200B..=0x200D | 0x2060..=0x2064 | 0x00AD) || (cp == 0xFEFF && start > 0)
}

fn match_marker_tail(bytes: &[u8]) -> bool {
    bytes.starts_with(b"200~") || bytes.starts_with(b"201~")
}

/// Decode one valid UTF-8 scalar at `bytes[0..]`, or return the length of the
/// maximal ill-formed subpart (1..=3).
pub(crate) fn decode_utf8_step(bytes: &[u8]) -> Result<(u32, usize), usize> {
    let b0 = bytes[0];
    if b0 < 0x80 {
        return Ok((u32::from(b0), 1));
    }
    match b0 {
        0xC2..=0xDF => {
            if bytes.len() >= 2 && (0x80..=0xBF).contains(&bytes[1]) {
                let cp = ((u32::from(b0 & 0x1F)) << 6) | u32::from(bytes[1] & 0x3F);
                Ok((cp, 2))
            } else {
                Err(1)
            }
        }
        0xE0..=0xEF => {
            let valid_b1 = |b1: u8| match b0 {
                0xE0 => (0xA0..=0xBF).contains(&b1),
                0xED => (0x80..=0x9F).contains(&b1),
                _ => (0x80..=0xBF).contains(&b1),
            };
            if bytes.len() >= 2 && valid_b1(bytes[1]) {
                if bytes.len() >= 3 && (0x80..=0xBF).contains(&bytes[2]) {
                    let cp = ((u32::from(b0 & 0x0F)) << 12)
                        | ((u32::from(bytes[1] & 0x3F)) << 6)
                        | u32::from(bytes[2] & 0x3F);
                    Ok((cp, 3))
                } else {
                    Err(2)
                }
            } else {
                Err(1)
            }
        }
        0xF0..=0xF4 => {
            let valid_b1 = |b1: u8| match b0 {
                0xF0 => (0x90..=0xBF).contains(&b1),
                0xF4 => (0x80..=0x8F).contains(&b1),
                _ => (0x80..=0xBF).contains(&b1),
            };
            if bytes.len() >= 2 && valid_b1(bytes[1]) {
                if bytes.len() >= 3 && (0x80..=0xBF).contains(&bytes[2]) {
                    if bytes.len() >= 4 && (0x80..=0xBF).contains(&bytes[3]) {
                        let cp = ((u32::from(b0 & 0x07)) << 18)
                            | ((u32::from(bytes[1] & 0x3F)) << 12)
                            | ((u32::from(bytes[2] & 0x3F)) << 6)
                            | u32::from(bytes[3] & 0x3F);
                        Ok((cp, 4))
                    } else {
                        Err(3)
                    }
                } else {
                    Err(2)
                }
            } else {
                Err(1)
            }
        }
        _ => Err(1),
    }
}

/// Assess a paste payload against policy, observed mode, and explicit limits (`PST-01`..`PST-05`).
pub fn assess_paste(
    bytes: &[u8],
    policy: PastePolicy,
    observed_mode: ObservedPasteMode,
    limits: Limits,
) -> Result<PasteAssessment, Error> {
    limits.validate()?;

    if bytes.len() > limits.max_paste_bytes {
        return Ok(PasteAssessment {
            decision: PasteDecision::Reject,
            reasons: vec![PasteReason::PasteOversize],
            affected_ranges: vec![AffectedRange {
                start: 0,
                end: bytes.len() as u64,
                reason: PasteReason::PasteOversize,
            }],
            line_count: 0,
            line_break_count: 0,
            has_trailing_newline: false,
            proposed_content: None,
            framing: PasteFraming::None,
        });
    }

    let mut affected: Vec<AffectedRange> = Vec::new();
    let mut line_breaks: Vec<(u64, u64)> = Vec::new();
    let mut decision = PasteDecision::Allow;
    let mut reasons_seen = [false; 12];

    let mut add_reason = |reason: PasteReason, sev: PasteDecision| {
        reasons_seen[reason as usize] = true;
        if sev > decision {
            decision = sev;
        }
    };

    let mut i = 0usize;
    while i < bytes.len() {
        let b0 = bytes[i];
        if b0 == 0x1B && bytes[i + 1..].starts_with(b"[") && match_marker_tail(&bytes[i + 2..]) {
            let end = i + 6;
            affected.push(AffectedRange {
                start: i as u64,
                end: end as u64,
                reason: PasteReason::EmbeddedBracketedPasteMarker,
            });
            add_reason(
                PasteReason::EmbeddedBracketedPasteMarker,
                PasteDecision::Reject,
            );
            i = end;
            continue;
        }

        if b0 == b'\r' {
            let end = if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i + 2
            } else {
                i + 1
            };
            line_breaks.push((i as u64, end as u64));
            i = end;
            continue;
        }
        if b0 == b'\n' {
            line_breaks.push((i as u64, (i + 1) as u64));
            i += 1;
            continue;
        }

        match decode_utf8_step(&bytes[i..]) {
            Ok((cp, len)) => {
                if cp == 0x009B && match_marker_tail(&bytes[i + len..]) {
                    let end = i + len + 4;
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: end as u64,
                        reason: PasteReason::EmbeddedBracketedPasteMarker,
                    });
                    add_reason(
                        PasteReason::EmbeddedBracketedPasteMarker,
                        PasteDecision::Reject,
                    );
                    i = end;
                    continue;
                }
                if len == 1 {
                    let b = b0;
                    if matches!(b, 0x00..=0x08 | 0x0B..=0x0C | 0x0E..=0x1F | 0x7F) {
                        affected.push(AffectedRange {
                            start: i as u64,
                            end: (i + 1) as u64,
                            reason: PasteReason::ForbiddenC0Control,
                        });
                        add_reason(PasteReason::ForbiddenC0Control, PasteDecision::Reject);
                    }
                } else if (0x80..=0x9F).contains(&cp) {
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: (i + len) as u64,
                        reason: PasteReason::ForbiddenC1Control,
                    });
                    add_reason(PasteReason::ForbiddenC1Control, PasteDecision::Reject);
                } else if is_bidi_override(cp) {
                    if policy.bidi_policy != CharPolicy::Allow {
                        let sev = match policy.bidi_policy {
                            CharPolicy::Confirm => PasteDecision::Confirm,
                            CharPolicy::Reject => PasteDecision::Reject,
                            CharPolicy::Allow => PasteDecision::Allow,
                        };
                        affected.push(AffectedRange {
                            start: i as u64,
                            end: (i + len) as u64,
                            reason: PasteReason::BidiOverride,
                        });
                        add_reason(PasteReason::BidiOverride, sev);
                    }
                } else if is_invisible_format_char(cp, i)
                    && policy.invisible_format_policy != CharPolicy::Allow
                {
                    let sev = match policy.invisible_format_policy {
                        CharPolicy::Confirm => PasteDecision::Confirm,
                        CharPolicy::Reject => PasteDecision::Reject,
                        CharPolicy::Allow => PasteDecision::Allow,
                    };
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: (i + len) as u64,
                        reason: PasteReason::InvisibleFormatChar,
                    });
                    add_reason(PasteReason::InvisibleFormatChar, sev);
                }
                i += len;
            }
            Err(bad_len) => {
                if bad_len == 1 && b0 == 0x9B && match_marker_tail(&bytes[i + 1..]) {
                    let end = i + 5;
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: end as u64,
                        reason: PasteReason::EmbeddedBracketedPasteMarker,
                    });
                    add_reason(
                        PasteReason::EmbeddedBracketedPasteMarker,
                        PasteDecision::Reject,
                    );
                    i = end;
                } else if bad_len == 1 && (0x80..=0x9F).contains(&b0) {
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: (i + 1) as u64,
                        reason: PasteReason::ForbiddenC1Control,
                    });
                    add_reason(PasteReason::ForbiddenC1Control, PasteDecision::Reject);
                    i += 1;
                } else {
                    affected.push(AffectedRange {
                        start: i as u64,
                        end: (i + bad_len) as u64,
                        reason: PasteReason::InvalidUtf8,
                    });
                    add_reason(PasteReason::InvalidUtf8, PasteDecision::Reject);
                    i += bad_len;
                }
            }
        }
    }

    let line_break_count = line_breaks.len();
    let has_trailing_newline = matches!(bytes.last(), Some(b'\n' | b'\r'));
    let line_count = if bytes.is_empty() {
        0
    } else if line_break_count == 0 {
        1
    } else if has_trailing_newline {
        line_break_count
    } else {
        line_break_count + 1
    };

    match observed_mode.bracketed_paste {
        TriState::Unknown => {
            if line_count > 1 || has_trailing_newline {
                let sev = match policy.unknown_mode_multiline {
                    UnknownModeMultiline::Reject => PasteDecision::Reject,
                    UnknownModeMultiline::Confirm => PasteDecision::Confirm,
                };
                for &(s, e) in &line_breaks {
                    affected.push(AffectedRange {
                        start: s,
                        end: e,
                        reason: PasteReason::MultilineUnknownMode,
                    });
                }
                add_reason(PasteReason::MultilineUnknownMode, sev);
            }
        }
        TriState::Known(false) => {
            let sev = if policy.allow_unbracketed_multiline {
                PasteDecision::Confirm
            } else {
                PasteDecision::Reject
            };
            if line_count > 1 {
                for &(s, e) in &line_breaks {
                    affected.push(AffectedRange {
                        start: s,
                        end: e,
                        reason: PasteReason::MultilineUnbracketed,
                    });
                }
                add_reason(PasteReason::MultilineUnbracketed, sev);
            }
            if has_trailing_newline {
                if let Some(&(s, e)) = line_breaks.last() {
                    affected.push(AffectedRange {
                        start: s,
                        end: e,
                        reason: PasteReason::TrailingNewlineUnbracketed,
                    });
                }
                add_reason(PasteReason::TrailingNewlineUnbracketed, sev);
            }
        }
        TriState::Known(true) => {
            if line_count > 1 || has_trailing_newline {
                let sev = if policy.confirm_multiline_bracketed {
                    PasteDecision::Confirm
                } else {
                    PasteDecision::Allow
                };
                for &(s, e) in &line_breaks {
                    affected.push(AffectedRange {
                        start: s,
                        end: e,
                        reason: PasteReason::MultilineBracketed,
                    });
                }
                add_reason(PasteReason::MultilineBracketed, sev);
            }
        }
    }

    affected.sort_by_key(|r| (r.start, r.end, r.reason));

    let all_reasons = [
        PasteReason::PasteOversize,
        PasteReason::InvalidUtf8,
        PasteReason::EmbeddedBracketedPasteMarker,
        PasteReason::ForbiddenC0Control,
        PasteReason::ForbiddenC1Control,
        PasteReason::MultilineUnknownMode,
        PasteReason::MultilineUnbracketed,
        PasteReason::TrailingNewlineUnbracketed,
        PasteReason::BidiOverride,
        PasteReason::InvisibleFormatChar,
        PasteReason::MultilineBracketed,
    ];
    let reasons: Vec<PasteReason> = all_reasons
        .into_iter()
        .filter(|r| reasons_seen[*r as usize])
        .collect();

    let (proposed_content, framing) = if decision == PasteDecision::Reject {
        (None, PasteFraming::None)
    } else {
        let framing = match observed_mode.bracketed_paste {
            TriState::Known(true) => PasteFraming::Bracketed,
            TriState::Known(false) | TriState::Unknown => PasteFraming::Unframed,
        };
        (Some(bytes.to_vec()), framing)
    };

    Ok(PasteAssessment {
        decision,
        reasons,
        affected_ranges: affected,
        line_count,
        line_break_count,
        has_trailing_newline,
        proposed_content,
        framing,
    })
}

/// Reassess and produce a single framed or unframed write plan (`PST-06`..`PST-08`).
pub fn prepare_paste(
    bytes: &[u8],
    policy: PastePolicy,
    observed_mode: ObservedPasteMode,
    confirmation: Option<&PasteConfirmation>,
    limits: Limits,
) -> Result<PreparePasteResult, Error> {
    let assessment = assess_paste(bytes, policy, observed_mode, limits)?;

    match assessment.decision {
        PasteDecision::Reject => Ok(PreparePasteResult::Refused {
            assessment,
            code: PasteRefusalCode::Rejected,
        }),
        PasteDecision::Confirm => match confirmation {
            None => Ok(PreparePasteResult::Refused {
                assessment,
                code: PasteRefusalCode::ConfirmationRequired,
            }),
            Some(conf) => {
                if conf.expected_framing != assessment.framing {
                    Ok(PreparePasteResult::Refused {
                        assessment,
                        code: PasteRefusalCode::ModeChanged,
                    })
                } else if conf.expected_decision != PasteDecision::Confirm
                    || conf.expected_reasons != assessment.reasons
                {
                    Ok(PreparePasteResult::Refused {
                        assessment,
                        code: PasteRefusalCode::ConfirmationStale,
                    })
                } else {
                    Ok(build_write_plan(bytes, assessment))
                }
            }
        },
        PasteDecision::Allow => match confirmation {
            None => Ok(build_write_plan(bytes, assessment)),
            Some(conf) => {
                if conf.expected_framing != assessment.framing {
                    Ok(PreparePasteResult::Refused {
                        assessment,
                        code: PasteRefusalCode::ModeChanged,
                    })
                } else if conf.expected_decision != PasteDecision::Allow
                    || conf.expected_reasons != assessment.reasons
                {
                    Ok(PreparePasteResult::Refused {
                        assessment,
                        code: PasteRefusalCode::ConfirmationStale,
                    })
                } else {
                    Ok(build_write_plan(bytes, assessment))
                }
            }
        },
    }
}

fn build_write_plan(bytes: &[u8], assessment: PasteAssessment) -> PreparePasteResult {
    let framing = assessment.framing;
    let plan_bytes = match framing {
        PasteFraming::Bracketed => {
            let mut out = Vec::with_capacity(bytes.len() + 12);
            out.extend_from_slice(b"\x1b[200~");
            out.extend_from_slice(bytes);
            out.extend_from_slice(b"\x1b[201~");
            out
        }
        PasteFraming::Unframed => bytes.to_vec(),
        PasteFraming::None => unreachable!(),
    };
    PreparePasteResult::Admitted {
        assessment,
        plan: PasteWritePlan {
            bytes: plan_bytes,
            framing,
        },
    }
}
