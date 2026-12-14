// SPDX-License-Identifier: MIT OR Apache-2.0

//! Native property, fuzz-style chunk-partition, and boundary tests for
//! Slice 2 detached-session primitives (`SessionRing`, `KeyboardTracker`,
//! `TitleCoalescer`, `InboundSplitter`, `filter_live_handoff`).

#![forbid(unsafe_code)]

use termprims::{
    filter_live_handoff, C1Mode, Continuity, DetachedError, DetachedLimits, Dimensions,
    InboundEvent, InboundSplitter, InitialKnowledge, InvalidUtf8Mode, KeyboardTracker, KittyStack,
    Limits, ModifyOtherKeysValue, RepaintReason, ReplayPolicy, SessionRing, StreamObserver,
    TitleCoalescer, TitleUpdate, TriState, MAX_OFFSET, MAX_SAFE_CAPACITY,
};

struct XorShift64(u64);

impl XorShift64 {
    fn new(seed: u64) -> Self {
        Self(seed.max(1))
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

fn default_policy() -> ReplayPolicy {
    ReplayPolicy {
        strip_bidi: true,
        invalid_utf8_mode: InvalidUtf8Mode::Replace,
    }
}

fn make_corpus(rng: &mut XorShift64, units: usize) -> Vec<u8> {
    let fragments: &[&[u8]] = &[
        b"hello world\r\n",
        b"\x1b[31mred\x1b[0m",
        b"\x1b[?2004h",
        b"\x1b[?2004l",
        b"\x1b[?1049h",
        b"\x1b[?1049l",
        b"\x1b[>1u",
        b"\x1b[>5u",
        b"\x1b[<1u",
        b"\x1b[=3;1u",
        b"\x1b[>4;2m",
        b"\x1b[>4;0m",
        b"\x1b]0;build ok\x07",
        b"\x1b]2;tab-title\x1b\\",
        b"\x1b[c",
        b"\x1b[6n",
        b"\x1b[!p",
        b"\x1bc",
        b"\x1b]52;c;?\x07",
        b"\xe2\x80\xaeabc",
        b"\xff\xfe",
        b"plain-text-1234567890",
    ];
    let mut out = Vec::new();
    for _ in 0..units {
        out.extend_from_slice(fragments[rng.next_usize(fragments.len())]);
    }
    out
}

#[test]
fn session_ring_chunk_partition_and_eviction_match_reference() {
    let limits = Limits::default();
    let dlimits = DetachedLimits {
        ring_capacity_bytes: 96,
        max_checkpoints: 4,
        max_resizes: 4,
        ..DetachedLimits::default()
    };
    let dims = Dimensions::new(80, 24).unwrap();
    let policy = default_policy();

    for seed in 1u64..=200 {
        let mut rng = XorShift64::new(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        let origin = if seed % 4 == 0 {
            MAX_SAFE_CAPACITY + seed * 17
        } else {
            seed * 3
        };
        let stream = make_corpus(&mut rng, 18);

        // Reference non-evicting observer + keyboard tracker
        let mut ref_obs = StreamObserver::with_origin(
            origin,
            C1Mode::Utf8Only,
            InitialKnowledge::FreshTerminal,
            true,
            limits,
        )
        .unwrap();
        let mut ref_kb = KeyboardTracker::new(
            InitialKnowledge::FreshTerminal,
            dlimits.max_keyboard_stack_depth,
        )
        .unwrap();
        let evs = ref_obs.feed(&stream).unwrap();
        for ev in &evs {
            ref_kb.apply_event(ev, &ref_obs.modes());
        }

        // Unsplit ring
        let mut ring_unsplit = SessionRing::new(
            1,
            origin,
            C1Mode::Utf8Only,
            InitialKnowledge::FreshTerminal,
            Some(dims),
            limits,
            dlimits,
        )
        .unwrap();
        let titles_unsplit = ring_unsplit.feed(&stream).unwrap();

        // Randomly chunked ring
        let mut ring_chunked = SessionRing::new(
            1,
            origin,
            C1Mode::Utf8Only,
            InitialKnowledge::FreshTerminal,
            Some(dims),
            limits,
            dlimits,
        )
        .unwrap();
        let mut titles_chunked = Vec::new();
        let mut pos = 0;
        while pos < stream.len() {
            let step = 1 + rng.next_usize(7);
            let end = (pos + step).min(stream.len());
            titles_chunked.extend(ring_chunked.feed(&stream[pos..end]).unwrap());
            pos = end;
        }

        assert_eq!(titles_unsplit, titles_chunked, "seed={seed}");
        assert_eq!(ring_unsplit.offset(), ring_chunked.offset(), "seed={seed}");
        assert_eq!(
            ring_unsplit.earliest_retained(),
            ring_chunked.earliest_retained(),
            "seed={seed}"
        );
        assert_eq!(ring_unsplit.modes(), ring_chunked.modes(), "seed={seed}");
        assert_eq!(
            ring_unsplit.keyboard(),
            ring_chunked.keyboard(),
            "seed={seed}"
        );

        // Final modes and offset must match non-evicting reference
        assert_eq!(ring_unsplit.offset(), ref_obs.offset(), "seed={seed}");
        assert_eq!(ring_unsplit.modes(), ref_obs.modes(), "seed={seed}");

        // Snapshots at origin, earliest_retained, and current offset must be identical
        for cursor in [
            origin,
            ring_unsplit.earliest_retained(),
            ring_unsplit.offset(),
        ] {
            let s1 = ring_unsplit.snapshot(1, cursor, dims, policy).unwrap();
            let s2 = ring_chunked.snapshot(1, cursor, dims, policy).unwrap();
            assert_eq!(s1, s2, "seed={seed} cursor={cursor}");
        }
    }
}

#[test]
fn session_ring_high_offset_overflow_is_atomic() {
    let origin = MAX_OFFSET - 5;
    let dims = Dimensions::new(80, 24).unwrap();
    let mut ring = SessionRing::new(
        7,
        origin,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        Some(dims),
        Limits::default(),
        DetachedLimits::default(),
    )
    .unwrap();

    ring.feed(b"abc").unwrap();
    let before_off = ring.offset();
    let before_modes = ring.modes();
    let before_kb = ring.keyboard().clone();

    let err = ring.feed(b"\x1b[?2004h").unwrap_err();
    assert_eq!(
        err,
        DetachedError::OffsetOverflow {
            current_offset: MAX_OFFSET - 2,
            attempted_bytes: 8,
            max_offset: MAX_OFFSET,
        }
    );
    assert_eq!(ring.offset(), before_off);
    assert_eq!(ring.modes(), before_modes);
    assert_eq!(ring.keyboard(), &before_kb);
}

#[test]
fn session_ring_max_checkpoints_one_and_straddling_eviction() {
    let limits = Limits::default();
    let dlimits = DetachedLimits {
        ring_capacity_bytes: 16,
        max_checkpoints: 1,
        ..DetachedLimits::default()
    };
    let dims = Dimensions::new(80, 24).unwrap();
    let mut ring = SessionRing::new(
        1,
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        Some(dims),
        limits,
        dlimits,
    )
    .unwrap();

    // Feed enough bytes so an escape sequence straddles earliest_retained
    // 10 + 8 + 10 = 28 bytes; ring_capacity=16 -> earliest_retained=12 (inside \x1b[?2004h)
    ring.feed(b"0123456789\x1b[?2004hABCDEFGHIJ").unwrap();
    let snap = ring.snapshot(1, 0, dims, default_policy()).unwrap();
    assert_eq!(snap.continuity, Continuity::Gap);
    assert!(snap.repaint_required);
    assert!(snap.repaint_reasons.contains(&RepaintReason::HistoryGap));
    assert_eq!(snap.replay_bytes, b"ABCDEFGHIJ");
    assert_eq!(
        snap.modes_at_end.bracketed_paste.value,
        TriState::Known(true)
    );
}

#[test]
fn session_ring_snapshot_and_live_handoff_straddling_span() {
    let dims = Dimensions::new(80, 24).unwrap();
    let mut ring = SessionRing::new(
        1,
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        Some(dims),
        Limits::default(),
        DetachedLimits::default(),
    )
    .unwrap();

    // Feed partial CSI before snapshot
    ring.feed(b"hi\x1b[31").unwrap();
    let snap = ring.snapshot(1, 0, dims, default_policy()).unwrap();
    assert_eq!(snap.pending_suffix_start, Some(2));
    assert_eq!(snap.next_cursor, 2);
    assert_eq!(snap.attach_offset, 6);

    // Complete CSI after snapshot
    ring.feed(b"m").unwrap();
    let unit = ring.last_completed_unit().unwrap();

    // With full raw span provided
    let h_with_raw = filter_live_handoff(
        unit,
        Some(b"\x1b[31m"),
        snap.attach_offset,
        default_policy(),
    );
    assert_eq!(h_with_raw.emit_bytes, b"\x1b[31m");
    assert!(!h_with_raw.suppressed);

    // With unavailable span (null)
    let h_null = filter_live_handoff(unit, None, snap.attach_offset, default_policy());
    assert!(h_null.emit_bytes.is_empty());
    assert!(h_null.suppressed);
    assert!(h_null.repaint_required);
    assert!(h_null
        .repaint_reasons
        .contains(&RepaintReason::NoProvenBoundary));
}

#[test]
fn keyboard_tracker_overflow_underflow_and_resets() {
    let mut obs = StreamObserver::new(
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        true,
        Limits::default(),
    )
    .unwrap();
    let mut kb = KeyboardTracker::new(InitialKnowledge::FreshTerminal, 2).unwrap();

    for chunk in [
        &b"\x1b[>1u"[..],
        b"\x1b[>2u",
        b"\x1b[>3u", // overflows depth=2
    ] {
        let evs = obs.feed(chunk).unwrap();
        for ev in &evs {
            kb.apply_event(ev, &obs.modes());
        }
    }
    match &kb.state().main_stack {
        KittyStack::Known {
            entries,
            overflowed,
            ..
        } => {
            assert_eq!(entries, &[2, 3]);
            assert!(*overflowed);
        }
        other => panic!("expected known stack, got {other:?}"),
    }

    // Pop from an overflowed stack -> transitions to Unknown (KBD-01)
    let evs = obs.feed(b"\x1b[<5u").unwrap();
    for ev in &evs {
        kb.apply_event(ev, &obs.modes());
    }
    assert!(matches!(
        &kb.state().main_stack,
        KittyStack::Unknown {
            source_offset: Some(_)
        }
    ));

    // modifyOtherKeys level 2 then RIS resets both stacks and modifyOtherKeys
    let evs = obs.feed(b"\x1b[>4;2m\x1bc").unwrap();
    for ev in &evs {
        kb.apply_event(ev, &obs.modes());
    }
    assert_eq!(
        kb.state().modify_other_keys.value,
        ModifyOtherKeysValue::Known(0)
    );
    assert!(matches!(
        &kb.state().main_stack,
        KittyStack::Known {
            entries,
            overflowed: false,
            ..
        } if entries.is_empty()
    ));
    assert!(matches!(
        &kb.state().alt_stack,
        KittyStack::Known {
            entries,
            overflowed: false,
            ..
        } if entries.is_empty()
    ));
}

#[test]
fn title_coalescer_clock_limits_and_dedup() {
    let mut c = TitleCoalescer::new(2, 16).unwrap();
    c.register_viewer("v1", 100).unwrap();
    c.register_viewer("v2", 0).unwrap();
    assert_eq!(
        c.register_viewer("v3", 10),
        Err(DetachedError::ViewerLimitExceeded)
    );
    assert_eq!(
        c.register_viewer("v1", 10),
        Err(DetachedError::DuplicateViewer)
    );

    let t1 = TitleUpdate {
        text_bytes: b"one".to_vec(),
        truncated: false,
        source_offset: 10,
    };
    let d1 = c.on_title("v1", t1.clone(), 1000).unwrap();
    assert_eq!(d1.delivered, Some(t1.clone()));
    assert_eq!(d1.next_due_ms, None);

    // Same title within interval -> deduped, no pending
    let d_dup = c.on_title("v1", t1, 1020).unwrap();
    assert_eq!(d_dup.delivered, None);
    assert_eq!(d_dup.next_due_ms, None);

    // New title within interval -> coalesced until 1100
    let t2 = TitleUpdate {
        text_bytes: b"two".to_vec(),
        truncated: false,
        source_offset: 20,
    };
    let d2 = c.on_title("v1", t2.clone(), 1050).unwrap();
    assert_eq!(d2.delivered, None);
    assert_eq!(d2.next_due_ms, Some(1100));

    // Backward clock rejected
    assert_eq!(c.tick("v1", 1049), Err(DetachedError::BackwardClock));
    // Clock > MAX_SAFE_CAPACITY rejected
    assert_eq!(
        c.tick("v1", MAX_SAFE_CAPACITY + 1),
        Err(DetachedError::InvalidClock)
    );

    // Tick at 1100 delivers t2
    let d3 = c.tick("v1", 1100).unwrap();
    assert_eq!(d3.delivered, Some(t2));
    assert_eq!(d3.next_due_ms, None);

    // Invalid title (invalid UTF-8 and oversize) rejected
    let bad_utf8 = TitleUpdate {
        text_bytes: vec![0xff, 0xfe],
        truncated: false,
        source_offset: 30,
    };
    assert_eq!(
        c.on_title("v2", bad_utf8, 0),
        Err(DetachedError::InvalidTitle)
    );
    let too_long = TitleUpdate {
        text_bytes: vec![b'a'; 17],
        truncated: false,
        source_offset: 31,
    };
    assert_eq!(
        c.on_title("v2", too_long, 0),
        Err(DetachedError::InvalidTitle)
    );
}

#[test]
fn inbound_splitter_byte_by_byte_and_overflow() {
    let input = b"ab\x1b[200~hello\x1b[200~world\x1b[201~xy\x1b[201~z";
    let mut full = InboundSplitter::with_origin(100, 64).unwrap();
    let mut evs_full = full.feed(input).unwrap();
    evs_full.extend(full.finish());

    let mut bytewise = InboundSplitter::with_origin(100, 64).unwrap();
    let mut evs_byte = Vec::new();
    for b in input {
        evs_byte.extend(bytewise.feed(&[*b]).unwrap());
    }
    evs_byte.extend(bytewise.finish());

    // Coalesce adjacent keystroke spans before comparing
    let coalesce = |evs: Vec<InboundEvent>| -> Vec<InboundEvent> {
        let mut out: Vec<InboundEvent> = Vec::new();
        for ev in evs {
            if let (
                Some(InboundEvent::Keystrokes {
                    range: pr,
                    bytes: pb,
                }),
                InboundEvent::Keystrokes { range, bytes },
            ) = (out.last_mut(), &ev)
            {
                if pr.end == range.start {
                    pr.end = range.end;
                    pb.extend_from_slice(bytes);
                    continue;
                }
            }
            out.push(ev);
        }
        out
    };
    assert_eq!(coalesce(evs_full), coalesce(evs_byte));
    assert_eq!(full.offset(), bytewise.offset());
    assert!(bytewise.is_finished());

    // Overflow + stream_finished + high-offset overflow rollback
    let mut small = InboundSplitter::with_origin(MAX_OFFSET - 3, 4).unwrap();
    assert_eq!(
        small.feed(b"1234"),
        Err(DetachedError::OffsetOverflow {
            current_offset: MAX_OFFSET - 3,
            attempted_bytes: 4,
            max_offset: MAX_OFFSET,
        })
    );
    assert_eq!(small.offset(), MAX_OFFSET - 3);
    small.finish();
    assert_eq!(small.feed(b"a"), Err(DetachedError::StreamFinished));
}

#[test]
fn untracked_and_mixed_decset_set_suppressed_control_and_unsupported_state_change() {
    let dims = Dimensions::new(80, 24).unwrap();
    let policy = default_policy();

    // 1. Wholly untracked DECSET (?1005h) in snapshot replay
    let mut ring = SessionRing::new(
        1,
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::FreshTerminal,
        Some(dims),
        Limits::default(),
        DetachedLimits::default(),
    )
    .unwrap();
    ring.feed(b"hello\x1b[?1005hworld").unwrap();
    let snap = ring.snapshot(1, 0, dims, policy).unwrap();
    assert_eq!(snap.replay_bytes, b"helloworld");
    assert!(snap.reconciliation_bytes.is_empty());
    assert!(snap.repaint_required);
    assert_eq!(
        snap.repaint_reasons,
        vec![RepaintReason::UnsupportedStateChange]
    );
    assert_eq!(snap.discarded_ranges.len(), 1);
    assert_eq!(
        snap.discarded_ranges[0].reason,
        termprims::ReplayDiscardReason::SuppressedControl
    );

    // 2. Mixed tracked + untracked DECSET (?25;1005h) in snapshot replay (LateAttach so ?25h reconciles)
    let mut ring2 = SessionRing::new(
        1,
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::LateAttach,
        Some(dims),
        Limits::default(),
        DetachedLimits::default(),
    )
    .unwrap();
    ring2.feed(b"X\x1b[?25;1005hY").unwrap();
    let snap2 = ring2.snapshot(1, 0, dims, policy).unwrap();
    assert_eq!(snap2.replay_bytes, b"XY");
    assert_eq!(snap2.reconciliation_bytes, b"\x1b[?25h\x1b[?2026l");
    assert!(snap2.repaint_required);
    assert_eq!(
        snap2.repaint_reasons,
        vec![RepaintReason::UnsupportedStateChange]
    );
    assert_eq!(snap2.discarded_ranges.len(), 1);
    assert_eq!(
        snap2.discarded_ranges[0].reason,
        termprims::ReplayDiscardReason::SuppressedControl
    );

    // 3. Mixed tracked + untracked DECSET (?25;1005h) straddling attach_offset in live handoff (SNP-02)
    let mut ring3 = SessionRing::new(
        1,
        0,
        C1Mode::Utf8Only,
        InitialKnowledge::LateAttach,
        Some(dims),
        Limits::default(),
        DetachedLimits::default(),
    )
    .unwrap();
    ring3.feed(b"\x1b[?25;").unwrap();
    let snap3 = ring3.snapshot(1, 0, dims, policy).unwrap();
    ring3.feed(b"1005h").unwrap();
    let unit = ring3.last_completed_unit().unwrap();
    let handoff = filter_live_handoff(unit, Some(b"\x1b[?25;1005h"), snap3.attach_offset, policy);
    assert!(handoff.emit_bytes.is_empty());
    assert_eq!(handoff.reconciliation_bytes, b"\x1b[?25h\x1b[?2026l");
    assert!(handoff.repaint_required);
    assert_eq!(
        handoff.repaint_reasons,
        vec![RepaintReason::UnsupportedStateChange]
    );
    assert_eq!(
        handoff.discarded_range.unwrap().reason,
        termprims::ReplayDiscardReason::SuppressedControl
    );
}

#[test]
fn component_constructors_enforce_zero_and_ceiling_limits() {
    assert_eq!(
        TitleCoalescer::new(0, 16).unwrap_err(),
        DetachedError::InvalidLimits
    );
    assert_eq!(
        TitleCoalescer::new(usize::MAX, 16).unwrap_err(),
        DetachedError::InvalidLimits
    );
    assert_eq!(
        TitleCoalescer::new(1, 0).unwrap_err(),
        DetachedError::InvalidLimits
    );
    assert_eq!(
        TitleCoalescer::new(1, usize::MAX).unwrap_err(),
        DetachedError::InvalidLimits
    );

    assert_eq!(
        KeyboardTracker::new(InitialKnowledge::FreshTerminal, 0).unwrap_err(),
        DetachedError::InvalidLimits
    );
    assert_eq!(
        KeyboardTracker::new(InitialKnowledge::FreshTerminal, usize::MAX).unwrap_err(),
        DetachedError::InvalidLimits
    );

    assert_eq!(
        InboundSplitter::with_origin(0, 0).unwrap_err(),
        DetachedError::InvalidLimits
    );
    assert_eq!(
        InboundSplitter::with_origin(0, usize::MAX).unwrap_err(),
        DetachedError::InvalidLimits
    );

    // Oversized restored Kitty stack rejected by KeyboardTracker::from_state
    let oversized = termprims::KeyboardState {
        main_stack: KittyStack::Known {
            entries: vec![1, 2, 3],
            overflowed: false,
            source_offset: None,
        },
        alt_stack: KittyStack::Known {
            entries: vec![],
            overflowed: false,
            source_offset: None,
        },
        modify_other_keys: termprims::ModifyOtherKeys {
            value: ModifyOtherKeysValue::Known(0),
            source_offset: None,
        },
    };
    assert_eq!(
        KeyboardTracker::from_state(oversized, 2).unwrap_err(),
        DetachedError::InvalidLimits
    );
}

#[test]
fn title_truncation_stops_at_first_non_fitting_scalar_or_replacement() {
    // "€a" (3 bytes + 1 byte) at cap 2 -> empty prefix, truncated = true
    let t_wide = termprims::extract_title("€a".as_bytes(), 10, 2);
    assert!(t_wide.text_bytes.is_empty());
    assert!(t_wide.truncated);

    // "x€a" (1 + 3 + 1) at cap 2 -> "x", truncated = true
    let t_prefix = termprims::extract_title("x€a".as_bytes(), 20, 2);
    assert_eq!(t_prefix.text_bytes, b"x");
    assert!(t_prefix.truncated);

    // Invalid UTF-8 byte (3-byte U+FFFD replacement) followed by "a" at cap 2 -> empty, truncated = true
    let t_repl = termprims::extract_title(b"\xffa", 30, 2);
    assert!(t_repl.text_bytes.is_empty());
    assert!(t_repl.truncated);
}
