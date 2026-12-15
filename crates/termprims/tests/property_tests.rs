// SPDX-License-Identifier: MIT OR Apache-2.0

//! Native deterministic property and chunk-partition tests for `termprims`.
//!
//! Exercises public library entry points directly (bypassing the JSON adapter).

#![forbid(unsafe_code)]

use termprims::{
    assess_paste, prepare_paste, project_plain_text, sanitize_buffer, ByteRange, C1Mode,
    CharPolicy, Event, InitialKnowledge, InvalidUtf8Mode, Limits, ObservedPasteMode,
    PasteConfirmation, PasteDecision, PasteFraming, PastePolicy, PasteReason, PasteRefusalCode,
    PreparePasteResult, SanitizePolicy, StreamObserver, TriState, MAX_OFFSET,
};

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

fn normalize_events(events: Vec<Event>) -> Vec<Event> {
    let mut out: Vec<Event> = Vec::with_capacity(events.len());
    for ev in events {
        if let Event::Text { range, bytes } = ev {
            if let Some(Event::Text {
                range: prev_range,
                bytes: prev_bytes,
            }) = out.last_mut()
            {
                if prev_range.end == range.start {
                    prev_range.end = range.end;
                    prev_bytes.extend_from_slice(&bytes);
                    continue;
                }
            }
            out.push(Event::Text { range, bytes });
        } else {
            out.push(ev);
        }
    }
    out
}

fn gen_stream_bytes(rng: &mut Rng, len: usize) -> Vec<u8> {
    const TOKENS: &[&[u8]] = &[
        b"hello",
        b" ",
        b"\t",
        b"\n",
        b"\r\n",
        b"\x07",
        b"\x18",
        b"\x1a",
        b"\x7f",
        b"\x1b[31m",
        b"\x1b[0m",
        b"\x1b[?2004h",
        b"\x1b[?2004l",
        b"\x1b[?2026h",
        b"\x1b[?2026l",
        b"\x1b[?1000;1006h",
        b"\x1b[?1002h",
        b"\x1b[c",
        b"\x1b[6n",
        b"\x1b[>q",
        b"\x1b[?u",
        b"\x1b]0;title\x07",
        b"\x1b]11;?\x1b\\",
        b"\x1b]52;c;?\x1b\\",
        b"\x1b]52;c;SGVsbG8=\x1b\\",
        b"\x1bP+q544e\x1b\\",
        b"\x1bP$qm\x1b\\",
        b"\x1b_apc\x1b\\",
        b"\x1bc",
        b"\x1b[!p",
        b"\x1b[1;2;3;4;5m",
        b"\x1b[38:2::255:0:0m",
        "\u{2014}".as_bytes(),
        "\u{00e9}".as_bytes(),
        "\u{009b}200~".as_bytes(),
        "\u{202e}".as_bytes(),
        b"\x9b31m",
        b"\x9d0;t\x9c",
        b"\x80",
        b"\xa0",
        b"\xc0\xaf",
        b"\xed\xa0\x80",
        b"\xf4\x90\x80\x80",
    ];
    let mut out = Vec::with_capacity(len);
    while out.len() < len {
        if rng.usize(4) == 0 {
            out.push((rng.next_u64() & 0xff) as u8);
        } else {
            let tok = TOKENS[rng.usize(TOKENS.len())];
            out.extend_from_slice(tok);
        }
    }
    out.truncate(len);
    out
}

#[test]
fn chunk_partition_invariance_2000_trials() {
    let mut rng = Rng::new(0x5445_524D_5052_494D);
    let small_limits = Limits {
        max_csi_params: 3,
        max_csi_subparams: 2,
        max_intermediates: 2,
        max_control_string_bytes: 16,
        max_paste_bytes: 1024,
        max_buffer_bytes: 4096,
    };

    for trial in 0..2000 {
        let len = rng.usize(96);
        let input = gen_stream_bytes(&mut rng, len);
        let c1_mode = if trial % 2 == 0 {
            C1Mode::Utf8Only
        } else {
            C1Mode::Raw8BitC1
        };
        let knowledge = if trial % 3 == 0 {
            InitialKnowledge::LateAttach
        } else {
            InitialKnowledge::FreshTerminal
        };
        let limits = if trial % 5 == 0 {
            small_limits
        } else {
            Limits::default()
        };

        // 1. Unsplit reference run
        let mut ref_obs = StreamObserver::with_origin(0, c1_mode, knowledge, true, limits).unwrap();
        let mut ref_events = ref_obs.feed(&input).unwrap();
        ref_events.extend(ref_obs.finish());
        let ref_norm = normalize_events(ref_events);

        // 2. Byte-at-a-time run
        let mut byte_obs =
            StreamObserver::with_origin(0, c1_mode, knowledge, true, limits).unwrap();
        let mut byte_events = Vec::new();
        for b in &input {
            byte_events.extend(byte_obs.feed(std::slice::from_ref(b)).unwrap());
        }
        byte_events.extend(byte_obs.finish());
        let byte_norm = normalize_events(byte_events);

        assert_eq!(ref_norm, byte_norm, "bytewise mismatch on trial {trial}");
        assert_eq!(ref_obs.offset(), byte_obs.offset());
        assert_eq!(ref_obs.modes(), byte_obs.modes());

        // 3. Random chunk partition run (including empty chunks)
        let mut rand_obs =
            StreamObserver::with_origin(0, c1_mode, knowledge, true, limits).unwrap();
        let mut rand_events = Vec::new();
        let mut idx = 0;
        while idx < input.len() {
            let max_step = (input.len() - idx).min(11);
            let step = rng.usize(max_step + 1);
            rand_events.extend(rand_obs.feed(&input[idx..idx + step]).unwrap());
            idx += step;
        }
        rand_events.extend(rand_obs.finish());
        let rand_norm = normalize_events(rand_events);

        assert_eq!(
            ref_norm, rand_norm,
            "random partition mismatch on trial {trial}"
        );
        assert_eq!(ref_obs.offset(), rand_obs.offset());
        assert_eq!(ref_obs.modes(), rand_obs.modes());
    }
}

#[test]
fn projection_invariants_and_historical_query_suppression() {
    let mut rng = Rng::new(0x1337_C0DE_CAFE_BEEF);
    let limits = Limits::default();
    for trial in 0..1000 {
        let len = rng.usize(128);
        let input = gen_stream_bytes(&mut rng, len);
        let policy = SanitizePolicy {
            allow_sgr: trial % 2 == 0,
            invalid_utf8_mode: if trial % 3 == 0 {
                InvalidUtf8Mode::Omit
            } else {
                InvalidUtf8Mode::Replace
            },
            strip_bidi: trial % 5 != 0,
        };
        let proj = sanitize_buffer(&input, policy, limits).unwrap();
        assert!(
            std::str::from_utf8(&proj.output_bytes).is_ok(),
            "sanitized output must be valid UTF-8 on trial {trial}"
        );
        // Discarded ranges must be strictly non-overlapping and sorted.
        for w in proj.discarded_ranges.windows(2) {
            assert!(
                w[0].end <= w[1].start,
                "overlapping discard ranges on trial {trial}: {:?} vs {:?}",
                w[0],
                w[1]
            );
        }
        // reason_counts must equal exact tally of discarded_ranges.
        let total_counted: usize = proj.reason_counts.values().sum();
        assert_eq!(total_counted, proj.discarded_ranges.len());

        // Plain-text projection must also be valid UTF-8 and contain no ESC.
        let plain = project_plain_text(&input, limits).unwrap();
        assert!(std::str::from_utf8(&plain.output_bytes).is_ok());
        assert!(!plain.output_bytes.contains(&0x1B));
    }
}

#[test]
fn paste_invariants_and_framing_bounds() {
    let mut rng = Rng::new(0xABCD_1234_5678_90EF);
    let limits = Limits::default();
    let policy = PastePolicy::default();
    for trial in 0..1000 {
        let len = rng.usize(96);
        let input = gen_stream_bytes(&mut rng, len);
        let mode = ObservedPasteMode {
            bracketed_paste: match trial % 3 {
                0 => TriState::Unknown,
                1 => TriState::Known(false),
                _ => TriState::Known(true),
            },
        };
        let a1 = assess_paste(&input, policy, mode, limits).unwrap();
        let a2 = assess_paste(&input, policy, mode, limits).unwrap();
        assert_eq!(a1, a2, "assess_paste must be deterministic");

        if a1.decision == PasteDecision::Reject {
            assert!(a1.proposed_content.is_none());
            assert_eq!(a1.framing, PasteFraming::None);
            let prep = prepare_paste(&input, policy, mode, None, limits).unwrap();
            assert!(matches!(
                prep,
                PreparePasteResult::Refused {
                    code: PasteRefusalCode::Rejected,
                    ..
                }
            ));
        } else {
            assert_eq!(a1.proposed_content.as_deref(), Some(input.as_slice()));
            if mode.bracketed_paste == TriState::Unknown {
                assert_eq!(a1.framing, PasteFraming::Unframed);
            }
            let conf = PasteConfirmation {
                expected_decision: a1.decision,
                expected_framing: a1.framing,
                expected_reasons: a1.reasons.clone(),
            };
            let prep = prepare_paste(&input, policy, mode, Some(&conf), limits).unwrap();
            match prep {
                PreparePasteResult::Admitted { plan, .. } => {
                    if plan.framing == PasteFraming::Bracketed {
                        assert!(plan.bytes.starts_with(b"\x1b[200~"));
                        assert!(plan.bytes.ends_with(b"\x1b[201~"));
                        assert_eq!(plan.bytes.len(), input.len() + 12);
                    } else {
                        assert_eq!(plan.bytes, input);
                    }
                }
                PreparePasteResult::Refused { .. } => {
                    panic!("matching confirmation should admit on trial {trial}");
                }
            }
        }
    }
}

#[test]
fn paste_del_and_offset_overflow_boundaries() {
    let limits = Limits::default();
    let res = assess_paste(
        b"abc\x7fdef",
        PastePolicy::default(),
        ObservedPasteMode {
            bracketed_paste: TriState::Known(true),
        },
        limits,
    )
    .unwrap();
    assert_eq!(res.decision, PasteDecision::Reject);
    assert_eq!(res.reasons, vec![PasteReason::ForbiddenC0Control]);

    // Allow policy for bidi/invisible still records reason + affected_ranges (PST-04 parity with TS)
    let allow_policy = PastePolicy {
        bidi_policy: CharPolicy::Allow,
        invisible_format_policy: CharPolicy::Allow,
        ..PastePolicy::default()
    };
    let res_allow = assess_paste(
        "a\u{202E}b\u{200B}c".as_bytes(),
        allow_policy,
        ObservedPasteMode {
            bracketed_paste: TriState::Known(true),
        },
        limits,
    )
    .unwrap();
    assert_eq!(res_allow.decision, PasteDecision::Allow);
    assert_eq!(
        res_allow.reasons,
        vec![PasteReason::BidiOverride, PasteReason::InvisibleFormatChar]
    );
    assert_eq!(res_allow.affected_ranges.len(), 2);
    assert_eq!(
        (
            res_allow.affected_ranges[0].start,
            res_allow.affected_ranges[0].end
        ),
        (1, 4)
    );
    assert_eq!(
        (
            res_allow.affected_ranges[1].start,
            res_allow.affected_ranges[1].end
        ),
        (5, 8)
    );

    let mut obs = StreamObserver::with_origin(
        MAX_OFFSET - 2,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        false,
        limits,
    )
    .unwrap();
    let err = obs.feed(b"abc").unwrap_err();
    assert!(matches!(err, termprims::Error::OffsetOverflow { .. }));
    assert_eq!(obs.offset(), MAX_OFFSET - 2);
    let evs = obs.feed(b"ab").unwrap();
    assert_eq!(
        evs,
        vec![Event::Text {
            range: ByteRange::new(MAX_OFFSET - 2, MAX_OFFSET),
            bytes: b"ab".to_vec()
        }]
    );
    assert_eq!(obs.offset(), MAX_OFFSET);
}

#[test]
fn dcs_query_refuses_embedded_c0_or_del() {
    let limits = Limits::default();
    let mut obs = StreamObserver::with_origin(
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        false,
        limits,
    )
    .unwrap();
    // ESC P \x07 + q 544e ESC \ (embedded BEL in dcs_entry -> must NOT match xtgettcap query)
    let evs1 = obs.feed(b"\x1bP\x07+q544e\x1b\\").unwrap();
    assert!(
        evs1.iter().any(|e| matches!(
            e,
            Event::Dcs {
                had_embedded_c0_or_del: true,
                ..
            }
        )),
        "expected Event::Dcs with had_embedded_c0_or_del=true, got {evs1:?}"
    );
    assert!(!evs1.iter().any(|e| matches!(e, Event::Query { .. })));

    // ESC P \x7f $ q m ESC \ (embedded DEL in dcs_entry -> must NOT match decrqss query)
    let evs2 = obs.feed(b"\x1bP\x7f$qm\x1b\\").unwrap();
    assert!(
        evs2.iter().any(|e| matches!(
            e,
            Event::Dcs {
                had_embedded_c0_or_del: true,
                ..
            }
        )),
        "expected Event::Dcs with had_embedded_c0_or_del=true, got {evs2:?}"
    );
    assert!(!evs2.iter().any(|e| matches!(e, Event::Query { .. })));
}
