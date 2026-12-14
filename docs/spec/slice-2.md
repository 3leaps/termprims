<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# `termprims` Slice 2 (Detached-Session) Contract Specification

**Contract revision:** `v2-draft-05`
**Profile:** `unix-pty-xterm-v1` (additive over Slice 1 `v1-draft-07`)
**Status:** Draft for architecture and security review (Step 4)

This specification defines the normative behavior for Slice 2 (detached-session primitives) of `termprims`, building on [`slice-1.md`](slice-1.md) (`v1-draft-07`) without altering any Slice 1 clause or conformance digest. Conformance uses a separate v2 catalog and manifest while retaining all Slice 1 v1 digests unchanged.

1. Detached-session limits, wide-offset arithmetic, and tie-breaking (`DLIM-*`)
2. Capped raw ring, earliest-boundary anchor + checkpoints, gap barrier, and resizes (`RNG-*`)
3. Snapshot, continuity, display-family replay, reconciliation, and live handoff (`SNP-*`)
4. Per-screen keyboard protocol stacks and `modifyOtherKeys` (`KBD-*`)
5. Bounded plain-text title extraction and per-viewer monotonic coalescing (`TTL-*`)
6. Inbound bracketed-paste splitter for native attach clients (`INB-*`)

---

## 1. Detached Limits, Arithmetic, and Ordering (`DLIM-*`)

### 1.1 Independent Bounded Metadata Limits (`DLIM-01`)

Every detached-session constructor accepts an explicit `DetachedLimits` struct/object (alongside Slice 1 `Limits`). Metadata caps are **independent** of `ring_capacity_bytes` so repeated same-offset resizes, dense checkpoints, or viewer registrations cannot cause unbounded allocation.

| Limit field | Default | Hard ceiling | Meaning |
| --- | ---: | ---: | --- |
| `ring_capacity_bytes` | 65536 | 16777216 | Maximum raw PTY bytes retained in the ring |
| `max_checkpoints` | 256 | 16384 | Maximum retained ingest-time ground-state checkpoints (including the slot-0 earliest-retained anchor) |
| `max_resizes` | 256 | 16384 | Maximum retained positioned resize records |
| `max_viewers` | 64 | 1024 | Maximum simultaneously registered title-coalescer viewers |
| `max_title_bytes` | 256 | 4096 | Maximum UTF-8 byte length of an extracted plain-text title |
| `max_keyboard_stack_depth` | 16 | 64 | Maximum retained Kitty keyboard stack entries per screen |
| `max_inbound_paste_bytes` | 1048576 | 16777216 | Maximum payload bytes buffered in one inbound bracketed paste |

Any field equal to `0` or exceeding its hard ceiling is rejected immediately with `invalid_limits` before processing any input.

### 1.2 Wide-Offset and Safe-Clock Arithmetic (`DLIM-02`)

- **Wide offsets (`u64` / `BigInt`):** Outbound ring offsets and inbound splitter offsets use exact unsigned integers in `0 ..= MAX_OFFSET` (`2^64 - 1`). All ring indexing computes the exact unsigned difference `delta = offset - earliest_retained` before converting to a buffer index, so ring wrap and eviction behave identically for origins above `2^53`.
- **Monotonic clocks (`0 ..= MAX_SAFE_CAPACITY`):** Caller-supplied monotonic timestamps `now_ms` and intervals `min_interval_ms` are exact unsigned integers in `0 ..= 9007199254740991` (`2^53 - 1`). Values outside this range are rejected with `invalid_clock`.
- **Deadline overflow avoidance:** Eligibility checks compare `now_ms - last_sent_ms >= min_interval_ms` (never computing an unchecked sum `last_sent_ms + min_interval_ms`). When reporting `next_due_ms`, return `Some(last_sent_ms + min_interval_ms)` iff `min_interval_ms <= MAX_SAFE_CAPACITY - last_sent_ms`, else `null`.

### 1.3 Tie-Breaking at Equal Source Offsets (`DLIM-03`)

- Logical operation array order strictly breaks ties for operations occurring at the same source offset (e.g., `resize` followed by `snapshot` at offset `N` applies the resize before the snapshot).
- Repeated `resize` calls at the **same** source offset replace the existing resize record at that offset in place (and update any checkpoint at that same offset) without creating duplicate records or exhausting `max_resizes`.

---

## 2. Capped Ring, Anchor & Checkpoints, and Resizes (`RNG-*`)

### 2.1 Generation and Raw Ring Eviction (`RNG-01`)

- A `SessionRing` carries an immutable `generation: u64`, an `initial_offset: u64` (`CNT-05`), and a FIFO raw byte buffer capped at `ring_capacity_bytes`.
- `earliest_retained` starts at `initial_offset`. After `feed(chunk)` advances `current_offset` to `new_offset`:
  - `earliest_retained = max(earliest_retained, new_offset.saturating_sub(ring_capacity_bytes))` (exact unsigned arithmetic; never decreases).
  - Bytes are ingested one-by-one identically whether delivered in one large `feed(chunk)` or partitioned across smaller `feed` calls, so eviction and checkpoint state are 100% invariant under legal chunk splits.
- `feed(chunk)` obeys `CNT-04` atomicity: if `chunk.len() > MAX_OFFSET - current_offset`, `feed` consumes `0` bytes, mutates no ring/checkpoint/mode/keyboard state, and returns `offset_overflow`.

### 2.2 Earliest-Boundary Anchor, Checkpoints, and `mark_gap` Barrier (`RNG-02`)

- A checkpoint captures `{ offset, modes, keyboard, dimensions }` **only** at positions where the underlying `StreamDecoder` is in `State::Ground` at a valid UTF-8 scalar boundary (never inside `Utf8Pending` or any active control sequence).
- **Slot-0 earliest-provable-boundary anchor (counted inside `max_checkpoints`):**
  - The ring maintains an **anchor** checkpoint at the earliest provable ground-state boundary `>= earliest_retained` (initially at `initial_offset`). The anchor counts as 1 slot toward `max_checkpoints` (so up to `max_checkpoints - 1` additional interior checkpoints may be retained).
  - **Never evict the anchor while `anchor.offset >= earliest_retained`:** When recording a new checkpoint at a ground-state boundary would exceed `max_checkpoints`, retain slot 0 (`anchor`) and evict the oldest non-anchor interior checkpoint (when `max_checkpoints == 1`, only `anchor` is retained). Thus a 1,024-byte ASCII feed into a 65,536-byte ring always retains `anchor` at offset `0` with zero false gaps, even when `max_checkpoints == 1`.
  - **Advancing the anchor on ring wrap:** Whenever `earliest_retained` advances past `anchor.offset`, an internal tail-eviction observer (initialized from `anchor`) steps across the outgoing bytes before they are dropped, advancing `anchor` to the **first ground-state boundary `>= new_earliest_retained`** (up to `hwm`, using the exact outgoing bytes and any retained ring bytes in `[anchor.offset, hwm)`). If the outgoing bytes entered an unfinished unit that has not returned to `State::Ground` by `hwm`, `anchor` becomes `None` until that unit finishes and reaches `State::Ground`.
  - **Chunk-independent cadence:** Ground-state boundaries are detected per completed scalar / C0 / C1 / control / query / diagnostic (after applying all mode and keyboard updates), independent of `Text` event batching. When a lookahead byte `b` at `pos` aborts an ill-formed UTF-8 prefix or incomplete control sequence `[start, pos)`, `pos` is a ground-state boundary before `b` is reprocessed.
- The library **never** infers a proven ground boundary by scanning an arbitrary retained suffix without a retained checkpoint/anchor.
- **`mark_gap()` barrier:** `mark_gap()` resets the decoder to `State::Ground`, sets all tracked modes (`MOD-05`) and keyboard state (`KBD-02`) to `unknown` with `source_offset = Some(current_offset)`, **clears all ring bytes and all prior checkpoints (including replacing any checkpoint already at `current_offset`)**, advances `earliest_retained = current_offset`, and installs a single fresh `anchor` at `current_offset` with the post-gap `unknown` modes/keyboard and current `dimensions`. Pre-gap known state can never win a tie at `current_offset`, and replay scans can never bridge across `mark_gap()`.

### 2.3 Positioned Resize Inputs and Safe Replay Floor (`RNG-03`)

- `resize(cols: u16, rows: u16)` validates `cols >= 1 && rows >= 1` (else returns `invalid_dimensions` without mutating state).
- Records `{ offset: current_offset, cols, rows }` (replacing any existing record at `current_offset` per `DLIM-03`), and updates `dimensions` on any retained checkpoint (including `anchor`) whose `offset == current_offset`.
- **Eviction and `resize_history_floor`:** Initialize `resize_history_floor = initial_offset`. If distinct-offset resize records exceed `max_resizes`, evict the oldest record at `evicted_offset`, update `dimensions_before_earliest = Some(evicted_dims)`, and advance `resize_history_floor = max(resize_history_floor, evicted_offset.saturating_add(1))`. Any snapshot whose `selected_start < resize_history_floor` conservatively triggers `size_mismatch` (`SNP-03`).
- Initial dimensions are supplied explicitly at construction as `Option<Dimensions>` (`Known { cols, rows }` or `Unknown`).

---

## 3. Snapshot, Continuity, Display-Family Replay, and Handoff (`SNP-*`)

### 3.1 Snapshot Result Shape and Generation Check (`SNP-01`)

`snapshot(generation, requested_cursor, viewer_dims, policy)` returns a `SnapshotResult` with these exact fields:
- `generation`: session's actual `u64` generation
- `earliest_retained`: `u64`
- `attach_offset`: `u64` (`session.current_offset` at snapshot time)
- `continuity`: `"complete"` | `"gap"` | `"resync_required"` | `"stale_generation"`
- `selected_interval`: `Option<[start, end)>` (always `Some([selected_start, hwm))` on successful replay, including empty success `[hwm, hwm)` when `selected_start == hwm`; `None` on early exits)
- `lost_interval`: `Option<[start, end)>`
- `modes_at_start`: `Option<ModeState>`
- `modes_at_end`: `ModeState` (mode state at `hwm`)
- `keyboard_at_start`: `Option<KeyboardState>`
- `keyboard_at_end`: `KeyboardState` (keyboard state at `hwm`)
- `replay_bytes`: `Vec<u8>` (hex in JSON)
- `reconciliation_bytes`: `Vec<u8>` (hex in JSON)
- `next_cursor`: `u64` (always equals `hwm`)
- `pending_suffix_start`: `Option<u64>`
- `repaint_required`: `bool`
- `repaint_reasons`: ordered, deduplicated list of canonical repaint reason codes
- `discarded_ranges`: non-overlapping sorted list of `{ start, end, reason }` in original stream offsets
- `reason_counts`: non-zero counts per discard reason

**Early-exit canonical fields:** On any early exit (`stale_generation`, `resync_required`, or `size_mismatch`), `replay_bytes = ""`, `reconciliation_bytes = ""`, `selected_interval = None`, `discarded_ranges = []`, `reason_counts = {}`, `next_cursor = hwm`, `attach_offset = current_offset`, `pending_suffix_start = current_pending_start`, `modes_at_end` and `keyboard_at_end` reflect state at `hwm`, and `repaint_required = true`.

- **Generation mismatch:** If `generation != session.generation`, return early exit with `continuity = "stale_generation"`, `repaint_reasons = ["stale_generation"]`, `lost_interval = None`, `modes_at_start = None`, `keyboard_at_start = None`.

### 3.2 High-Water Mark, Pending Suffix, Continuity, and Live Handoff (`SNP-02`)

- **High-water mark (`hwm`):** If the decoder is in `State::Ground`, `hwm = current_offset` and `pending_suffix_start = None`. If an unfinished UTF-8 scalar or control sequence is in progress starting at `unit_start`, `hwm = unit_start` and `pending_suffix_start = Some(unit_start)` (note `hwm < attach_offset` whenever a unit is pending).
- **Observable live-handoff filter (`filter_live_handoff(unit, raw_bytes_for_span, pre_modes, post_modes, pre_keyboard, post_keyboard, attach_offset, policy)`):**
  - Bytes in `[hwm, attach_offset)` are never emitted in `replay_bytes`.
  - Operates **once per completed top-level decoded unit** (excluding derived `ModeChange`, secondary paired `IncompleteControl`, and nested `C0` inside an enclosing unit per `PRJ-05`), so no unit crossing `attach_offset` can double-emit.
  - Returns `{ emit_bytes, reconciliation_bytes, repaint_required, repaint_reasons, discarded_range, suppressed }`.
  - **Evicted raw span fallback:** If `raw_bytes_for_span` is `None` (the complete original span `[start, end)` is unavailable after ring eviction), **never** emit a retained suffix: return `emit_bytes = ""`, `reconciliation_bytes = ""`, `suppressed = true`, `repaint_required = true`, `repaint_reasons = ["no_proven_boundary"]`, `discarded_range = None`.
  - **Historical completion (`unit.range.start < attach_offset`):**
    - Applies the `SNP-04` historical replay policy to the entire completed unit.
    - If the unit is a tracked mode/keyboard/reset sequence (`DECSET`/`DECRST`/`RIS`/`DECSTR`/Kitty/`modifyOtherKeys`): `emit_bytes = ""`, `suppressed = true`, `discarded_range = Some([start, end), "suppressed_mode_change")`, AND computes `reconciliation_bytes` from `(pre_modes, pre_keyboard)` -> `(post_modes, post_keyboard)` using the exact `SNP-04` reconciliation encoder so the viewer never stays stuck in the pre-unit mode! If the unit activated `alternate_screen` or left an unknown/overflowed Kitty stack, sets `repaint_required = true` with the corresponding `repaint_reasons`.
    - If the unit is an unsupported state-changing control (`suppressed_control`): `emit_bytes = ""`, `suppressed = true`, `repaint_required = true`, `repaint_reasons = ["unsupported_state_change"]`.
    - If the unit is a `QRY-01` query, `OSC 52` write, `OSC 0/2` title, or `BEL`: `emit_bytes = ""`, `reconciliation_bytes = ""`, `suppressed = true`, `discarded_range` recorded with the `SNP-04` reason.
    - If the unit is an admitted display-family unit (and not suppressed by alternate-screen-to-main filtering): `emit_bytes = raw_bytes_for_span`, `reconciliation_bytes = ""`, `suppressed = false`, `discarded_range = None`.
  - **Live unit (`unit.range.start >= attach_offset`):** Live delivery applies unmodified (`emit_bytes = raw_bytes_for_span`, `reconciliation_bytes = ""`, `repaint_required = false`, `repaint_reasons = []`, `discarded_range = None`, `suppressed = false`).
- **Invalid cursor (`requested_cursor > hwm`):** Covers both `hwm < requested_cursor <= current_offset` and `requested_cursor > current_offset`. Returns early exit with `continuity = "resync_required"`, `repaint_reasons = ["no_proven_boundary"]`, `lost_interval = None`, `modes_at_start = None`, `keyboard_at_start = None`.
- **Evicted pending suffix (`hwm < earliest_retained`):** Returns early exit with `continuity = "resync_required"`, `repaint_reasons = ["no_proven_boundary"]`, `lost_interval = if requested_cursor < hwm { Some([requested_cursor, hwm)) } else { None }` (never inverted), `modes_at_start = None`, `keyboard_at_start = None`.
- **Selecting `selected_start` (when `requested_cursor <= hwm` and `hwm >= earliest_retained`):**
  - Let `floor = max(requested_cursor, earliest_retained)`.
  - If a retained checkpoint (including `anchor`) exists with `earliest_retained <= cp.offset <= floor`: scan forward from the latest such `cp` through retained ring bytes up to `hwm` to find the **first proven ground boundary `selected_start >= floor`** (`selected_start <= hwm`), recording exact `modes_at_start`, `keyboard_at_start`, and `dimensions_at_start` at `selected_start`.
  - Else if a retained checkpoint exists with `floor < cp.offset <= hwm`: choose the earliest such checkpoint (`selected_start = cp.offset`).
  - Else (no retained checkpoint/anchor in `[earliest_retained, hwm]`): return early exit with `continuity = "resync_required"`, `repaint_reasons = ["no_proven_boundary"]`, `lost_interval = if requested_cursor < hwm { Some([requested_cursor, hwm)) } else { None }`, `modes_at_start = None`, `keyboard_at_start = None`.
- **Continuity and `lost_interval`:**
  - If `requested_cursor < selected_start`: `continuity = "gap"`, `lost_interval = Some([requested_cursor, selected_start))`.
  - If `requested_cursor == selected_start`: `continuity = "complete"`, `lost_interval = None`.

### 3.3 Dimension Match, Transient Alternate Screen, and Repaint Precedence (`SNP-03`)

Canonical `repaint_reasons` priority order:
1. `stale_generation`
2. `no_proven_boundary`
3. `size_mismatch`
4. `history_gap`
5. `alternate_screen`
6. `unsupported_state_change`

- **Transient alternate-screen tracking:** The ring tracks `last_alt_screen_active_offset: Option<u64>` (updated whenever `alternate_screen` is `Known(true)` at an offset or activated by `DECSET ?1049/?1047/?47h`). `alt_screen_involved` is `true` iff `modes_at_start.alternate_screen.value == Known(true)` OR `modes_at_end.alternate_screen.value == Known(true)` OR `last_alt_screen_active_offset.is_some_and(|off| off >= selected_start && off < hwm)`.
- **Dimension check (`size_mismatch`):** Historical replay of `[selected_start, hwm)` is offered **only** when:
  1. `selected_start >= resize_history_floor`, AND
  2. `dimensions_at(selected_start) == Some(viewer_dims)`, AND
  3. no resize record in `(selected_start, hwm]` carries dimensions `!= viewer_dims`.
  - If any condition fails: return the early-exit empty replay (`selected_interval = None`, `replay_bytes = ""`, `reconciliation_bytes = ""`, `discarded_ranges = []`, `reason_counts = {}`), retaining `continuity`, `lost_interval`, `modes_at_start`, and `keyboard_at_start`, with `repaint_required = true` and `repaint_reasons` containing `size_mismatch` (plus `history_gap` if `continuity == "gap"`, plus `alternate_screen` if `alt_screen_involved`, in canonical order).
- On successful replay (`selected_interval = Some([selected_start, hwm))`):
  - If `continuity == "gap"`: include `history_gap` and `repaint_required = true`.
  - If `alt_screen_involved`: include `alternate_screen` and `repaint_required = true`.
  - Only `stale_generation`, `no_proven_boundary`, and `size_mismatch` clear `replay_bytes`; `history_gap`, `alternate_screen`, and `unsupported_state_change` retain `replay_bytes` while setting `repaint_required = true`.

### 3.4 Display-Family Replay Grammar and Canonical Reconciliation (`SNP-04`)

- **Replay policy (`ReplayPolicy`):** `{ strip_bidi: bool (default true), invalid_utf8_mode: "replace" | "omit" (default "replace") }`.
- **Non-EOF boundary at `hwm`:** When replaying `[selected_start, hwm)` and `pending_suffix_start == Some(hwm)` (so `hwm < current_offset`), `hwm` is **not** EOF. Any ill-formed UTF-8 prefix ending at `hwm` was already aborted by the lookahead byte at `hwm` during ingest and must be classified as `invalid_utf8` (never `incomplete_utf8`).
- **Transient alternate-screen display suppression:** While replaying `[selected_start, hwm)`, track the running `alternate_screen` mode across the interval. Whenever `modes_at_end.alternate_screen.value == Known(false)` and the running `alternate_screen` mode is `Known(true)`, any display-family unit emitted during that transient alternate-screen interval is **suppressed** with discard reason `suppressed_alternate_screen` (so alternate-screen TUI frames never paint onto the main screen).
- **Admitted display family (emitted verbatim from original source bytes in `[selected_start, hwm)` when not suppressed above):**
  - Valid UTF-8 text (excluding C1 scalars `U+0080..=U+009F`, and excluding bidi overrides when `policy.strip_bidi == true`)
  - Display C0 controls in `ground`: `\t` (`0x09`), `\n` (`0x0A`), `\r` (`0x0D`), and `BS` (`0x08`)
  - Clean SGR (`CSI <params> m`, no private marker, no intermediates, `had_embedded_c0_or_del == false`)
  - Clean cursor movement & positioning (`had_embedded_c0_or_del == false`, no private marker, no intermediates): `CSI` finals `A`, `B`, `C`, `D`, `E`, `F`, `G`, `H`, `d`, `f`, `s`, `u`; `ESC 7`, `ESC 8`
  - Clean erase & edit (`had_embedded_c0_or_del == false`, no private marker, no intermediates): `CSI` finals `J`, `K`, `X`, `@`, `P`, `L`, `M`
  - Clean character-set selection (`had_embedded_c0_or_del == false`): `ESC ( X` and `ESC ) X` where `X` in `{ 'B', '0', 'A' }`
- **Suppressed spans (0 bytes emitted, non-overlapping ownership per `PRJ-05`):**
  - Every `QRY-01` query -> `suppressed_query`
  - `OSC 52` non-query clipboard writes -> `suppressed_clipboard`
  - `OSC 0` / `OSC 2` historical titles -> `suppressed_title`
  - `BEL` (`0x07`) in `ground` -> `suppressed_bell`
  - Non-display C0 & `DEL` in `ground` -> `suppressed_c0`
  - UTF-8 C1 scalars `U+0080..=U+009F` and `c1_raw` -> `suppressed_c1`
  - Bidi overrides (when `strip_bidi == true`) -> `suppressed_bidi`
  - Transient alternate-screen display units (when `modes_at_end.alternate_screen == Known(false)`) -> `suppressed_alternate_screen`
  - Tracked `DECSET`/`DECRST`, `RIS`, `DECSTR`, Kitty keyboard (`CSI > ... u`, `CSI < ... u`, `CSI = ... u`), and `modifyOtherKeys` (`CSI > 4 ... m`) -> `suppressed_mode_change`
  - Invalid UTF-8 -> `invalid_utf8` (emits `U+FFFD` under `"replace"` or 0 bytes under `"omit"`)
  - Overflow/malformed/incomplete/cancelled diagnostics -> `control_overflow` / `param_overflow` / `malformed_control` / `incomplete_control` (single primary-cause entry per `PRJ-05`)
  - All other unsupported controls -> `suppressed_control`
- **Exhaustive `unsupported_state_change` predicate:** Add `unsupported_state_change` to `repaint_reasons` (and set `repaint_required = true`) iff `[selected_start, hwm)` contains any `Event::Csi`, `Event::Esc`, `Event::Dcs`, `Event::ControlString`, or `Event::Osc` that is classified as `suppressed_control`, OR if keyboard reconciliation is skipped due to `unknown`/`overflowed` active stack below.
- **Exact canonical `reconciliation_bytes` encoding (strict fixed order):**
  1. **Tracked modes (excluding `sync_output`), in `MOD-01` order:** `bracketed_paste` (`2004`), `alternate_screen` (canonical alias **`1049`**), `cursor_visible` (`25`), `focus_reporting` (`1004`), `mouse_x10_normal` (`1000`), `mouse_button_event` (`1002`), `mouse_any_event` (`1003`), `mouse_sgr` (`1006`).
     - For each mode `m`: if `modes_at_end[m].value` is `Known(e)` AND `modes_at_end[m].value != modes_at_start[m].value` (including `Unknown -> Known`), emit `\x1b[?<P>h` (for `true`) or `\x1b[?<P>l` (for `false`).
  2. **`sync_output` (`2026`) force-off (always after step 1):**
     - Replay never emits `\x1b[?2026h`.
     - If `modes_at_start.sync_output.value != Known(false)` OR `modes_at_end.sync_output.value != Known(false)` (covering both `Known(true)` and `Unknown`), emit `\x1b[?2026l` so a reattaching viewer never stalls in synchronized output.
  3. **Keyboard protocol reconciliation (after step 2):**
     - `modify_other_keys`: if `keyboard_at_end.modify_other_keys.value` is `Known(lvl)` AND `!= keyboard_at_start.modify_other_keys.value`, emit `\x1b[>4;<lvl>m`.
     - Active Kitty stack reconciliation:
       - If `modes_at_end.alternate_screen.value == Unknown`: emit no Kitty stack bytes; if either `main_stack` or `alt_stack` changed in `(status, entries, overflowed)` (excluding `source_offset`) between `keyboard_at_start` and `keyboard_at_end`, add `unsupported_state_change` to `repaint_reasons` (`repaint_required = true`).
       - Otherwise select the end-active screen (`alt_stack` if `Known(true)`, `main_stack` if `Known(false)`) and compare `(status, entries, overflowed)` (excluding `source_offset`) of **that same screen's stack** in `keyboard_at_start` vs `keyboard_at_end`:
         - If equal: emit no Kitty stack bytes.
         - If different and `end_stack` is `Known { entries, overflowed: false }`: emit `\x1b[<64u` (pop up to `CEILING_KEYBOARD_STACK_DEPTH = 64` entries to clear any prior stack depth) followed by `\x1b[><f>u` for each `f` in `entries` in bottom-to-top order.
         - If different and `end_stack` is `Unknown` or `overflowed == true`: emit no Kitty stack bytes and add `unsupported_state_change` to `repaint_reasons` (`repaint_required = true`).

---

## 4. Keyboard Protocol State (`KBD-*`)

### 4.1 Per-Screen Kitty Flag Stacks and `modifyOtherKeys` (`KBD-01`)

- Maintain two independent stacks (`main_stack`, `alt_stack`) plus `modify_other_keys`:
  - Stack shape: `{ "status": "known", "entries": [u8, ...], "overflowed": bool, "source_offset": nullable offset }` or `{ "status": "unknown", "source_offset": nullable offset }`.
  - `modify_other_keys` shape: `{ "value": { "status": "known", "level": 0|1|2 } | { "status": "unknown" }, "source_offset": nullable offset }`.
  - Under `FreshTerminal`: `main_stack = known([], false, null)`, `alt_stack = known([], false, null)`, `modify_other_keys = known(0, null)`.
  - Under `LateAttach`: `main_stack = unknown(null)`, `alt_stack = unknown(null)`, `modify_other_keys = unknown(null)`.
- Active screen is `alt_stack` when `modes.alternate_screen.value == Known(true)`, `main_stack` when `Known(false)`. If `alternate_screen.value == Unknown`, any recognized Kitty stack sequence sets **both** `main_stack` and `alt_stack` to `unknown(Some(seq_start))`.
- Recognized sequences (`had_embedded_c0_or_del == false`, no intermediates, no subparameters):
  - **Push (`CSI > flags u`):** 0 params (`flags = 0`) or 1 clean param `flags <= 31`. If active stack is `known`: if `entries.len() == max_keyboard_stack_depth`, drop `entries[0]` and set `overflowed = true`; push `flags`; set `source_offset = Some(seq_start)`.
  - **Pop (`CSI < count u`):** 0 params or `count == 0` -> `count = 1`; 1 clean param `count`. If active stack is `known`: if `count > entries.len()` and `overflowed == true`, transition stack to `unknown(Some(seq_start))`; otherwise pop `min(count, entries.len())` entries and set `source_offset = Some(seq_start)`.
  - **Set/Modify (`CSI = flags ; mode u`):** 1 or 2 clean params (`flags <= 31`, `mode` omitted -> `1`, else `mode` in `{1, 2, 3}`). If active stack is `known`: if `entries.is_empty()`, push `0`; let `top = entries.last_mut()`: `mode == 1` sets `*top = flags`, `mode == 2` sets `*top |= flags`, `mode == 3` sets `*top &= !flags`; set `source_offset = Some(seq_start)`.
  - **`modifyOtherKeys` (`CSI > 4 ; level m` or `CSI > 4 m`):** `level` omitted -> `0`, else `level` in `{0, 1, 2}`. Sets `modify_other_keys = known(level)` with `source_offset = Some(seq_start)`.

### 4.2 Gap and Reset Semantics (`KBD-02`)

- `mark_gap()`: sets `main_stack`, `alt_stack`, and `modify_other_keys` to `unknown` with `source_offset = Some(current_offset)`.
- `RIS` (`ESC c`, clean): resets `main_stack = known([], false, Some(seq_start))`, `alt_stack = known([], false, Some(seq_start))`, `modify_other_keys = known(0, Some(seq_start))`.
- `DECSTR` (`CSI ! p`, clean): resets the active screen's stack (or both stacks if `alternate_screen.value == Unknown`) to `known([], false, Some(seq_start))` and `modify_other_keys = known(0, Some(seq_start))`.

---

## 5. Title Extraction and Per-Viewer Coalescing (`TTL-*`)

### 5.1 Bounded Plain-Text Title Extraction (`TTL-01`)

- Triggered on complete `OSC 0` or `OSC 2` events (`code` in `{0, 2}`).
- Sanitization: decode UTF-8 strictly (replacing maximal ill-formed subparts with `U+FFFD`); strip all C0 (`0x00..=0x1F`), `DEL` (`0x7F`), UTF-8 C1 (`U+0080..=U+009F`), and bidi override scalars (`U+202A..=U+202E`, `U+2066..=U+2069`, `U+200E`, `U+200F`, `U+061C`).
- Truncation: keep the longest prefix of valid UTF-8 scalars whose total byte length is `<= limits.max_title_bytes`. Set `truncated = true` iff any surviving scalar was dropped to satisfy `max_title_bytes`.
- **`TitleUpdate` shape:** `{ text_bytes: Vec<u8> (lowercase hex in JSON), truncated: bool, source_offset: u64 }` where `source_offset` is `seq_start` of the originating `OSC 0` or `OSC 2` sequence.

### 5.2 Per-Viewer Coalescer (`TTL-02`)

- **`viewer_id` validation:** `viewer_id` is a UTF-8 string (text wrappers must reject unpaired UTF-16 surrogates) with `1 <= viewer_id.len() <= 128` UTF-8 bytes; otherwise return `invalid_viewer_id`.
- `register_viewer(viewer_id, min_interval_ms)`: validates `viewer_id` (`invalid_viewer_id`), `min_interval_ms <= MAX_SAFE_CAPACITY` (`invalid_clock`), uniqueness (`duplicate_viewer`), and active viewers `< limits.max_viewers` (`viewer_limit_exceeded`).
- `unregister_viewer(viewer_id)`: removes viewer state; returns `unknown_viewer` if absent.
- `on_title(viewer_id, title, now_ms)` and `tick(viewer_id, now_ms)`:
  - Validate `viewer_id` (`unknown_viewer` if unregistered) and `now_ms <= MAX_SAFE_CAPACITY` (`invalid_clock`).
  - For `on_title`: validate `title.text_bytes.len() <= limits.max_title_bytes` and valid UTF-8 (else return `invalid_title` atomically without mutating viewer state, ensuring stored titles are always bounded by `max_title_bytes` even if constructed directly).
  - **Backward clock refusal:** If `last_clock_ms` is `Some(prev)` and `now_ms < prev`, return `backward_clock` atomically without mutating any viewer state.
  - **Consecutive-duplicate equality:** Two `TitleUpdate` values are equal for duplicate suppression iff `a.text_bytes == b.text_bytes && a.truncated == b.truncated` (ignoring `source_offset`).
  - Let `due = last_sent_ms.is_none() || (now_ms - last_sent_ms >= min_interval_ms)` (inclusive due time).
  - On `on_title`: advance `last_clock_ms = Some(now_ms)`. If equal to `last_delivered`, set `pending = None`, emit `delivered = None`. Else if `due`, emit `delivered = Some(title)`, set `last_delivered = Some(title)`, `last_sent_ms = Some(now_ms)`, `pending = None`. Else store `pending = Some(title)`, emit `delivered = None`.
  - On `tick`: advance `last_clock_ms = Some(now_ms)`. If `pending` is `Some(t)` and `due`: if equal to `last_delivered`, clear `pending = None`, emit `delivered = None`; else emit `delivered = Some(t)`, set `last_delivered = Some(t)`, `last_sent_ms = Some(now_ms)`, `pending = None`. Else emit `delivered = None`.
  - Both return `{ delivered: Option<TitleUpdate>, next_due_ms: Option<u64> }` where `next_due_ms` is computed per `DLIM-02` only when `pending.is_some()`.

---

## 6. Inbound Bracketed-Paste Splitter (`INB-*`)

### 6.1 Independent Offset Domain (`INB-01`)

- `InboundSplitter` tracks its own `u64` byte offset starting at `initial_offset` (default `0`), completely independent of outbound PTY stream offsets.
- Obeys `CNT-04` (`offset_overflow` is call-atomic and excluded from chunk-partition invariance) and `DEC-14`/`DEC-15` (empty `feed(&[])` is a no-op; `finish()` is idempotent; `feed()` after `finish()` returns `stream_finished`).

### 6.2 Marker Recognition, Longest-Suffix Mismatch Recovery, Nesting, Cap, and EOF (`INB-02`)

- Recognizes exact 6-byte markers:
  - Start marker: `ESC [ 200 ~` (`1b 5b 32 30 30 7e`)
  - End marker: `ESC [ 201 ~` (`1b 5b 32 30 31 7e`)
- **Longest-suffix prefix retention on mismatch:** In both `Keystroke` and `InPaste`/`InPasteDiscard` states, the splitter retains at most a 5-byte prefix matching a strict prefix of either marker (`\x1b`, `\x1b[`, `\x1b[2`, `\x1b[20`, `\x1b[200`, `\x1b[201`). When `prefix || b` is neither a marker nor a strict prefix of either marker, find the **longest suffix** of `prefix || b` that IS a strict prefix of either marker (possibly empty), emit the displaced leading bytes as keystrokes/payload (checking `max_inbound_paste_bytes` in `InPaste`), and retain only that longest suffix as the new `prefix` (e.g., `ESC ESC [ 200 ~` emits the first `ESC` and retains the second `ESC` so `ESC [ 200 ~` matches cleanly).
- **Outside an active paste (`Keystroke` state):**
  - Displaced non-marker bytes emit `InboundEvent::Keystrokes { range, bytes }` (adjacent contiguous keystroke spans may coalesce within one `feed()`).
  - Complete `ESC [ 200 ~` enters `InPaste` with `frame_start = marker_start`.
  - Complete `ESC [ 201 ~` emits `InboundEvent::UnmatchedPasteEnd { range: [marker_start, marker_end) }` and stays in `Keystroke` state.
- **Inside an active paste (`InPaste` / `InPasteDiscard` state):**
  - Complete `ESC [ 200 ~` inside `InPaste`: sets `had_nested_start = true` and appends those 6 bytes to payload (if `payload.len() + 6 > max_inbound_paste_bytes`, clears payload and enters `InPasteDiscard`).
  - Any payload byte(s) that would cause `payload.len() > max_inbound_paste_bytes`: clears retained payload immediately and enters `InPasteDiscard` (`O(1)` memory until `ESC [ 201 ~` or `finish()`).
  - Complete `ESC [ 201 ~`:
    - From `InPaste`: emits `InboundEvent::BracketedPaste { range: [frame_start, marker_end), payload, had_nested_start }` and returns to `Keystroke` state.
    - From `InPasteDiscard`: emits `InboundEvent::PasteOverflow { range: [frame_start, marker_end) }` and returns to `Keystroke` state.
- **EOF (`finish()`):**
  - In `Keystroke` state: if a 1–5 byte incomplete marker prefix is buffered, flush it as `InboundEvent::Keystrokes { range, bytes }`.
  - In `InPaste`: any buffered 1–5 byte incomplete marker prefix counts toward payload size at EOF (`overflowed = payload.len() + prefix.len() > limits.max_inbound_paste_bytes`). Emits `InboundEvent::IncompletePaste { range: [frame_start, eof), overflowed }` (no `BracketedPaste` event is emitted) and resets to `Keystroke` state.
  - In `InPasteDiscard`: emits `InboundEvent::IncompletePaste { range: [frame_start, eof), overflowed: true }` and resets to `Keystroke` state.
