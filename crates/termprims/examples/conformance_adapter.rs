// SPDX-License-Identifier: MIT OR Apache-2.0

//! Test-only conformance adapter for `termprims`.
//!
//! Reads one UTF-8 JSON request line from stdin (`{"run_id", "request"}`) and
//! writes one UTF-8 JSON response line to stdout (`{"run_id", "observations"}`).
//! Uses standard library only (zero external dependencies).

#![forbid(unsafe_code)]

use std::collections::BTreeMap;
use std::io::{self, Read, Write};

use termprims::{
    assess_paste, filter_live_handoff, prepare_paste, project_plain_text, sanitize_buffer,
    ByteRange, C1Mode, CharPolicy, Continuity, ControlStringKind, DetachedError, DetachedLimits,
    DiagnosticCode, Dimensions, Error, Event, HandoffResult, InboundEvent, InboundSplitter,
    InitialKnowledge, InvalidUtf8Mode, KeyboardState, KittyStack, Limits, ModeChangeSource, ModeId,
    ModeObservation, ModeState, ModifyOtherKeysValue, ObservedPasteMode, OscTerminator, ParamSlot,
    PasteAssessment, PasteConfirmation, PasteDecision, PasteFraming, PastePolicy, PasteReason,
    PasteRefusalCode, PreparePasteResult, ProjectionResult, QueryKind, RepaintReason,
    ReplayDiscardedRange, ReplayPolicy, SanitizePolicy, SessionRing, SnapshotResult,
    StreamObserver, StringTerminator, TitleCoalescer, TitleDelivery, TitleUpdate, TriState,
    UnknownModeMultiline,
};

// ---------------------------------------------------------------------------
// Minimal zero-dependency JSON parser
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Json {
    Null,
    Bool(bool),
    Num(u64),
    Str(String),
    Arr(Vec<Json>),
    Obj(BTreeMap<String, Json>),
}

impl Json {
    fn as_obj(&self) -> Result<&BTreeMap<String, Json>, String> {
        match self {
            Json::Obj(m) => Ok(m),
            _ => Err("expected object".into()),
        }
    }
    fn as_arr(&self) -> Result<&[Json], String> {
        match self {
            Json::Arr(v) => Ok(v),
            _ => Err("expected array".into()),
        }
    }
    fn as_str(&self) -> Result<&str, String> {
        match self {
            Json::Str(s) => Ok(s),
            _ => Err("expected string".into()),
        }
    }
    fn as_bool(&self) -> Result<bool, String> {
        match self {
            Json::Bool(b) => Ok(*b),
            _ => Err("expected bool".into()),
        }
    }
    fn as_u64(&self) -> Result<u64, String> {
        match self {
            Json::Num(n) => Ok(*n),
            _ => Err("expected unsigned integer".into()),
        }
    }
    fn get(&self, key: &str) -> Result<&Json, String> {
        self.as_obj()?
            .get(key)
            .ok_or_else(|| format!("missing key '{key}'"))
    }
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn new(s: &'a str) -> Self {
        Self {
            bytes: s.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> Result<Json, String> {
        match self.peek().ok_or("unexpected eof")? {
            b'{' => self.parse_obj(),
            b'[' => self.parse_arr(),
            b'"' => self.parse_str().map(Json::Str),
            b't' => self.expect_lit(b"true", Json::Bool(true)),
            b'f' => self.expect_lit(b"false", Json::Bool(false)),
            b'n' => self.expect_lit(b"null", Json::Null),
            b'0'..=b'9' => self.parse_num(),
            other => Err(format!("unexpected byte 0x{other:02x}")),
        }
    }

    fn expect_lit(&mut self, lit: &[u8], val: Json) -> Result<Json, String> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(val)
        } else {
            Err("invalid literal".into())
        }
    }

    fn parse_num(&mut self) -> Result<Json, String> {
        let start = self.pos;
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_digit() {
            self.pos += 1;
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos]).map_err(|e| e.to_string())?;
        let n = s.parse::<u64>().map_err(|e| e.to_string())?;
        Ok(Json::Num(n))
    }

    fn parse_str(&mut self) -> Result<String, String> {
        self.pos += 1; // opening quote
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            self.pos += 1;
            if b == b'"' {
                return Ok(out);
            }
            if b == b'\\' {
                if self.pos >= self.bytes.len() {
                    return Err("unterminated escape".into());
                }
                let esc = self.bytes[self.pos];
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\x08'),
                    b'f' => out.push('\x0c'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        if self.pos + 4 > self.bytes.len() {
                            return Err("short unicode escape".into());
                        }
                        let hex = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
                            .map_err(|e| e.to_string())?;
                        self.pos += 4;
                        let code = u32::from_str_radix(hex, 16).map_err(|e| e.to_string())?;
                        let ch = char::from_u32(code).ok_or("invalid unicode scalar")?;
                        out.push(ch);
                    }
                    _ => return Err("invalid escape".into()),
                }
            } else if b < 0x80 {
                out.push(b as char);
            } else {
                // Multi-byte UTF-8 slice
                let start = self.pos - 1;
                while self.pos < self.bytes.len() && (self.bytes[self.pos] & 0xC0) == 0x80 {
                    self.pos += 1;
                }
                let s =
                    std::str::from_utf8(&self.bytes[start..self.pos]).map_err(|e| e.to_string())?;
                out.push_str(s);
            }
        }
        Err("unterminated string".into())
    }

    fn parse_arr(&mut self) -> Result<Json, String> {
        self.pos += 1;
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Json::Arr(items));
        }
        loop {
            items.push(self.parse_value()?);
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Json::Arr(items));
                }
                _ => return Err("expected ',' or ']'".into()),
            }
        }
    }

    fn parse_obj(&mut self) -> Result<Json, String> {
        self.pos += 1;
        let mut map = BTreeMap::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Json::Obj(map));
        }
        loop {
            if self.peek() != Some(b'"') {
                return Err("expected string key".into());
            }
            let key = self.parse_str()?;
            if self.peek() != Some(b':') {
                return Err("expected ':'".into());
            }
            self.pos += 1;
            let val = self.parse_value()?;
            map.insert(key, val);
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(Json::Obj(map));
                }
                _ => return Err("expected ',' or '}'".into()),
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Hex & JSON formatting helpers
// ---------------------------------------------------------------------------

fn decode_hex(s: &str) -> Result<Vec<u8>, String> {
    if !s.len().is_multiple_of(2) {
        return Err("odd hex length".into());
    }
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let hi = hex_nibble(bytes[i])?;
        let lo = hex_nibble(bytes[i + 1])?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

fn hex_nibble(b: u8) -> Result<u8, String> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        _ => Err(format!("invalid hex byte 0x{b:02x}")),
    }
}

fn encode_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn escape_json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn fmt_range(r: ByteRange) -> String {
    format!("[\"{}\",\"{}\"]", r.start, r.end)
}

fn fmt_tri(t: TriState) -> String {
    match t {
        TriState::Unknown => "{\"status\":\"unknown\"}".into(),
        TriState::Known(e) => format!("{{\"status\":\"known\",\"enabled\":{e}}}"),
    }
}

fn fmt_mode_obs(obs: ModeObservation) -> String {
    let off = match obs.source_offset {
        Some(o) => format!("\"{o}\""),
        None => "null".into(),
    };
    format!(
        "{{\"value\":{},\"source_offset\":{off}}}",
        fmt_tri(obs.value)
    )
}

fn fmt_modes(m: ModeState) -> String {
    format!(
        "{{\"bracketed_paste\":{},\"alternate_screen\":{},\"cursor_visible\":{},\"focus_reporting\":{},\"sync_output\":{},\"mouse_x10_normal\":{},\"mouse_button_event\":{},\"mouse_any_event\":{},\"mouse_sgr\":{}}}",
        fmt_mode_obs(m.bracketed_paste),
        fmt_mode_obs(m.alternate_screen),
        fmt_mode_obs(m.cursor_visible),
        fmt_mode_obs(m.focus_reporting),
        fmt_mode_obs(m.sync_output),
        fmt_mode_obs(m.mouse_x10_normal),
        fmt_mode_obs(m.mouse_button_event),
        fmt_mode_obs(m.mouse_any_event),
        fmt_mode_obs(m.mouse_sgr),
    )
}

fn fmt_params(params: &[ParamSlot]) -> String {
    let items: Vec<String> = params
        .iter()
        .map(|slot| {
            let val = match slot.value {
                Some(v) => v.to_string(),
                None => "null".into(),
            };
            let subs: Vec<String> = slot
                .subparams
                .iter()
                .map(|s| match s {
                    Some(v) => v.to_string(),
                    None => "null".into(),
                })
                .collect();
            format!("{{\"value\":{val},\"subparams\":[{}]}}", subs.join(","))
        })
        .collect();
    format!("[{}]", items.join(","))
}

fn fmt_mode_id(m: ModeId) -> &'static str {
    match m {
        ModeId::BracketedPaste => "bracketed_paste",
        ModeId::AlternateScreen => "alternate_screen",
        ModeId::CursorVisible => "cursor_visible",
        ModeId::FocusReporting => "focus_reporting",
        ModeId::SyncOutput => "sync_output",
        ModeId::MouseX10Normal => "mouse_x10_normal",
        ModeId::MouseButtonEvent => "mouse_button_event",
        ModeId::MouseAnyEvent => "mouse_any_event",
        ModeId::MouseSgr => "mouse_sgr",
    }
}

fn fmt_event(ev: &Event) -> String {
    match ev {
        Event::Text { range, bytes } => format!(
            "{{\"type\":\"text\",\"range\":{},\"bytes_hex\":\"{}\"}}",
            fmt_range(*range),
            encode_hex(bytes)
        ),
        Event::C0 { range, byte } => format!(
            "{{\"type\":\"c0\",\"range\":{},\"byte\":{byte}}}",
            fmt_range(*range)
        ),
        Event::C1Scalar { range, codepoint } => format!(
            "{{\"type\":\"c1_scalar\",\"range\":{},\"codepoint\":{codepoint}}}",
            fmt_range(*range)
        ),
        Event::C1Raw { range, byte } => format!(
            "{{\"type\":\"c1_raw\",\"range\":{},\"byte\":{byte}}}",
            fmt_range(*range)
        ),
        Event::Esc {
            range,
            intermediates,
            final_byte,
            had_embedded_c0_or_del,
        } => format!(
            "{{\"type\":\"esc\",\"range\":{},\"intermediates_hex\":\"{}\",\"final_byte\":{final_byte},\"had_embedded_c0_or_del\":{had_embedded_c0_or_del}}}",
            fmt_range(*range),
            encode_hex(intermediates)
        ),
        Event::Csi {
            range,
            private_marker,
            params,
            intermediates,
            final_byte,
            had_embedded_c0_or_del,
        } => {
            let pm = match private_marker {
                Some(b) => b.to_string(),
                None => "null".into(),
            };
            format!(
                "{{\"type\":\"csi\",\"range\":{},\"private_marker\":{pm},\"params\":{},\"intermediates_hex\":\"{}\",\"final_byte\":{final_byte},\"had_embedded_c0_or_del\":{had_embedded_c0_or_del}}}",
                fmt_range(*range),
                fmt_params(params),
                encode_hex(intermediates)
            )
        }
        Event::Osc {
            range,
            code,
            payload,
            terminator,
        } => {
            let c = match code {
                Some(v) => v.to_string(),
                None => "null".into(),
            };
            let term = match terminator {
                OscTerminator::Bel => "bel",
                OscTerminator::St => "st",
                OscTerminator::C1St => "c1_st",
            };
            format!(
                "{{\"type\":\"osc\",\"range\":{},\"code\":{c},\"payload_hex\":\"{}\",\"terminator\":\"{term}\"}}",
                fmt_range(*range),
                encode_hex(payload)
            )
        }
        Event::Dcs {
            range,
            private_marker,
            params,
            intermediates,
            final_byte,
            payload,
            terminator,
            had_embedded_c0_or_del: _,
        } => {
            let pm = match private_marker {
                Some(b) => b.to_string(),
                None => "null".into(),
            };
            let term = match terminator {
                StringTerminator::St => "st",
                StringTerminator::C1St => "c1_st",
            };
            format!(
                "{{\"type\":\"dcs\",\"range\":{},\"private_marker\":{pm},\"params\":{},\"intermediates_hex\":\"{}\",\"final_byte\":{final_byte},\"payload_hex\":\"{}\",\"terminator\":\"{term}\"}}",
                fmt_range(*range),
                fmt_params(params),
                encode_hex(intermediates),
                encode_hex(payload)
            )
        }
        Event::ControlString {
            range,
            kind,
            payload,
            terminator,
        } => {
            let k = match kind {
                ControlStringKind::Sos => "sos",
                ControlStringKind::Pm => "pm",
                ControlStringKind::Apc => "apc",
            };
            let term = match terminator {
                StringTerminator::St => "st",
                StringTerminator::C1St => "c1_st",
            };
            format!(
                "{{\"type\":\"control_string\",\"range\":{},\"kind\":\"{k}\",\"payload_hex\":\"{}\",\"terminator\":\"{term}\"}}",
                fmt_range(*range),
                encode_hex(payload)
            )
        }
        Event::ModeChange {
            range,
            mode,
            previous,
            value,
            source,
        } => {
            let src = match source {
                ModeChangeSource::DecPrivate => "dec_private",
                ModeChangeSource::Reset => "reset",
            };
            format!(
                "{{\"type\":\"mode_change\",\"range\":{},\"mode\":\"{}\",\"previous\":{},\"value\":{},\"source\":\"{src}\"}}",
                fmt_range(*range),
                fmt_mode_id(*mode),
                fmt_tri(*previous),
                fmt_tri(*value)
            )
        }
        Event::Diagnostic { range, code } => {
            let c = match code {
                DiagnosticCode::InvalidUtf8 => "invalid_utf8",
                DiagnosticCode::IncompleteUtf8 => "incomplete_utf8",
                DiagnosticCode::IncompleteControl => "incomplete_control",
                DiagnosticCode::CancelledControl => "cancelled_control",
                DiagnosticCode::ControlOverflow => "control_overflow",
                DiagnosticCode::ParamOverflow => "param_overflow",
                DiagnosticCode::MalformedControl => "malformed_control",
            };
            format!(
                "{{\"type\":\"diagnostic\",\"range\":{},\"code\":\"{c}\"}}",
                fmt_range(*range)
            )
        }
        Event::Query { range, kind } => {
            let (k, params) = match kind {
                QueryKind::Da1 => ("da1", "{}".into()),
                QueryKind::Da2 => ("da2", "{}".into()),
                QueryKind::Da3 => ("da3", "{}".into()),
                QueryKind::DsrStatus => ("dsr_status", "{}".into()),
                QueryKind::DsrCpr => ("dsr_cpr", "{}".into()),
                QueryKind::Decxcpr => ("decxcpr", "{}".into()),
                QueryKind::Xtversion => ("xtversion", "{}".into()),
                QueryKind::KittyKeyboardQuery => ("kitty_keyboard_query", "{}".into()),
                QueryKind::Decrqm { private, param } => (
                    "decrqm",
                    format!("{{\"private\":{private},\"param\":{param}}}"),
                ),
                QueryKind::OscColorQuery {
                    osc_code,
                    color_index,
                } => {
                    let ci = match color_index {
                        Some(v) => v.to_string(),
                        None => "null".into(),
                    };
                    (
                        "osc_color_query",
                        format!("{{\"osc_code\":{osc_code},\"color_index\":{ci}}}"),
                    )
                }
                QueryKind::OscClipboardQuery { selection } => (
                    "osc_clipboard_query",
                    format!("{{\"selection_hex\":\"{}\"}}", encode_hex(selection)),
                ),
                QueryKind::Xtgettcap { payload } => (
                    "xtgettcap",
                    format!("{{\"payload_hex\":\"{}\"}}", encode_hex(payload)),
                ),
                QueryKind::Decrqss { payload } => (
                    "decrqss",
                    format!("{{\"payload_hex\":\"{}\"}}", encode_hex(payload)),
                ),
                QueryKind::WindowOpsQuery { op } => {
                    ("window_ops_query", format!("{{\"op\":{op}}}"))
                }
            };
            format!(
                "{{\"type\":\"query\",\"range\":{},\"kind\":\"{k}\",\"params\":{params}}}",
                fmt_range(*range)
            )
        }
    }
}

fn fmt_paste_reason(r: PasteReason) -> &'static str {
    match r {
        PasteReason::PasteOversize => "paste_oversize",
        PasteReason::InvalidUtf8 => "invalid_utf8",
        PasteReason::EmbeddedBracketedPasteMarker => "embedded_bracketed_paste_marker",
        PasteReason::ForbiddenC0Control => "forbidden_c0_control",
        PasteReason::ForbiddenC1Control => "forbidden_c1_control",
        PasteReason::MultilineUnknownMode => "multiline_unknown_mode",
        PasteReason::MultilineUnbracketed => "multiline_unbracketed",
        PasteReason::TrailingNewlineUnbracketed => "trailing_newline_unbracketed",
        PasteReason::BidiOverride => "bidi_override",
        PasteReason::InvisibleFormatChar => "invisible_format_char",
        PasteReason::MultilineBracketed => "multiline_bracketed",
    }
}

fn fmt_paste_decision(d: PasteDecision) -> &'static str {
    match d {
        PasteDecision::Allow => "allow",
        PasteDecision::Confirm => "confirm",
        PasteDecision::Reject => "reject",
    }
}

fn fmt_paste_framing(f: PasteFraming) -> &'static str {
    match f {
        PasteFraming::None => "none",
        PasteFraming::Unframed => "unframed",
        PasteFraming::Bracketed => "bracketed",
    }
}

fn fmt_assessment(a: &PasteAssessment) -> String {
    let reasons: Vec<String> = a
        .reasons
        .iter()
        .map(|r| format!("\"{}\"", fmt_paste_reason(*r)))
        .collect();
    let ranges: Vec<String> = a
        .affected_ranges
        .iter()
        .map(|r| {
            format!(
                "{{\"start\":\"{}\",\"end\":\"{}\",\"reason\":\"{}\"}}",
                r.start,
                r.end,
                fmt_paste_reason(r.reason)
            )
        })
        .collect();
    let proposed = match &a.proposed_content {
        Some(b) => format!("\"{}\"", encode_hex(b)),
        None => "null".into(),
    };
    format!(
        "{{\"decision\":\"{}\",\"reasons\":[{}],\"affected_ranges\":[{}],\"line_count\":{},\"line_break_count\":{},\"has_trailing_newline\":{},\"proposed_content\":{proposed},\"framing\":\"{}\"}}",
        fmt_paste_decision(a.decision),
        reasons.join(","),
        ranges.join(","),
        a.line_count,
        a.line_break_count,
        a.has_trailing_newline,
        fmt_paste_framing(a.framing)
    )
}

fn fmt_projection(p: &ProjectionResult) -> String {
    let ranges: Vec<String> = p
        .discarded_ranges
        .iter()
        .map(|r| {
            format!(
                "{{\"start\":\"{}\",\"end\":\"{}\",\"reason\":\"{}\"}}",
                r.start,
                r.end,
                r.reason.as_str()
            )
        })
        .collect();
    let counts: Vec<String> = p
        .reason_counts
        .iter()
        .map(|(k, v)| format!("\"{}\":{v}", k.as_str()))
        .collect();
    format!(
        "{{\"output_bytes\":\"{}\",\"discarded_ranges\":[{}],\"reason_counts\":{{{}}},\"had_incomplete_tail\":{}}}",
        encode_hex(&p.output_bytes),
        ranges.join(","),
        counts.join(","),
        p.had_incomplete_tail
    )
}

fn fmt_stream_obs(
    events: &[Event],
    observer: &StreamObserver,
    include_modes: bool,
    error_json: Option<String>,
) -> String {
    let evs: Vec<String> = events.iter().map(fmt_event).collect();
    let mut parts = vec![
        format!("\"events\":[{}]", evs.join(",")),
        format!("\"offset\":\"{}\"", observer.offset()),
        format!("\"finished\":{}", observer.is_finished()),
    ];
    if include_modes {
        parts.push(format!("\"modes\":{}", fmt_modes(observer.modes())));
    }
    if let Some(err) = error_json {
        parts.push(format!("\"error\":{err}"));
    }
    format!("{{{}}}", parts.join(","))
}

// ---------------------------------------------------------------------------
// Request decoding helpers
// ---------------------------------------------------------------------------

fn parse_tri(j: &Json) -> Result<TriState, String> {
    match j.get("status")?.as_str()? {
        "unknown" => Ok(TriState::Unknown),
        "known" => Ok(TriState::Known(j.get("enabled")?.as_bool()?)),
        other => Err(format!("invalid tri status '{other}'")),
    }
}

fn parse_char_policy(s: &str) -> Result<CharPolicy, String> {
    match s {
        "allow" => Ok(CharPolicy::Allow),
        "confirm" => Ok(CharPolicy::Confirm),
        "reject" => Ok(CharPolicy::Reject),
        other => Err(format!("invalid char policy '{other}'")),
    }
}

fn parse_paste_policy(j: &Json) -> Result<PastePolicy, String> {
    let unknown_mode_multiline = match j.get("unknown_mode_multiline")?.as_str()? {
        "reject" => UnknownModeMultiline::Reject,
        "confirm" => UnknownModeMultiline::Confirm,
        other => return Err(format!("invalid unknown_mode_multiline '{other}'")),
    };
    Ok(PastePolicy {
        unknown_mode_multiline,
        allow_unbracketed_multiline: j.get("allow_unbracketed_multiline")?.as_bool()?,
        confirm_multiline_bracketed: j.get("confirm_multiline_bracketed")?.as_bool()?,
        bidi_policy: parse_char_policy(j.get("bidi_policy")?.as_str()?)?,
        invisible_format_policy: parse_char_policy(j.get("invisible_format_policy")?.as_str()?)?,
    })
}

fn parse_paste_reason(s: &str) -> Result<PasteReason, String> {
    match s {
        "paste_oversize" => Ok(PasteReason::PasteOversize),
        "invalid_utf8" => Ok(PasteReason::InvalidUtf8),
        "embedded_bracketed_paste_marker" => Ok(PasteReason::EmbeddedBracketedPasteMarker),
        "forbidden_c0_control" => Ok(PasteReason::ForbiddenC0Control),
        "forbidden_c1_control" => Ok(PasteReason::ForbiddenC1Control),
        "multiline_unknown_mode" => Ok(PasteReason::MultilineUnknownMode),
        "multiline_unbracketed" => Ok(PasteReason::MultilineUnbracketed),
        "trailing_newline_unbracketed" => Ok(PasteReason::TrailingNewlineUnbracketed),
        "bidi_override" => Ok(PasteReason::BidiOverride),
        "invisible_format_char" => Ok(PasteReason::InvisibleFormatChar),
        "multiline_bracketed" => Ok(PasteReason::MultilineBracketed),
        other => Err(format!("invalid paste reason '{other}'")),
    }
}

fn parse_confirmation(j: &Json) -> Result<Option<PasteConfirmation>, String> {
    if matches!(j, Json::Null) {
        return Ok(None);
    }
    let expected_decision = match j.get("expected_decision")?.as_str()? {
        "allow" => PasteDecision::Allow,
        "confirm" => PasteDecision::Confirm,
        "reject" => PasteDecision::Reject,
        other => return Err(format!("invalid expected_decision '{other}'")),
    };
    let expected_framing = match j.get("expected_framing")?.as_str()? {
        "none" => PasteFraming::None,
        "unframed" => PasteFraming::Unframed,
        "bracketed" => PasteFraming::Bracketed,
        other => return Err(format!("invalid expected_framing '{other}'")),
    };
    let mut expected_reasons = Vec::new();
    for item in j.get("expected_reasons")?.as_arr()? {
        expected_reasons.push(parse_paste_reason(item.as_str()?)?);
    }
    Ok(Some(PasteConfirmation {
        expected_decision,
        expected_framing,
        expected_reasons,
    }))
}

fn invoke(envelope: &Json) -> Result<String, String> {
    let run_id = envelope.get("run_id")?.as_str()?;
    let req = envelope.get("request")?;
    let rev = req.get("contract_revision")?.as_str()?;
    match rev {
        "v1-draft-07" => invoke_v1(run_id, req),
        "v2-draft-05" => invoke_v2(run_id, req),
        other => Err(format!("unsupported contract_revision '{other}'")),
    }
}

fn invoke_v1(run_id: &str, req: &Json) -> Result<String, String> {
    let initial_offset_str = req.get("initial_offset")?.as_str()?;
    let initial_offset = match initial_offset_str.parse::<u64>() {
        Ok(v) => v,
        Err(_) => {
            return Ok(format!(
                "{{\"run_id\":{},\"observations\":[{{\"error\":{{\"code\":\"invalid_origin\"}}}}]}}",
                escape_json_str(run_id)
            ));
        }
    };

    let lim = req.get("limits")?;
    let limits = Limits {
        max_csi_params: lim.get("max_csi_params")?.as_u64()? as usize,
        max_csi_subparams: lim.get("max_csi_subparams")?.as_u64()? as usize,
        max_intermediates: lim.get("max_intermediates")?.as_u64()? as usize,
        max_control_string_bytes: lim.get("max_control_string_bytes")?.as_u64()? as usize,
        max_paste_bytes: lim.get("max_paste_bytes")?.as_u64()? as usize,
        max_buffer_bytes: lim.get("max_buffer_bytes")?.as_u64()? as usize,
    };

    let knowledge = match req.get("initial_knowledge")?.as_str()? {
        "FreshTerminal" => InitialKnowledge::FreshTerminal,
        "LateAttach" => InitialKnowledge::LateAttach,
        other => return Err(format!("invalid initial_knowledge '{other}'")),
    };
    let c1_mode = match req.get("c1_mode")?.as_str()? {
        "utf8_only" => C1Mode::Utf8Only,
        "raw_8bit_c1" => C1Mode::Raw8BitC1,
        other => return Err(format!("invalid c1_mode '{other}'")),
    };
    let observe_modes = req.get("observe_modes")?.as_bool()?;

    let mut observer = match StreamObserver::with_origin(
        initial_offset,
        c1_mode,
        knowledge,
        observe_modes,
        limits,
    ) {
        Ok(obs) => obs,
        Err(Error::InvalidLimits) => {
            return Ok(format!(
                    "{{\"run_id\":{},\"observations\":[{{\"error\":{{\"code\":\"invalid_limits\"}}}}]}}",
                    escape_json_str(run_id)
                ));
        }
        Err(e) => return Err(e.to_string()),
    };

    let ops = req.get("ops")?.as_arr()?;
    let last_stream_idx = ops.iter().enumerate().rev().find_map(|(idx, op_obj)| {
        let name = op_obj.get("op").ok()?.as_str().ok()?;
        if matches!(name, "feed" | "finish" | "mark_gap") {
            Some(idx)
        } else {
            None
        }
    });

    let mut observations: Vec<String> = Vec::new();
    for (op_idx, op_obj) in ops.iter().enumerate() {
        let include_modes = observe_modes && Some(op_idx) == last_stream_idx;
        let op = op_obj.get("op")?.as_str()?;
        match op {
            "feed" => {
                let mut all_events = Vec::new();
                let mut err_json: Option<String> = None;
                let chunks: Vec<Vec<u8>> = if let Ok(chunks_arr) = op_obj.get("chunks_hex") {
                    let mut v = Vec::new();
                    for item in chunks_arr.as_arr()? {
                        v.push(decode_hex(item.as_str()?)?);
                    }
                    v
                } else {
                    vec![decode_hex(op_obj.get("bytes_hex")?.as_str()?)?]
                };
                for chunk in &chunks {
                    match observer.feed(chunk) {
                        Ok(evs) => all_events.extend(evs),
                        Err(Error::StreamFinished) => {
                            err_json = Some("{\"code\":\"stream_finished\"}".into());
                            break;
                        }
                        Err(Error::OffsetOverflow {
                            current_offset,
                            attempted_bytes,
                            max_offset,
                        }) => {
                            err_json = Some(format!(
                                "{{\"code\":\"offset_overflow\",\"current_offset\":\"{current_offset}\",\"attempted_bytes\":{attempted_bytes},\"max_offset\":\"{max_offset}\"}}"
                            ));
                            break;
                        }
                        Err(e) => return Err(e.to_string()),
                    }
                }
                observations.push(fmt_stream_obs(
                    &all_events,
                    &observer,
                    include_modes,
                    err_json,
                ));
            }
            "finish" => {
                let evs = observer.finish();
                observations.push(fmt_stream_obs(&evs, &observer, include_modes, None));
            }
            "mark_gap" => {
                observer.mark_gap();
                observations.push(fmt_stream_obs(&[], &observer, include_modes, None));
            }
            "assess_paste" => {
                let bytes = decode_hex(op_obj.get("bytes_hex")?.as_str()?)?;
                let policy = parse_paste_policy(op_obj.get("policy")?)?;
                let mode = ObservedPasteMode {
                    bracketed_paste: parse_tri(
                        op_obj.get("observed_mode")?.get("bracketed_paste")?,
                    )?,
                };
                let res = assess_paste(&bytes, policy, mode, limits).map_err(|e| e.to_string())?;
                observations.push(fmt_assessment(&res));
            }
            "prepare_paste" => {
                let bytes = decode_hex(op_obj.get("bytes_hex")?.as_str()?)?;
                let policy = parse_paste_policy(op_obj.get("policy")?)?;
                let mode = ObservedPasteMode {
                    bracketed_paste: parse_tri(
                        op_obj.get("observed_mode")?.get("bracketed_paste")?,
                    )?,
                };
                let conf = parse_confirmation(op_obj.get("confirmation")?)?;
                let res = prepare_paste(&bytes, policy, mode, conf.as_ref(), limits)
                    .map_err(|e| e.to_string())?;
                match res {
                    PreparePasteResult::Admitted { assessment, plan } => {
                        observations.push(format!(
                            "{{\"assessment\":{},\"plan\":{{\"bytes\":\"{}\",\"framing\":\"{}\"}}}}",
                            fmt_assessment(&assessment),
                            encode_hex(&plan.bytes),
                            fmt_paste_framing(plan.framing)
                        ));
                    }
                    PreparePasteResult::Refused { assessment, code } => {
                        let c = match code {
                            PasteRefusalCode::Rejected => "rejected",
                            PasteRefusalCode::ConfirmationRequired => "confirmation_required",
                            PasteRefusalCode::ConfirmationStale => "confirmation_stale",
                            PasteRefusalCode::ModeChanged => "mode_changed",
                        };
                        observations.push(format!(
                            "{{\"assessment\":{},\"plan\":null,\"code\":\"{c}\"}}",
                            fmt_assessment(&assessment)
                        ));
                    }
                }
            }
            "sanitize_buffer" => {
                let bytes = decode_hex(op_obj.get("bytes_hex")?.as_str()?)?;
                let pol = op_obj.get("policy")?;
                let invalid_utf8_mode = match pol.get("invalid_utf8_mode")?.as_str()? {
                    "replace" => InvalidUtf8Mode::Replace,
                    "omit" => InvalidUtf8Mode::Omit,
                    other => return Err(format!("invalid invalid_utf8_mode '{other}'")),
                };
                let policy = SanitizePolicy {
                    allow_sgr: pol.get("allow_sgr")?.as_bool()?,
                    strip_bidi: pol.get("strip_bidi")?.as_bool()?,
                    invalid_utf8_mode,
                };
                match sanitize_buffer(&bytes, policy, limits) {
                    Ok(proj) => observations.push(fmt_projection(&proj)),
                    Err(Error::BufferOversize) => {
                        observations.push("{\"error\":{\"code\":\"buffer_oversize\"}}".into());
                    }
                    Err(e) => return Err(e.to_string()),
                }
            }
            "project_plain_text" => {
                let bytes = decode_hex(op_obj.get("bytes_hex")?.as_str()?)?;
                match project_plain_text(&bytes, limits) {
                    Ok(proj) => observations.push(fmt_projection(&proj)),
                    Err(Error::BufferOversize) => {
                        observations.push("{\"error\":{\"code\":\"buffer_oversize\"}}".into());
                    }
                    Err(e) => return Err(e.to_string()),
                }
            }
            other => return Err(format!("unknown op '{other}'")),
        }
    }

    Ok(format!(
        "{{\"run_id\":{},\"observations\":[{}]}}",
        escape_json_str(run_id),
        observations.join(",")
    ))
}

// ---------------------------------------------------------------------------
// V2 (Slice 2 detached-session) formatting & execution
// ---------------------------------------------------------------------------

fn fmt_opt_u64_str(v: Option<u64>) -> String {
    match v {
        Some(n) => format!("\"{n}\""),
        None => "null".into(),
    }
}

fn fmt_detached_error(err: &DetachedError) -> String {
    match err {
        DetachedError::OffsetOverflow {
            current_offset,
            attempted_bytes,
            max_offset,
        } => format!(
            "{{\"error\":{{\"code\":\"offset_overflow\",\"current_offset\":\"{current_offset}\",\"attempted_bytes\":{attempted_bytes},\"max_offset\":\"{max_offset}\"}}}}"
        ),
        other => format!("{{\"error\":{{\"code\":\"{}\"}}}}", other.code()),
    }
}

fn fmt_title(t: &TitleUpdate) -> String {
    format!(
        "{{\"text_bytes\":\"{}\",\"truncated\":{},\"source_offset\":\"{}\"}}",
        encode_hex(&t.text_bytes),
        t.truncated,
        t.source_offset
    )
}

fn fmt_kitty_stack(s: &KittyStack) -> String {
    match s {
        KittyStack::Unknown { source_offset } => format!(
            "{{\"status\":\"unknown\",\"source_offset\":{}}}",
            fmt_opt_u64_str(*source_offset)
        ),
        KittyStack::Known {
            entries,
            overflowed,
            source_offset,
        } => {
            let es: Vec<String> = entries.iter().map(|v| v.to_string()).collect();
            format!(
                "{{\"status\":\"known\",\"entries\":[{}],\"overflowed\":{},\"source_offset\":{}}}",
                es.join(","),
                overflowed,
                fmt_opt_u64_str(*source_offset)
            )
        }
    }
}

fn fmt_keyboard(kb: &KeyboardState) -> String {
    let mok_val = match kb.modify_other_keys.value {
        ModifyOtherKeysValue::Unknown => "{\"status\":\"unknown\"}".into(),
        ModifyOtherKeysValue::Known(level) => {
            format!("{{\"status\":\"known\",\"level\":{level}}}")
        }
    };
    format!(
        "{{\"main_stack\":{},\"alt_stack\":{},\"modify_other_keys\":{{\"value\":{mok_val},\"source_offset\":{}}}}}",
        fmt_kitty_stack(&kb.main_stack),
        fmt_kitty_stack(&kb.alt_stack),
        fmt_opt_u64_str(kb.modify_other_keys.source_offset)
    )
}

fn fmt_continuity(c: Continuity) -> &'static str {
    match c {
        Continuity::Complete => "complete",
        Continuity::Gap => "gap",
        Continuity::ResyncRequired => "resync_required",
        Continuity::StaleGeneration => "stale_generation",
    }
}

fn fmt_repaint_reason(r: RepaintReason) -> &'static str {
    match r {
        RepaintReason::StaleGeneration => "stale_generation",
        RepaintReason::NoProvenBoundary => "no_proven_boundary",
        RepaintReason::SizeMismatch => "size_mismatch",
        RepaintReason::HistoryGap => "history_gap",
        RepaintReason::AlternateScreen => "alternate_screen",
        RepaintReason::UnsupportedStateChange => "unsupported_state_change",
    }
}

fn fmt_replay_discard(d: &ReplayDiscardedRange) -> String {
    format!(
        "{{\"start\":\"{}\",\"end\":\"{}\",\"reason\":\"{}\"}}",
        d.start,
        d.end,
        d.reason.as_str()
    )
}

fn fmt_snapshot(s: &SnapshotResult) -> String {
    let sel = match s.selected_interval {
        Some(r) => fmt_range(r),
        None => "null".into(),
    };
    let lost = match s.lost_interval {
        Some(r) => fmt_range(r),
        None => "null".into(),
    };
    let modes_start = match s.modes_at_start {
        Some(m) => fmt_modes(m),
        None => "null".into(),
    };
    let kb_start = match &s.keyboard_at_start {
        Some(kb) => fmt_keyboard(kb),
        None => "null".into(),
    };
    let repaints: Vec<String> = s
        .repaint_reasons
        .iter()
        .map(|r| format!("\"{}\"", fmt_repaint_reason(*r)))
        .collect();
    let discards: Vec<String> = s.discarded_ranges.iter().map(fmt_replay_discard).collect();
    let counts: Vec<String> = s
        .reason_counts
        .iter()
        .filter(|(_, &v)| v > 0)
        .map(|(k, v)| format!("\"{}\":{v}", k.as_str()))
        .collect();
    format!(
        "{{\"generation\":\"{}\",\"earliest_retained\":\"{}\",\"attach_offset\":\"{}\",\"continuity\":\"{}\",\"selected_interval\":{sel},\"lost_interval\":{lost},\"modes_at_start\":{modes_start},\"modes_at_end\":{},\"keyboard_at_start\":{kb_start},\"keyboard_at_end\":{},\"replay_bytes\":\"{}\",\"reconciliation_bytes\":\"{}\",\"next_cursor\":\"{}\",\"pending_suffix_start\":{},\"repaint_required\":{},\"repaint_reasons\":[{}],\"discarded_ranges\":[{}],\"reason_counts\":{{{}}}}}",
        s.generation,
        s.earliest_retained,
        s.attach_offset,
        fmt_continuity(s.continuity),
        fmt_modes(s.modes_at_end),
        fmt_keyboard(&s.keyboard_at_end),
        encode_hex(&s.replay_bytes),
        encode_hex(&s.reconciliation_bytes),
        s.next_cursor,
        fmt_opt_u64_str(s.pending_suffix_start),
        s.repaint_required,
        repaints.join(","),
        discards.join(","),
        counts.join(",")
    )
}

fn fmt_handoff(h: &HandoffResult) -> String {
    let repaints: Vec<String> = h
        .repaint_reasons
        .iter()
        .map(|r| format!("\"{}\"", fmt_repaint_reason(*r)))
        .collect();
    let disc = match &h.discarded_range {
        Some(d) => fmt_replay_discard(d),
        None => "null".into(),
    };
    format!(
        "{{\"emit_bytes\":\"{}\",\"reconciliation_bytes\":\"{}\",\"repaint_required\":{},\"repaint_reasons\":[{}],\"discarded_range\":{disc},\"suppressed\":{}}}",
        encode_hex(&h.emit_bytes),
        encode_hex(&h.reconciliation_bytes),
        h.repaint_required,
        repaints.join(","),
        h.suppressed
    )
}

fn fmt_title_delivery(d: &TitleDelivery) -> String {
    let del = match &d.delivered {
        Some(t) => fmt_title(t),
        None => "null".into(),
    };
    let due = match d.next_due_ms {
        Some(ms) => ms.to_string(),
        None => "null".into(),
    };
    format!("{{\"delivered\":{del},\"next_due_ms\":{due}}}")
}

fn fmt_inbound_event(ev: &InboundEvent) -> String {
    match ev {
        InboundEvent::Keystrokes { range, bytes } => format!(
            "{{\"type\":\"keystrokes\",\"range\":{},\"bytes_hex\":\"{}\"}}",
            fmt_range(*range),
            encode_hex(bytes)
        ),
        InboundEvent::BracketedPaste {
            range,
            payload,
            had_nested_start,
        } => format!(
            "{{\"type\":\"bracketed_paste\",\"range\":{},\"payload_hex\":\"{}\",\"had_nested_start\":{had_nested_start}}}",
            fmt_range(*range),
            encode_hex(payload)
        ),
        InboundEvent::PasteOverflow { range } => format!(
            "{{\"type\":\"paste_overflow\",\"range\":{}}}",
            fmt_range(*range)
        ),
        InboundEvent::UnmatchedPasteEnd { range } => format!(
            "{{\"type\":\"unmatched_paste_end\",\"range\":{}}}",
            fmt_range(*range)
        ),
        InboundEvent::IncompletePaste { range, overflowed } => format!(
            "{{\"type\":\"incomplete_paste\",\"range\":{},\"overflowed\":{overflowed}}}",
            fmt_range(*range)
        ),
    }
}

fn single_error_resp(run_id: &str, err: &DetachedError) -> String {
    format!(
        "{{\"run_id\":{},\"observations\":[{}]}}",
        escape_json_str(run_id),
        fmt_detached_error(err)
    )
}

fn parse_u64_offset(j: &Json) -> Result<u64, DetachedError> {
    j.as_str()
        .map_err(|_| DetachedError::InvalidOrigin)?
        .parse::<u64>()
        .map_err(|_| DetachedError::InvalidOrigin)
}

fn invoke_v2(run_id: &str, req: &Json) -> Result<String, String> {
    let initial_offset = match parse_u64_offset(req.get("initial_offset")?) {
        Ok(v) => v,
        Err(e) => return Ok(single_error_resp(run_id, &e)),
    };
    let inbound_initial_offset = match parse_u64_offset(req.get("inbound_initial_offset")?) {
        Ok(v) => v,
        Err(e) => return Ok(single_error_resp(run_id, &e)),
    };
    let generation = match parse_u64_offset(req.get("generation")?) {
        Ok(v) => v,
        Err(e) => return Ok(single_error_resp(run_id, &e)),
    };

    let lim = req.get("limits")?;
    let limits = Limits {
        max_csi_params: lim.get("max_csi_params")?.as_u64()? as usize,
        max_csi_subparams: lim.get("max_csi_subparams")?.as_u64()? as usize,
        max_intermediates: lim.get("max_intermediates")?.as_u64()? as usize,
        max_control_string_bytes: lim.get("max_control_string_bytes")?.as_u64()? as usize,
        max_paste_bytes: lim.get("max_paste_bytes")?.as_u64()? as usize,
        max_buffer_bytes: lim.get("max_buffer_bytes")?.as_u64()? as usize,
    };

    let dlim = req.get("detached_limits")?;
    let detached_limits = DetachedLimits {
        ring_capacity_bytes: dlim.get("ring_capacity_bytes")?.as_u64()? as usize,
        max_checkpoints: dlim.get("max_checkpoints")?.as_u64()? as usize,
        max_resizes: dlim.get("max_resizes")?.as_u64()? as usize,
        max_viewers: dlim.get("max_viewers")?.as_u64()? as usize,
        max_title_bytes: dlim.get("max_title_bytes")?.as_u64()? as usize,
        max_keyboard_stack_depth: dlim.get("max_keyboard_stack_depth")?.as_u64()? as usize,
        max_inbound_paste_bytes: dlim.get("max_inbound_paste_bytes")?.as_u64()? as usize,
    };

    let knowledge = match req.get("initial_knowledge")?.as_str()? {
        "FreshTerminal" => InitialKnowledge::FreshTerminal,
        "LateAttach" => InitialKnowledge::LateAttach,
        other => return Err(format!("invalid initial_knowledge '{other}'")),
    };
    let c1_mode = match req.get("c1_mode")?.as_str()? {
        "utf8_only" => C1Mode::Utf8Only,
        "raw_8bit_c1" => C1Mode::Raw8BitC1,
        other => return Err(format!("invalid c1_mode '{other}'")),
    };

    let initial_dimensions = match req.get("initial_dimensions")? {
        Json::Null => None,
        obj => {
            let cols = obj.get("cols")?.as_u64()? as u16;
            let rows = obj.get("rows")?.as_u64()? as u16;
            match Dimensions::new(cols, rows) {
                Ok(d) => Some(d),
                Err(e) => return Ok(single_error_resp(run_id, &e)),
            }
        }
    };

    let mut session = match SessionRing::new(
        generation,
        initial_offset,
        c1_mode,
        knowledge,
        initial_dimensions,
        limits,
        detached_limits,
    ) {
        Ok(s) => s,
        Err(e) => return Ok(single_error_resp(run_id, &e)),
    };

    let mut coalescer =
        match TitleCoalescer::new(detached_limits.max_viewers, detached_limits.max_title_bytes) {
            Ok(c) => c,
            Err(e) => return Ok(single_error_resp(run_id, &e)),
        };

    let mut inbound = match InboundSplitter::with_origin(
        inbound_initial_offset,
        detached_limits.max_inbound_paste_bytes,
    ) {
        Ok(i) => i,
        Err(e) => return Ok(single_error_resp(run_id, &e)),
    };

    let mut last_attach: Option<(u64, ReplayPolicy)> = None;

    let ops = req.get("ops")?.as_arr()?;
    let mut observations: Vec<String> = Vec::new();
    for op_obj in ops {
        let op = op_obj.get("op")?.as_str()?;
        match op {
            "feed" => {
                let chunks: Vec<Vec<u8>> = if let Ok(chunks_arr) = op_obj.get("chunks_hex") {
                    let mut v = Vec::new();
                    for item in chunks_arr.as_arr()? {
                        v.push(decode_hex(item.as_str()?)?);
                    }
                    v
                } else {
                    vec![decode_hex(op_obj.get("bytes_hex")?.as_str()?)?]
                };
                let mut all_titles = Vec::new();
                let mut err: Option<DetachedError> = None;
                for chunk in &chunks {
                    match session.feed(chunk) {
                        Ok(titles) => all_titles.extend(titles),
                        Err(e) => {
                            err = Some(e);
                            break;
                        }
                    }
                }
                if let Some(e) = err {
                    observations.push(fmt_detached_error(&e));
                } else {
                    let ts: Vec<String> = all_titles.iter().map(fmt_title).collect();
                    observations.push(format!(
                        "{{\"offset\":\"{}\",\"titles\":[{}]}}",
                        session.offset(),
                        ts.join(",")
                    ));
                }
            }
            "resize" => {
                let cols = op_obj.get("cols")?.as_u64()? as u16;
                let rows = op_obj.get("rows")?.as_u64()? as u16;
                match session.resize(cols, rows) {
                    Ok(()) => observations.push("{\"ok\":true}".into()),
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "mark_gap" => {
                session.mark_gap();
                observations.push("{\"ok\":true}".into());
            }
            "keyboard" => {
                observations.push(fmt_keyboard(session.keyboard()));
            }
            "snapshot" => {
                let requested_cursor = match parse_u64_offset(op_obj.get("requested_cursor")?) {
                    Ok(v) => v,
                    Err(e) => {
                        observations.push(fmt_detached_error(&e));
                        continue;
                    }
                };
                let gen_req = match parse_u64_offset(op_obj.get("generation")?) {
                    Ok(v) => v,
                    Err(e) => {
                        observations.push(fmt_detached_error(&e));
                        continue;
                    }
                };
                let vdims_obj = op_obj.get("viewer_dims")?;
                let cols = vdims_obj.get("cols")?.as_u64()? as u16;
                let rows = vdims_obj.get("rows")?.as_u64()? as u16;
                let viewer_dims = match Dimensions::new(cols, rows) {
                    Ok(d) => d,
                    Err(e) => {
                        observations.push(fmt_detached_error(&e));
                        continue;
                    }
                };
                let pol = op_obj.get("policy")?;
                let invalid_utf8_mode = match pol.get("invalid_utf8_mode")?.as_str()? {
                    "replace" => InvalidUtf8Mode::Replace,
                    "omit" => InvalidUtf8Mode::Omit,
                    other => return Err(format!("invalid invalid_utf8_mode '{other}'")),
                };
                let policy = ReplayPolicy {
                    strip_bidi: pol.get("strip_bidi")?.as_bool()?,
                    invalid_utf8_mode,
                };
                match session.snapshot(gen_req, requested_cursor, viewer_dims, policy) {
                    Ok(snap) => {
                        last_attach = Some((snap.attach_offset, policy));
                        observations.push(fmt_snapshot(&snap));
                    }
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "filter_live_handoff" => {
                let (attach_offset, policy) =
                    last_attach.ok_or("filter_live_handoff called before snapshot")?;
                let unit = session
                    .last_completed_unit()
                    .ok_or("filter_live_handoff called without a completed unit")?;
                let raw_bytes: Option<Vec<u8>> = match op_obj.get("raw_bytes_for_span")? {
                    Json::Null => None,
                    Json::Str(hex) => Some(decode_hex(hex)?),
                    _ => return Err("raw_bytes_for_span must be string or null".into()),
                };
                let res = filter_live_handoff(unit, raw_bytes.as_deref(), attach_offset, policy);
                observations.push(fmt_handoff(&res));
            }
            "register_viewer" => {
                let viewer_id = op_obj.get("viewer_id")?.as_str()?;
                let min_interval_ms = op_obj.get("min_interval_ms")?.as_u64()?;
                match coalescer.register_viewer(viewer_id, min_interval_ms) {
                    Ok(()) => observations.push("{\"ok\":true}".into()),
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "unregister_viewer" => {
                let viewer_id = op_obj.get("viewer_id")?.as_str()?;
                match coalescer.unregister_viewer(viewer_id) {
                    Ok(()) => observations.push("{\"ok\":true}".into()),
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "on_title" => {
                let viewer_id = op_obj.get("viewer_id")?.as_str()?;
                let now_ms = op_obj.get("now_ms")?.as_u64()?;
                let t_obj = op_obj.get("title")?;
                let text_bytes = decode_hex(t_obj.get("text_bytes")?.as_str()?)?;
                let truncated = t_obj.get("truncated")?.as_bool()?;
                let source_offset = match parse_u64_offset(t_obj.get("source_offset")?) {
                    Ok(v) => v,
                    Err(e) => {
                        observations.push(fmt_detached_error(&e));
                        continue;
                    }
                };
                let title = TitleUpdate {
                    text_bytes,
                    truncated,
                    source_offset,
                };
                match coalescer.on_title(viewer_id, title, now_ms) {
                    Ok(del) => observations.push(fmt_title_delivery(&del)),
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "tick" => {
                let viewer_id = op_obj.get("viewer_id")?.as_str()?;
                let now_ms = op_obj.get("now_ms")?.as_u64()?;
                match coalescer.tick(viewer_id, now_ms) {
                    Ok(del) => observations.push(fmt_title_delivery(&del)),
                    Err(e) => observations.push(fmt_detached_error(&e)),
                }
            }
            "inbound_feed" => {
                let chunks: Vec<Vec<u8>> = if let Ok(chunks_arr) = op_obj.get("chunks_hex") {
                    let mut v = Vec::new();
                    for item in chunks_arr.as_arr()? {
                        v.push(decode_hex(item.as_str()?)?);
                    }
                    v
                } else {
                    vec![decode_hex(op_obj.get("bytes_hex")?.as_str()?)?]
                };
                let mut all_events = Vec::new();
                let mut err: Option<DetachedError> = None;
                for chunk in &chunks {
                    match inbound.feed(chunk) {
                        Ok(evs) => all_events.extend(evs),
                        Err(e) => {
                            err = Some(e);
                            break;
                        }
                    }
                }
                if let Some(e) = err {
                    observations.push(fmt_detached_error(&e));
                } else {
                    let evs: Vec<String> = all_events.iter().map(fmt_inbound_event).collect();
                    observations.push(format!(
                        "{{\"inbound_offset\":\"{}\",\"events\":[{}],\"finished\":{}}}",
                        inbound.offset(),
                        evs.join(","),
                        inbound.is_finished()
                    ));
                }
            }
            "inbound_finish" => {
                let evs = inbound.finish();
                let evs_str: Vec<String> = evs.iter().map(fmt_inbound_event).collect();
                observations.push(format!(
                    "{{\"inbound_offset\":\"{}\",\"events\":[{}],\"finished\":{}}}",
                    inbound.offset(),
                    evs_str.join(","),
                    inbound.is_finished()
                ));
            }
            other => return Err(format!("unknown v2 op '{other}'")),
        }
    }

    Ok(format!(
        "{{\"run_id\":{},\"observations\":[{}]}}",
        escape_json_str(run_id),
        observations.join(",")
    ))
}

fn main() {
    let mut input = String::new();
    if let Err(e) = io::stdin().read_to_string(&mut input) {
        eprintln!("adapter stdin read error: {e}");
        std::process::exit(2);
    }
    let trimmed = input.trim();
    let mut parser = Parser::new(trimmed);
    let envelope = match parser.parse_value() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("adapter json parse error: {e}");
            std::process::exit(2);
        }
    };
    match invoke(&envelope) {
        Ok(resp) => {
            let mut stdout = io::stdout().lock();
            if writeln!(stdout, "{resp}").is_err() {
                std::process::exit(2);
            }
        }
        Err(e) => {
            eprintln!("adapter invoke error: {e}");
            std::process::exit(1);
        }
    }
}
