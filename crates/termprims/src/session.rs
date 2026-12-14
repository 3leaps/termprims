// SPDX-License-Identifier: MIT OR Apache-2.0

//! Detached-session capped ring, ingest-time checkpoints, snapshot/replay, and
//! live-handoff filtering (`RNG-*`, `SNP-*`).

use std::collections::{BTreeMap, VecDeque};

use crate::detached_types::{
    Continuity, DetachedError, DetachedLimits, Dimensions, HandoffResult, KeyboardState,
    KittyStack, ModifyOtherKeysValue, RepaintReason, ReplayDiscardReason, ReplayDiscardedRange,
    ReplayPolicy, SnapshotResult, TitleUpdate, CEILING_KEYBOARD_STACK_DEPTH,
};
use crate::keyboard::{is_keyboard_csi, KeyboardTracker};
use crate::observer::StreamObserver;
use crate::paste::is_bidi_override;
use crate::projection::InvalidUtf8Mode;
use crate::titles::extract_title;
use crate::types::{
    ByteRange, C1Mode, DiagnosticCode, Error, Event, InitialKnowledge, Limits, ModeId, ModeState,
    TriState, MAX_OFFSET,
};

const UTF8_REPLACEMENT: &[u8] = &[0xEF, 0xBF, 0xBD];

#[derive(Debug, Clone)]
struct Checkpoint {
    offset: u64,
    modes: ModeState,
    keyboard: KeyboardState,
    dimensions: Option<Dimensions>,
}

#[derive(Debug, Clone, Copy)]
struct ResizeRecord {
    offset: u64,
    dims: Dimensions,
}

#[derive(Debug, Clone)]
struct EvictStepper {
    observer: StreamObserver,
    keyboard: KeyboardTracker,
}

/// Completed top-level unit captured for `filter_live_handoff` (`SNP-02`).
#[derive(Debug, Clone)]
pub struct CompletedUnit {
    pub event: Event,
    pub pre_modes: ModeState,
    pub post_modes: ModeState,
    pub pre_keyboard: KeyboardState,
    pub post_keyboard: KeyboardState,
}

/// Detached PTY session ring with ground-state checkpoints, resizes, keyboard
/// state, title extraction, snapshot replay, and live handoff.
#[derive(Debug, Clone)]
pub struct SessionRing {
    generation: u64,
    c1_mode: C1Mode,
    limits: Limits,
    detached_limits: DetachedLimits,
    observer: StreamObserver,
    keyboard: KeyboardTracker,

    ring: VecDeque<u8>,
    earliest_retained: u64,
    checkpoints: VecDeque<Checkpoint>,
    evict_stepper: Option<EvictStepper>,

    dimensions_before_earliest: Option<Dimensions>,
    resizes: VecDeque<ResizeRecord>,
    resize_history_floor: u64,

    last_alt_screen_active_offset: Option<u64>,
    last_unit: Option<CompletedUnit>,
}

impl SessionRing {
    pub fn new(
        generation: u64,
        initial_offset: u64,
        c1_mode: C1Mode,
        knowledge: InitialKnowledge,
        initial_dimensions: Option<Dimensions>,
        limits: Limits,
        detached_limits: DetachedLimits,
    ) -> Result<Self, DetachedError> {
        limits
            .validate()
            .map_err(|_| DetachedError::InvalidLimits)?;
        detached_limits.validate()?;
        let observer =
            StreamObserver::with_origin(initial_offset, c1_mode, knowledge, true, limits)
                .map_err(|_| DetachedError::InvalidLimits)?;
        let keyboard = KeyboardTracker::new(knowledge, detached_limits.max_keyboard_stack_depth)?;

        let mut checkpoints = VecDeque::new();
        checkpoints.push_back(Checkpoint {
            offset: initial_offset,
            modes: observer.modes(),
            keyboard: keyboard.state().clone(),
            dimensions: initial_dimensions,
        });

        Ok(Self {
            generation,
            c1_mode,
            limits,
            detached_limits,
            observer,
            keyboard,
            ring: VecDeque::with_capacity(detached_limits.ring_capacity_bytes.min(65_536)),
            earliest_retained: initial_offset,
            checkpoints,
            evict_stepper: None,
            dimensions_before_earliest: initial_dimensions,
            resizes: VecDeque::new(),
            resize_history_floor: initial_offset,
            last_alt_screen_active_offset: None,
            last_unit: None,
        })
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn offset(&self) -> u64 {
        self.observer.offset()
    }

    pub fn earliest_retained(&self) -> u64 {
        self.earliest_retained
    }

    pub fn modes(&self) -> ModeState {
        self.observer.modes()
    }

    pub fn keyboard(&self) -> &KeyboardState {
        self.keyboard.state()
    }

    pub fn last_completed_unit(&self) -> Option<&CompletedUnit> {
        self.last_unit.as_ref()
    }

    /// Current effective dimensions at `offset`.
    fn dimensions_at(&self, offset: u64) -> Option<Dimensions> {
        let mut dims = self.dimensions_before_earliest;
        for rec in &self.resizes {
            if rec.offset <= offset {
                dims = Some(rec.dims);
            } else {
                break;
            }
        }
        dims
    }

    /// Record a positioned resize at `current_offset` (`RNG-03`, `DLIM-03`).
    pub fn resize(&mut self, cols: u16, rows: u16) -> Result<(), DetachedError> {
        let dims = Dimensions::new(cols, rows)?;
        let off = self.observer.offset();
        if let Some(last) = self.resizes.back_mut() {
            if last.offset == off {
                last.dims = dims;
                self.update_checkpoint_dims_at(off, dims);
                return Ok(());
            }
        }
        if self.resizes.len() == self.detached_limits.max_resizes {
            if let Some(evicted) = self.resizes.pop_front() {
                self.dimensions_before_earliest = Some(evicted.dims);
                let floor = evicted.offset.saturating_add(1);
                if floor > self.resize_history_floor {
                    self.resize_history_floor = floor;
                }
            }
        }
        self.resizes.push_back(ResizeRecord { offset: off, dims });
        self.update_checkpoint_dims_at(off, dims);
        Ok(())
    }

    fn update_checkpoint_dims_at(&mut self, offset: u64, dims: Dimensions) {
        for cp in &mut self.checkpoints {
            if cp.offset == offset {
                cp.dimensions = Some(dims);
            }
        }
    }

    /// Mark an ingestion gap barrier at `current_offset` (`RNG-02`, `MOD-05`, `KBD-02`).
    pub fn mark_gap(&mut self) {
        let off = self.observer.offset();
        self.observer.mark_gap();
        self.keyboard.mark_gap(off);
        self.ring.clear();
        self.earliest_retained = off;
        self.evict_stepper = None;
        self.checkpoints.clear();
        self.checkpoints.push_back(Checkpoint {
            offset: off,
            modes: self.observer.modes(),
            keyboard: self.keyboard.state().clone(),
            dimensions: self.dimensions_at(off),
        });
    }

    fn push_checkpoint(&mut self, cp: Checkpoint) {
        if let Some(last) = self.checkpoints.back_mut() {
            if last.offset == cp.offset {
                *last = cp;
                return;
            }
        }
        if self.checkpoints.len() >= self.detached_limits.max_checkpoints {
            if self.detached_limits.max_checkpoints == 1 {
                // Keep slot-0 anchor pinned while it is still >= earliest_retained.
                if self
                    .checkpoints
                    .front()
                    .is_some_and(|a| a.offset >= self.earliest_retained)
                {
                    return;
                }
                self.checkpoints.pop_front();
            } else {
                // Keep slot 0 (anchor), evict oldest interior slot 1.
                self.checkpoints.remove(1);
            }
        }
        self.checkpoints.push_back(cp);
    }

    fn evict_one_ring_byte(&mut self) {
        let Some(old_b) = self.ring.pop_front() else {
            return;
        };
        let old_off = self.earliest_retained;
        if self
            .checkpoints
            .front()
            .is_some_and(|cp| cp.offset == old_off)
        {
            let cp = self.checkpoints.pop_front().unwrap();
            if let Ok(obs) = StreamObserver::from_ground_state(
                old_off,
                self.c1_mode,
                cp.modes,
                true,
                self.limits,
            ) {
                if let Ok(kb) = KeyboardTracker::from_state(
                    cp.keyboard,
                    self.detached_limits.max_keyboard_stack_depth,
                ) {
                    self.evict_stepper = Some(EvictStepper {
                        observer: obs,
                        keyboard: kb,
                    });
                }
            }
        }
        self.earliest_retained += 1;

        if let Some(stepper) = &mut self.evict_stepper {
            if let Ok(evs) = stepper.observer.feed(&[old_b]) {
                let modes = stepper.observer.modes();
                for ev in &evs {
                    stepper.keyboard.apply_event(ev, &modes);
                }
            }
            if stepper.observer.is_ground() && stepper.observer.offset() == self.earliest_retained {
                let new_anchor = Checkpoint {
                    offset: self.earliest_retained,
                    modes: stepper.observer.modes(),
                    keyboard: stepper.keyboard.state().clone(),
                    dimensions: self.dimensions_at(self.earliest_retained),
                };
                self.evict_stepper = None;
                // Insert as slot-0 anchor if not already present.
                if self
                    .checkpoints
                    .front()
                    .is_none_or(|cp| cp.offset > new_anchor.offset)
                {
                    if self.checkpoints.len() >= self.detached_limits.max_checkpoints {
                        if self.detached_limits.max_checkpoints == 1 {
                            self.checkpoints.pop_front();
                        } else {
                            self.checkpoints.remove(1);
                        }
                    }
                    self.checkpoints.push_front(new_anchor);
                }
            }
        }
    }

    /// Feed outbound PTY bytes into the session ring (`RNG-01`, `RNG-02`, `TTL-01`).
    /// Returns titles extracted from complete `OSC 0`/`OSC 2` events in this call.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<TitleUpdate>, DetachedError> {
        if chunk.is_empty() {
            return Ok(Vec::new());
        }
        let chunk_len_u64 = u64::try_from(chunk.len()).unwrap_or(u64::MAX);
        if chunk_len_u64 > MAX_OFFSET - self.observer.offset() {
            return Err(DetachedError::OffsetOverflow {
                current_offset: self.observer.offset(),
                attempted_bytes: chunk.len(),
                max_offset: MAX_OFFSET,
            });
        }

        let mut titles = Vec::new();
        for &b in chunk {
            let pos = self.observer.offset();
            let pre_modes = self.observer.modes();
            let pre_keyboard = self.keyboard.state().clone();

            if self.ring.len() == self.detached_limits.ring_capacity_bytes {
                self.evict_one_ring_byte();
            }
            self.ring.push_back(b);

            let events = self.observer.feed(&[b]).map_err(|e| match e {
                Error::StreamFinished => DetachedError::StreamFinished,
                Error::OffsetOverflow {
                    current_offset,
                    attempted_bytes,
                    max_offset,
                } => DetachedError::OffsetOverflow {
                    current_offset,
                    attempted_bytes,
                    max_offset,
                },
                _ => DetachedError::InvalidLimits,
            })?;

            // If lookahead aborted an earlier unit at `pos`, record a ground checkpoint at `pos`.
            let aborted_at_pos = events.iter().any(|ev| match ev {
                Event::Diagnostic { range, .. } => range.end == pos,
                _ => false,
            });
            if aborted_at_pos {
                self.push_checkpoint(Checkpoint {
                    offset: pos,
                    modes: pre_modes,
                    keyboard: pre_keyboard.clone(),
                    dimensions: self.dimensions_at(pos),
                });
            }

            let post_modes = self.observer.modes();
            for ev in &events {
                self.keyboard.apply_event(ev, &post_modes);
                if let Event::Osc {
                    range,
                    code: Some(0 | 2),
                    payload,
                    ..
                } = ev
                {
                    titles.push(extract_title(
                        payload,
                        range.start,
                        self.detached_limits.max_title_bytes,
                    ));
                }
            }
            let post_keyboard = self.keyboard.state().clone();

            // Track transient alternate screen activation.
            if pre_modes.alternate_screen.value == TriState::Known(true)
                || post_modes.alternate_screen.value == TriState::Known(true)
            {
                self.last_alt_screen_active_offset = Some(pos);
            }

            // Capture top-level completed unit for `filter_live_handoff`.
            if let Some(top_ev) = select_top_level_unit(&events) {
                self.last_unit = Some(CompletedUnit {
                    event: top_ev,
                    pre_modes,
                    post_modes,
                    pre_keyboard,
                    post_keyboard: post_keyboard.clone(),
                });
            }

            if self.observer.is_ground() {
                let after_off = self.observer.offset();
                self.push_checkpoint(Checkpoint {
                    offset: after_off,
                    modes: post_modes,
                    keyboard: post_keyboard,
                    dimensions: self.dimensions_at(after_off),
                });
            }
        }

        Ok(titles)
    }

    fn ring_slice(&self, start: u64, end: u64) -> Vec<u8> {
        if start >= end {
            return Vec::new();
        }
        let s_idx = (start - self.earliest_retained) as usize;
        let e_idx = (end - self.earliest_retained) as usize;
        let mut out = Vec::with_capacity(e_idx - s_idx);
        for i in s_idx..e_idx {
            if let Some(&b) = self.ring.get(i) {
                out.push(b);
            }
        }
        out
    }

    /// Take a detached-session snapshot and plan historical replay (`SNP-01`..`SNP-04`).
    pub fn snapshot(
        &self,
        generation: u64,
        requested_cursor: u64,
        viewer_dims: Dimensions,
        policy: ReplayPolicy,
    ) -> Result<SnapshotResult, DetachedError> {
        let attach_offset = self.observer.offset();
        let pending_suffix_start = self.observer.pending_start();
        let hwm = pending_suffix_start.unwrap_or(attach_offset);
        let modes_at_end = self.observer.modes();
        let keyboard_at_end = self.keyboard.state().clone();

        let early_exit =
            |continuity: Continuity,
             reasons: Vec<RepaintReason>,
             lost_interval: Option<ByteRange>,
             modes_at_start: Option<ModeState>,
             keyboard_at_start: Option<KeyboardState>| SnapshotResult {
                generation: self.generation,
                earliest_retained: self.earliest_retained,
                attach_offset,
                continuity,
                selected_interval: None,
                lost_interval,
                modes_at_start,
                modes_at_end,
                keyboard_at_start,
                keyboard_at_end: keyboard_at_end.clone(),
                replay_bytes: Vec::new(),
                reconciliation_bytes: Vec::new(),
                next_cursor: hwm,
                pending_suffix_start,
                repaint_required: true,
                repaint_reasons: reasons,
                discarded_ranges: Vec::new(),
                reason_counts: BTreeMap::new(),
            };

        // 1. Stale generation check
        if generation != self.generation {
            return Ok(early_exit(
                Continuity::StaleGeneration,
                vec![RepaintReason::StaleGeneration],
                None,
                None,
                None,
            ));
        }

        // 2. Invalid cursor > hwm
        if requested_cursor > hwm {
            return Ok(early_exit(
                Continuity::ResyncRequired,
                vec![RepaintReason::NoProvenBoundary],
                None,
                None,
                None,
            ));
        }

        // 3. Evicted pending suffix (hwm < earliest_retained)
        if hwm < self.earliest_retained {
            let lost = if requested_cursor < hwm {
                Some(ByteRange::new(requested_cursor, hwm))
            } else {
                None
            };
            return Ok(early_exit(
                Continuity::ResyncRequired,
                vec![RepaintReason::NoProvenBoundary],
                lost,
                None,
                None,
            ));
        }

        // 4. Find proven ground boundary `selected_start` in [floor, hwm].
        let floor = requested_cursor.max(self.earliest_retained);
        let start_cp = self.resolve_proven_start(floor, hwm);
        let Some(cp) = start_cp else {
            let lost = if requested_cursor < hwm {
                Some(ByteRange::new(requested_cursor, hwm))
            } else {
                None
            };
            return Ok(early_exit(
                Continuity::ResyncRequired,
                vec![RepaintReason::NoProvenBoundary],
                lost,
                None,
                None,
            ));
        };

        let selected_start = cp.offset;
        let (continuity, lost_interval) = if requested_cursor < selected_start {
            (
                Continuity::Gap,
                Some(ByteRange::new(requested_cursor, selected_start)),
            )
        } else {
            (Continuity::Complete, None)
        };

        let alt_screen_involved = cp.modes.alternate_screen.value == TriState::Known(true)
            || modes_at_end.alternate_screen.value == TriState::Known(true)
            || self
                .last_alt_screen_active_offset
                .is_some_and(|off| off >= selected_start && off < hwm);

        // 5. Dimension match check (SNP-03)
        let dims_at_start = self.dimensions_at(selected_start);
        let has_intervening_size_change = self
            .resizes
            .iter()
            .any(|r| r.offset > selected_start && r.offset <= hwm && r.dims != viewer_dims);
        let size_ok = selected_start >= self.resize_history_floor
            && dims_at_start == Some(viewer_dims)
            && !has_intervening_size_change;

        if !size_ok {
            let mut reasons = vec![RepaintReason::SizeMismatch];
            if continuity == Continuity::Gap {
                reasons.push(RepaintReason::HistoryGap);
            }
            if alt_screen_involved {
                reasons.push(RepaintReason::AlternateScreen);
            }
            return Ok(early_exit(
                continuity,
                reasons,
                lost_interval,
                Some(cp.modes),
                Some(cp.keyboard),
            ));
        }

        // 6. Replay [selected_start, hwm) under SNP-04 display-family policy.
        let raw_span = self.ring_slice(selected_start, hwm);
        let non_eof_at_hwm = pending_suffix_start == Some(hwm);
        let (replay_bytes, discarded_ranges, reason_counts, mut unsupported_state_change) =
            replay_interval(
                selected_start,
                &raw_span,
                self.c1_mode,
                cp.modes,
                modes_at_end.alternate_screen.value,
                self.limits,
                policy,
                non_eof_at_hwm,
            );

        let (reconciliation_bytes, kbd_unsupported) =
            build_reconciliation_bytes(&cp.modes, &modes_at_end, &cp.keyboard, &keyboard_at_end);
        if kbd_unsupported {
            unsupported_state_change = true;
        }

        let mut repaint_reasons = Vec::new();
        if continuity == Continuity::Gap {
            repaint_reasons.push(RepaintReason::HistoryGap);
        }
        if alt_screen_involved {
            repaint_reasons.push(RepaintReason::AlternateScreen);
        }
        if unsupported_state_change {
            repaint_reasons.push(RepaintReason::UnsupportedStateChange);
        }
        let repaint_required = !repaint_reasons.is_empty();

        Ok(SnapshotResult {
            generation: self.generation,
            earliest_retained: self.earliest_retained,
            attach_offset,
            continuity,
            selected_interval: Some(ByteRange::new(selected_start, hwm)),
            lost_interval,
            modes_at_start: Some(cp.modes),
            modes_at_end,
            keyboard_at_start: Some(cp.keyboard),
            keyboard_at_end,
            replay_bytes,
            reconciliation_bytes,
            next_cursor: hwm,
            pending_suffix_start,
            repaint_required,
            repaint_reasons,
            discarded_ranges,
            reason_counts,
        })
    }

    fn resolve_proven_start(&self, floor: u64, hwm: u64) -> Option<Checkpoint> {
        // Case 1: exact checkpoint at `floor`.
        if let Some(cp) = self.checkpoints.iter().find(|cp| cp.offset == floor) {
            return Some(cp.clone());
        }
        // Case 2: latest checkpoint <= floor (and >= earliest_retained) -> scan forward to first ground >= floor.
        if let Some(base) = self
            .checkpoints
            .iter()
            .rev()
            .find(|cp| cp.offset >= self.earliest_retained && cp.offset < floor)
        {
            return self.scan_forward_to_ground(base, floor, hwm);
        }
        // Case 3: evict_stepper is mid-unit across earliest_retained -> advance clone through retained bytes to find first ground >= floor.
        if let Some(stepper) = &self.evict_stepper {
            let mut obs = stepper.observer.clone();
            let mut kb = stepper.keyboard.clone();
            let start_off = obs.offset();
            if start_off <= hwm {
                let bytes = self.ring_slice(start_off, hwm);
                for &b in &bytes {
                    let pos = obs.offset();
                    let pre_modes = obs.modes();
                    let pre_kb = kb.state().clone();
                    let evs = obs.feed(&[b]).ok()?;
                    let aborted_at_pos = evs.iter().any(
                        |ev| matches!(ev, Event::Diagnostic { range, .. } if range.end == pos),
                    );
                    if aborted_at_pos && pos >= floor {
                        return Some(Checkpoint {
                            offset: pos,
                            modes: pre_modes,
                            keyboard: pre_kb,
                            dimensions: self.dimensions_at(pos),
                        });
                    }
                    let post_modes = obs.modes();
                    for ev in &evs {
                        kb.apply_event(ev, &post_modes);
                    }
                    if obs.is_ground() && obs.offset() >= floor {
                        let off = obs.offset();
                        return Some(Checkpoint {
                            offset: off,
                            modes: post_modes,
                            keyboard: kb.state().clone(),
                            dimensions: self.dimensions_at(off),
                        });
                    }
                }
            }
        }
        // Case 4: earliest checkpoint in (floor, hwm].
        self.checkpoints
            .iter()
            .find(|cp| cp.offset > floor && cp.offset <= hwm)
            .cloned()
    }

    fn scan_forward_to_ground(
        &self,
        base: &Checkpoint,
        floor: u64,
        hwm: u64,
    ) -> Option<Checkpoint> {
        let mut obs = StreamObserver::from_ground_state(
            base.offset,
            self.c1_mode,
            base.modes,
            true,
            self.limits,
        )
        .ok()?;
        let mut kb = KeyboardTracker::from_state(
            base.keyboard.clone(),
            self.detached_limits.max_keyboard_stack_depth,
        )
        .ok()?;
        let bytes = self.ring_slice(base.offset, hwm);
        for &b in &bytes {
            let pos = obs.offset();
            let pre_modes = obs.modes();
            let pre_kb = kb.state().clone();
            let evs = obs.feed(&[b]).ok()?;
            let aborted_at_pos = evs
                .iter()
                .any(|ev| matches!(ev, Event::Diagnostic { range, .. } if range.end == pos));
            if aborted_at_pos && pos >= floor {
                return Some(Checkpoint {
                    offset: pos,
                    modes: pre_modes,
                    keyboard: pre_kb,
                    dimensions: self.dimensions_at(pos),
                });
            }
            let post_modes = obs.modes();
            for ev in &evs {
                kb.apply_event(ev, &post_modes);
            }
            if obs.is_ground() && obs.offset() >= floor {
                let off = obs.offset();
                return Some(Checkpoint {
                    offset: off,
                    modes: post_modes,
                    keyboard: kb.state().clone(),
                    dimensions: self.dimensions_at(off),
                });
            }
        }
        None
    }
}

/// Filter one completed top-level unit across the snapshot-to-live handoff (`SNP-02`).
pub fn filter_live_handoff(
    unit: &CompletedUnit,
    raw_bytes_for_span: Option<&[u8]>,
    attach_offset: u64,
    policy: ReplayPolicy,
) -> HandoffResult {
    let Some(raw) = raw_bytes_for_span else {
        return HandoffResult {
            emit_bytes: Vec::new(),
            reconciliation_bytes: Vec::new(),
            repaint_required: true,
            repaint_reasons: vec![RepaintReason::NoProvenBoundary],
            discarded_range: None,
            suppressed: true,
        };
    };

    let range = event_range(&unit.event);
    if range.start >= attach_offset {
        return HandoffResult {
            emit_bytes: raw.to_vec(),
            reconciliation_bytes: Vec::new(),
            repaint_required: false,
            repaint_reasons: Vec::new(),
            discarded_range: None,
            suppressed: false,
        };
    }

    // Historical completion (start < attach_offset): apply SNP-04 policy to the unit.
    match &unit.event {
        Event::Text { bytes, .. } => {
            if policy.strip_bidi {
                let s = std::str::from_utf8(bytes).unwrap_or("");
                if s.chars().all(|c| is_bidi_override(c as u32)) && !s.is_empty() {
                    return HandoffResult {
                        emit_bytes: Vec::new(),
                        reconciliation_bytes: Vec::new(),
                        repaint_required: false,
                        repaint_reasons: Vec::new(),
                        discarded_range: Some(ReplayDiscardedRange {
                            start: range.start,
                            end: range.end,
                            reason: ReplayDiscardReason::SuppressedBidi,
                        }),
                        suppressed: true,
                    };
                }
            }
            HandoffResult {
                emit_bytes: raw.to_vec(),
                reconciliation_bytes: Vec::new(),
                repaint_required: false,
                repaint_reasons: Vec::new(),
                discarded_range: None,
                suppressed: false,
            }
        }
        Event::C0 { byte, .. } => {
            if matches!(*byte, b'\t' | b'\n' | b'\r' | 0x08) {
                HandoffResult {
                    emit_bytes: raw.to_vec(),
                    reconciliation_bytes: Vec::new(),
                    repaint_required: false,
                    repaint_reasons: Vec::new(),
                    discarded_range: None,
                    suppressed: false,
                }
            } else {
                let reason = if *byte == 0x07 {
                    ReplayDiscardReason::SuppressedBell
                } else {
                    ReplayDiscardReason::SuppressedC0
                };
                HandoffResult {
                    emit_bytes: Vec::new(),
                    reconciliation_bytes: Vec::new(),
                    repaint_required: false,
                    repaint_reasons: Vec::new(),
                    discarded_range: Some(ReplayDiscardedRange {
                        start: range.start,
                        end: range.end,
                        reason,
                    }),
                    suppressed: true,
                }
            }
        }
        Event::C1Scalar { .. } | Event::C1Raw { .. } => HandoffResult {
            emit_bytes: Vec::new(),
            reconciliation_bytes: Vec::new(),
            repaint_required: false,
            repaint_reasons: Vec::new(),
            discarded_range: Some(ReplayDiscardedRange {
                start: range.start,
                end: range.end,
                reason: ReplayDiscardReason::SuppressedC1,
            }),
            suppressed: true,
        },
        Event::Query { .. } => HandoffResult {
            emit_bytes: Vec::new(),
            reconciliation_bytes: Vec::new(),
            repaint_required: false,
            repaint_reasons: Vec::new(),
            discarded_range: Some(ReplayDiscardedRange {
                start: range.start,
                end: range.end,
                reason: ReplayDiscardReason::SuppressedQuery,
            }),
            suppressed: true,
        },
        Event::Osc { code, .. } => {
            let (reason, unsupported) = match code {
                Some(52) => (ReplayDiscardReason::SuppressedClipboard, false),
                Some(0 | 2) => (ReplayDiscardReason::SuppressedTitle, false),
                _ => (ReplayDiscardReason::SuppressedControl, true),
            };
            let repaint_reasons = if unsupported {
                vec![RepaintReason::UnsupportedStateChange]
            } else {
                Vec::new()
            };
            HandoffResult {
                emit_bytes: Vec::new(),
                reconciliation_bytes: Vec::new(),
                repaint_required: !repaint_reasons.is_empty(),
                repaint_reasons,
                discarded_range: Some(ReplayDiscardedRange {
                    start: range.start,
                    end: range.end,
                    reason,
                }),
                suppressed: true,
            }
        }
        Event::Csi {
            private_marker,
            params,
            intermediates,
            final_byte,
            had_embedded_c0_or_del,
            ..
        } => {
            if is_display_csi(
                *private_marker,
                intermediates,
                *final_byte,
                *had_embedded_c0_or_del,
            ) {
                HandoffResult {
                    emit_bytes: raw.to_vec(),
                    reconciliation_bytes: Vec::new(),
                    repaint_required: false,
                    repaint_reasons: Vec::new(),
                    discarded_range: None,
                    suppressed: false,
                }
            } else if is_tracked_mode_or_kbd_csi(
                *private_marker,
                params,
                intermediates,
                *final_byte,
                *had_embedded_c0_or_del,
            ) {
                let (recon, kbd_unsupported) = build_reconciliation_bytes(
                    &unit.pre_modes,
                    &unit.post_modes,
                    &unit.pre_keyboard,
                    &unit.post_keyboard,
                );
                let mut repaint_reasons = Vec::new();
                if unit.post_modes.alternate_screen.value == TriState::Known(true)
                    && unit.pre_modes.alternate_screen.value != TriState::Known(true)
                {
                    repaint_reasons.push(RepaintReason::AlternateScreen);
                }
                if kbd_unsupported {
                    repaint_reasons.push(RepaintReason::UnsupportedStateChange);
                }
                HandoffResult {
                    emit_bytes: Vec::new(),
                    reconciliation_bytes: recon,
                    repaint_required: !repaint_reasons.is_empty(),
                    repaint_reasons,
                    discarded_range: Some(ReplayDiscardedRange {
                        start: range.start,
                        end: range.end,
                        reason: ReplayDiscardReason::SuppressedModeChange,
                    }),
                    suppressed: true,
                }
            } else {
                let (recon, _) = build_reconciliation_bytes(
                    &unit.pre_modes,
                    &unit.post_modes,
                    &unit.pre_keyboard,
                    &unit.post_keyboard,
                );
                let mut repaint_reasons = Vec::new();
                if unit.post_modes.alternate_screen.value == TriState::Known(true)
                    && unit.pre_modes.alternate_screen.value != TriState::Known(true)
                {
                    repaint_reasons.push(RepaintReason::AlternateScreen);
                }
                repaint_reasons.push(RepaintReason::UnsupportedStateChange);
                HandoffResult {
                    emit_bytes: Vec::new(),
                    reconciliation_bytes: recon,
                    repaint_required: true,
                    repaint_reasons,
                    discarded_range: Some(ReplayDiscardedRange {
                        start: range.start,
                        end: range.end,
                        reason: ReplayDiscardReason::SuppressedControl,
                    }),
                    suppressed: true,
                }
            }
        }
        Event::Esc {
            intermediates,
            final_byte,
            had_embedded_c0_or_del,
            ..
        } => {
            if is_display_esc(intermediates, *final_byte, *had_embedded_c0_or_del) {
                HandoffResult {
                    emit_bytes: raw.to_vec(),
                    reconciliation_bytes: Vec::new(),
                    repaint_required: false,
                    repaint_reasons: Vec::new(),
                    discarded_range: None,
                    suppressed: false,
                }
            } else if !*had_embedded_c0_or_del && intermediates.is_empty() && *final_byte == b'c' {
                let (recon, kbd_unsupported) = build_reconciliation_bytes(
                    &unit.pre_modes,
                    &unit.post_modes,
                    &unit.pre_keyboard,
                    &unit.post_keyboard,
                );
                let repaint_reasons = if kbd_unsupported {
                    vec![RepaintReason::UnsupportedStateChange]
                } else {
                    Vec::new()
                };
                HandoffResult {
                    emit_bytes: Vec::new(),
                    reconciliation_bytes: recon,
                    repaint_required: !repaint_reasons.is_empty(),
                    repaint_reasons,
                    discarded_range: Some(ReplayDiscardedRange {
                        start: range.start,
                        end: range.end,
                        reason: ReplayDiscardReason::SuppressedModeChange,
                    }),
                    suppressed: true,
                }
            } else {
                let (recon, _) = build_reconciliation_bytes(
                    &unit.pre_modes,
                    &unit.post_modes,
                    &unit.pre_keyboard,
                    &unit.post_keyboard,
                );
                let mut repaint_reasons = Vec::new();
                if unit.post_modes.alternate_screen.value == TriState::Known(true)
                    && unit.pre_modes.alternate_screen.value != TriState::Known(true)
                {
                    repaint_reasons.push(RepaintReason::AlternateScreen);
                }
                repaint_reasons.push(RepaintReason::UnsupportedStateChange);
                HandoffResult {
                    emit_bytes: Vec::new(),
                    reconciliation_bytes: recon,
                    repaint_required: true,
                    repaint_reasons,
                    discarded_range: Some(ReplayDiscardedRange {
                        start: range.start,
                        end: range.end,
                        reason: ReplayDiscardReason::SuppressedControl,
                    }),
                    suppressed: true,
                }
            }
        }
        Event::Dcs { .. } | Event::ControlString { .. } => HandoffResult {
            emit_bytes: Vec::new(),
            reconciliation_bytes: Vec::new(),
            repaint_required: true,
            repaint_reasons: vec![RepaintReason::UnsupportedStateChange],
            discarded_range: Some(ReplayDiscardedRange {
                start: range.start,
                end: range.end,
                reason: ReplayDiscardReason::SuppressedControl,
            }),
            suppressed: true,
        },
        Event::Diagnostic { code, .. } => {
            let emit = if matches!(
                code,
                DiagnosticCode::InvalidUtf8 | DiagnosticCode::IncompleteUtf8
            ) && policy.invalid_utf8_mode == InvalidUtf8Mode::Replace
            {
                UTF8_REPLACEMENT.to_vec()
            } else {
                Vec::new()
            };
            let reason = diag_to_replay_reason(*code);
            HandoffResult {
                emit_bytes: emit,
                reconciliation_bytes: Vec::new(),
                repaint_required: false,
                repaint_reasons: Vec::new(),
                discarded_range: Some(ReplayDiscardedRange {
                    start: range.start,
                    end: range.end,
                    reason,
                }),
                suppressed: true,
            }
        }
        Event::ModeChange { .. } => unreachable!(),
    }
}

fn select_top_level_unit(events: &[Event]) -> Option<Event> {
    let mut chosen: Option<Event> = None;
    for ev in events {
        if matches!(ev, Event::ModeChange { .. }) {
            continue;
        }
        // Keep primary diagnostic on paired [Overflow/Malformed, IncompleteControl].
        if let (
            Some(Event::Diagnostic {
                range: prev_r,
                code: prev_c,
            }),
            Event::Diagnostic {
                range: cur_r,
                code: DiagnosticCode::IncompleteControl,
            },
        ) = (&chosen, ev)
        {
            if prev_r == cur_r
                && matches!(
                    prev_c,
                    DiagnosticCode::ControlOverflow
                        | DiagnosticCode::ParamOverflow
                        | DiagnosticCode::MalformedControl
                )
            {
                continue;
            }
        }
        chosen = Some(ev.clone());
    }
    chosen
}

fn event_range(ev: &Event) -> ByteRange {
    match ev {
        Event::Text { range, .. }
        | Event::C0 { range, .. }
        | Event::C1Scalar { range, .. }
        | Event::C1Raw { range, .. }
        | Event::Esc { range, .. }
        | Event::Csi { range, .. }
        | Event::Osc { range, .. }
        | Event::Dcs { range, .. }
        | Event::ControlString { range, .. }
        | Event::Query { range, .. }
        | Event::ModeChange { range, .. }
        | Event::Diagnostic { range, .. } => *range,
    }
}

fn is_display_csi(
    private_marker: Option<u8>,
    intermediates: &[u8],
    final_byte: u8,
    had_embedded_c0_or_del: bool,
) -> bool {
    if had_embedded_c0_or_del || private_marker.is_some() || !intermediates.is_empty() {
        return false;
    }
    matches!(
        final_byte,
        b'm' | b'A'
            | b'B'
            | b'C'
            | b'D'
            | b'E'
            | b'F'
            | b'G'
            | b'H'
            | b'd'
            | b'f'
            | b's'
            | b'u'
            | b'J'
            | b'K'
            | b'X'
            | b'@'
            | b'P'
            | b'L'
            | b'M'
    )
}

fn is_display_esc(intermediates: &[u8], final_byte: u8, had_embedded_c0_or_del: bool) -> bool {
    if had_embedded_c0_or_del {
        return false;
    }
    if intermediates.is_empty() && matches!(final_byte, b'7' | b'8') {
        return true;
    }
    matches!(intermediates, b"(" | b")") && matches!(final_byte, b'B' | b'0' | b'A')
}

fn is_tracked_mode_or_kbd_csi(
    private_marker: Option<u8>,
    params: &[crate::types::ParamSlot],
    intermediates: &[u8],
    final_byte: u8,
    had_embedded_c0_or_del: bool,
) -> bool {
    if had_embedded_c0_or_del {
        return false;
    }
    // DECSET / DECRST: only when non-empty and every slot is a clean tracked mode.
    if private_marker == Some(b'?') && intermediates.is_empty() && matches!(final_byte, b'h' | b'l')
    {
        return !params.is_empty()
            && params.iter().all(|slot| {
                slot.subparams.is_empty()
                    && matches!(
                        slot.value,
                        Some(
                            2004 | 1049 | 1047 | 47 | 25 | 1004 | 2026 | 1000 | 1002 | 1003 | 1006
                        )
                    )
            });
    }
    // DECSTR
    if private_marker.is_none() && params.is_empty() && intermediates == b"!" && final_byte == b'p'
    {
        return true;
    }
    is_keyboard_csi(
        private_marker,
        params,
        intermediates,
        final_byte,
        had_embedded_c0_or_del,
    )
}

fn diag_to_replay_reason(code: DiagnosticCode) -> ReplayDiscardReason {
    match code {
        DiagnosticCode::InvalidUtf8 => ReplayDiscardReason::InvalidUtf8,
        DiagnosticCode::IncompleteUtf8 => ReplayDiscardReason::IncompleteUtf8,
        DiagnosticCode::IncompleteControl | DiagnosticCode::CancelledControl => {
            ReplayDiscardReason::IncompleteControl
        }
        DiagnosticCode::ControlOverflow => ReplayDiscardReason::ControlOverflow,
        DiagnosticCode::ParamOverflow => ReplayDiscardReason::ParamOverflow,
        DiagnosticCode::MalformedControl => ReplayDiscardReason::MalformedControl,
    }
}

#[allow(clippy::too_many_arguments)]
fn replay_interval(
    selected_start: u64,
    raw_span: &[u8],
    c1_mode: C1Mode,
    start_modes: ModeState,
    end_alt_screen: TriState,
    limits: Limits,
    policy: ReplayPolicy,
    non_eof_at_hwm: bool,
) -> (
    Vec<u8>,
    Vec<ReplayDiscardedRange>,
    BTreeMap<ReplayDiscardReason, usize>,
    bool,
) {
    let Ok(mut obs) =
        StreamObserver::from_ground_state(selected_start, c1_mode, start_modes, true, limits)
    else {
        return (Vec::new(), Vec::new(), BTreeMap::new(), false);
    };

    let mut tagged: Vec<(Event, TriState)> = Vec::new();
    let mut cur_alt = start_modes.alternate_screen.value;

    // Feed byte-by-byte so we know the exact running `alternate_screen` state per event.
    for &b in raw_span {
        if let Ok(evs) = obs.feed(&[b]) {
            for ev in evs {
                if let Event::ModeChange {
                    mode: ModeId::AlternateScreen,
                    value,
                    ..
                } = &ev
                {
                    cur_alt = *value;
                } else if !matches!(ev, Event::ModeChange { .. }) {
                    tagged.push((ev, cur_alt));
                }
            }
        }
    }
    for mut ev in obs.finish() {
        if non_eof_at_hwm {
            if let Event::Diagnostic { code, .. } = &mut ev {
                if *code == DiagnosticCode::IncompleteUtf8 {
                    *code = DiagnosticCode::InvalidUtf8;
                }
            }
        }
        if !matches!(ev, Event::ModeChange { .. }) {
            tagged.push((ev, cur_alt));
        }
    }

    // Collect enclosing suppressed control ranges for PRJ-05 ownership.
    let mut enclosing: Vec<ByteRange> = Vec::new();
    for (ev, alt_at_ev) in &tagged {
        let suppress_alt =
            end_alt_screen == TriState::Known(false) && *alt_at_ev == TriState::Known(true);
        match ev {
            Event::Osc { range, .. }
            | Event::Dcs { range, .. }
            | Event::ControlString { range, .. }
            | Event::Query { range, .. } => enclosing.push(*range),
            Event::Esc {
                range,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
            } => {
                if suppress_alt
                    || !is_display_esc(intermediates, *final_byte, *had_embedded_c0_or_del)
                {
                    enclosing.push(*range);
                }
            }
            Event::Csi {
                range,
                private_marker,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
                ..
            } => {
                if suppress_alt
                    || !is_display_csi(
                        *private_marker,
                        intermediates,
                        *final_byte,
                        *had_embedded_c0_or_del,
                    )
                {
                    enclosing.push(*range);
                }
            }
            Event::Diagnostic { range, code } => {
                if !matches!(
                    code,
                    DiagnosticCode::InvalidUtf8 | DiagnosticCode::IncompleteUtf8
                ) {
                    enclosing.push(*range);
                }
            }
            _ => {}
        }
    }

    let is_inside_enclosing = |r: ByteRange| -> bool {
        enclosing
            .iter()
            .any(|enc| enc.start <= r.start && r.end <= enc.end && *enc != r)
    };

    let mut replay_bytes = Vec::with_capacity(raw_span.len());
    let mut discarded_ranges: Vec<ReplayDiscardedRange> = Vec::new();
    let mut reason_counts: BTreeMap<ReplayDiscardReason, usize> = BTreeMap::new();
    let mut unsupported_state_change = false;

    let mut record = |start: u64, end: u64, reason: ReplayDiscardReason| {
        discarded_ranges.push(ReplayDiscardedRange { start, end, reason });
        *reason_counts.entry(reason).or_insert(0) += 1;
    };

    let mut idx = 0usize;
    while idx < tagged.len() {
        let (ev, alt_at_ev) = &tagged[idx];
        let suppress_alt =
            end_alt_screen == TriState::Known(false) && *alt_at_ev == TriState::Known(true);
        match ev {
            Event::Text { range, bytes } => {
                if suppress_alt {
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedAlternateScreen,
                    );
                } else if !policy.strip_bidi {
                    replay_bytes.extend_from_slice(bytes);
                } else {
                    let s = std::str::from_utf8(bytes).unwrap_or("");
                    let mut off = range.start;
                    for ch in s.chars() {
                        let clen = ch.len_utf8() as u64;
                        if is_bidi_override(ch as u32) {
                            record(off, off + clen, ReplayDiscardReason::SuppressedBidi);
                        } else {
                            let mut buf = [0u8; 4];
                            replay_bytes.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        off += clen;
                    }
                }
            }
            Event::C0 { range, byte } => {
                if !is_inside_enclosing(*range) {
                    if matches!(*byte, b'\t' | b'\n' | b'\r' | 0x08) {
                        if suppress_alt {
                            record(
                                range.start,
                                range.end,
                                ReplayDiscardReason::SuppressedAlternateScreen,
                            );
                        } else {
                            replay_bytes.push(*byte);
                        }
                    } else if *byte == 0x07 {
                        record(range.start, range.end, ReplayDiscardReason::SuppressedBell);
                    } else {
                        record(range.start, range.end, ReplayDiscardReason::SuppressedC0);
                    }
                }
            }
            Event::C1Scalar { range, .. } | Event::C1Raw { range, .. } => {
                record(range.start, range.end, ReplayDiscardReason::SuppressedC1);
            }
            Event::Query { range, .. } => {
                record(range.start, range.end, ReplayDiscardReason::SuppressedQuery);
            }
            Event::Osc { range, code, .. } => match code {
                Some(52) => record(
                    range.start,
                    range.end,
                    ReplayDiscardReason::SuppressedClipboard,
                ),
                Some(0 | 2) => record(range.start, range.end, ReplayDiscardReason::SuppressedTitle),
                _ => {
                    unsupported_state_change = true;
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedControl,
                    );
                }
            },
            Event::Csi {
                range,
                private_marker,
                params,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
            } => {
                if is_display_csi(
                    *private_marker,
                    intermediates,
                    *final_byte,
                    *had_embedded_c0_or_del,
                ) {
                    if suppress_alt {
                        record(
                            range.start,
                            range.end,
                            ReplayDiscardReason::SuppressedAlternateScreen,
                        );
                    } else {
                        let s = (range.start - selected_start) as usize;
                        let e = (range.end - selected_start) as usize;
                        replay_bytes.extend_from_slice(&raw_span[s..e]);
                    }
                } else if is_tracked_mode_or_kbd_csi(
                    *private_marker,
                    params,
                    intermediates,
                    *final_byte,
                    *had_embedded_c0_or_del,
                ) {
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedModeChange,
                    );
                } else {
                    unsupported_state_change = true;
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedControl,
                    );
                }
            }
            Event::Esc {
                range,
                intermediates,
                final_byte,
                had_embedded_c0_or_del,
            } => {
                if is_display_esc(intermediates, *final_byte, *had_embedded_c0_or_del) {
                    if suppress_alt {
                        record(
                            range.start,
                            range.end,
                            ReplayDiscardReason::SuppressedAlternateScreen,
                        );
                    } else {
                        let s = (range.start - selected_start) as usize;
                        let e = (range.end - selected_start) as usize;
                        replay_bytes.extend_from_slice(&raw_span[s..e]);
                    }
                } else if !*had_embedded_c0_or_del
                    && intermediates.is_empty()
                    && *final_byte == b'c'
                {
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedModeChange,
                    );
                } else {
                    unsupported_state_change = true;
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::SuppressedControl,
                    );
                }
            }
            Event::Dcs { range, .. } | Event::ControlString { range, .. } => {
                unsupported_state_change = true;
                record(
                    range.start,
                    range.end,
                    ReplayDiscardReason::SuppressedControl,
                );
            }
            Event::Diagnostic { range, code } => match code {
                DiagnosticCode::InvalidUtf8 | DiagnosticCode::IncompleteUtf8 => {
                    if !suppress_alt && policy.invalid_utf8_mode == InvalidUtf8Mode::Replace {
                        replay_bytes.extend_from_slice(UTF8_REPLACEMENT);
                    }
                    record(range.start, range.end, diag_to_replay_reason(*code));
                }
                DiagnosticCode::ControlOverflow
                | DiagnosticCode::ParamOverflow
                | DiagnosticCode::MalformedControl => {
                    if let Some((
                        Event::Diagnostic {
                            range: next_r,
                            code: DiagnosticCode::IncompleteControl,
                        },
                        _,
                    )) = tagged.get(idx + 1)
                    {
                        if next_r == range {
                            idx += 1;
                        }
                    }
                    record(range.start, range.end, diag_to_replay_reason(*code));
                }
                DiagnosticCode::IncompleteControl | DiagnosticCode::CancelledControl => {
                    record(
                        range.start,
                        range.end,
                        ReplayDiscardReason::IncompleteControl,
                    );
                }
            },
            Event::ModeChange { .. } => {}
        }
        idx += 1;
    }

    // Coalesce adjacent `SuppressedAlternateScreen` spans? No: keep per-unit ranges sorted.
    discarded_ranges.sort_by_key(|r| (r.start, r.end));
    (
        replay_bytes,
        discarded_ranges,
        reason_counts,
        unsupported_state_change,
    )
}

/// Canonical `SNP-04` reconciliation encoder. Returns `(reconciliation_bytes, kbd_unsupported)`.
pub(crate) fn build_reconciliation_bytes(
    start_modes: &ModeState,
    end_modes: &ModeState,
    start_kbd: &KeyboardState,
    end_kbd: &KeyboardState,
) -> (Vec<u8>, bool) {
    let mut out = Vec::new();
    let mut kbd_unsupported = false;

    // Step 1: tracked modes (excluding sync_output) in canonical MOD-01 order.
    let mode_params: [(ModeId, u16); 8] = [
        (ModeId::BracketedPaste, 2004),
        (ModeId::AlternateScreen, 1049),
        (ModeId::CursorVisible, 25),
        (ModeId::FocusReporting, 1004),
        (ModeId::MouseX10Normal, 1000),
        (ModeId::MouseButtonEvent, 1002),
        (ModeId::MouseAnyEvent, 1003),
        (ModeId::MouseSgr, 1006),
    ];
    for (mode, param) in mode_params {
        let s_val = start_modes.get(mode).value;
        let e_val = end_modes.get(mode).value;
        if let TriState::Known(enabled) = e_val {
            if e_val != s_val {
                let suffix = if enabled { 'h' } else { 'l' };
                out.extend_from_slice(format!("\x1b[?{param}{suffix}").as_bytes());
            }
        }
    }

    // Step 2: sync_output (?2026) force-off unless both start and end are Known(false).
    if start_modes.sync_output.value != TriState::Known(false)
        || end_modes.sync_output.value != TriState::Known(false)
    {
        out.extend_from_slice(b"\x1b[?2026l");
    }

    // Step 3: keyboard protocol reconciliation.
    if let ModifyOtherKeysValue::Known(lvl) = end_kbd.modify_other_keys.value {
        if end_kbd.modify_other_keys.value != start_kbd.modify_other_keys.value {
            out.extend_from_slice(format!("\x1b[>4;{lvl}m").as_bytes());
        }
    }

    match end_modes.alternate_screen.value {
        TriState::Unknown => {
            if !start_kbd.main_stack.content_eq(&end_kbd.main_stack)
                || !start_kbd.alt_stack.content_eq(&end_kbd.alt_stack)
            {
                kbd_unsupported = true;
            }
        }
        TriState::Known(is_alt) => {
            let (s_stack, e_stack) = if is_alt {
                (&start_kbd.alt_stack, &end_kbd.alt_stack)
            } else {
                (&start_kbd.main_stack, &end_kbd.main_stack)
            };
            if !s_stack.content_eq(e_stack) {
                match e_stack {
                    KittyStack::Known {
                        entries,
                        overflowed: false,
                        ..
                    } => {
                        out.extend_from_slice(
                            format!("\x1b[<{CEILING_KEYBOARD_STACK_DEPTH}u").as_bytes(),
                        );
                        for &f in entries {
                            out.extend_from_slice(format!("\x1b[>{f}u").as_bytes());
                        }
                    }
                    KittyStack::Unknown { .. }
                    | KittyStack::Known {
                        overflowed: true, ..
                    } => {
                        kbd_unsupported = true;
                    }
                }
            }
        }
    }

    (out, kbd_unsupported)
}
