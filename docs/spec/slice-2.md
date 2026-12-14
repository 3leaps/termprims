<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# `termprims` Slice 2 (Detached-Session) Contract Specification

**Contract revision:** `v2-draft-01`
**Profile:** `unix-pty-xterm-v1` (additive over Slice 1 `v1-draft-07`)
**Status:** Draft for architecture and security review (Step 4)

This specification defines the normative behavior for Slice 2 (detached-session primitives) of `termprims`, building on [`slice-1.md`](slice-1.md) (`v1-draft-07`) without altering any Slice 1 clause or conformance digest:

1. Detached-session limits, wide-offset arithmetic, and tie-breaking (`DLIM-*`)
2. Capped raw ring, ingest-time ground-state checkpoints, and positioned resizes (`RNG-*`)
3. Snapshot, continuity, gap reporting, display-family replay, and live handoff (`SNP-*`)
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
| `max_checkpoints` | 256 | 16384 | Maximum retained ingest-time ground-state checkpoints |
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
- Repeated `resize` calls at the **same** source offset replace the existing resize record at that offset in place (never creating duplicate same-offset records or exhausting `max_resizes`).

---

## 2. Capped Ring, Ground-State Checkpoints, and Resizes (`RNG-*`)

### 2.1 Generation and Raw Ring Eviction (`RNG-01`)

- A `SessionRing` carries an immutable `generation: u64`, an `initial_offset: u64` (`CNT-05`), and a FIFO raw byte buffer capped at `ring_capacity_bytes`.
- `earliest_retained` starts at `initial_offset`. After `feed(chunk)` advances `current_offset` to `new_offset`:
  - `earliest_retained = max(initial_offset, new_offset.saturating_sub(ring_capacity_bytes))` (exact unsigned arithmetic).
  - If `chunk.len() >= ring_capacity_bytes`, the ring retains strictly the final `ring_capacity_bytes` bytes of `chunk`.
- `feed(chunk)` obeys `CNT-04` atomicity: if `chunk.len() > MAX_OFFSET - current_offset`, `feed` consumes `0` bytes, mutates no ring/checkpoint/mode/keyboard state, and returns `offset_overflow`.

### 2.2 Ingest-Time Ground-State Checkpoints (`RNG-02`)

- A checkpoint captures `{ offset, modes, keyboard, dimensions }` **only** at positions where the underlying `StreamDecoder` is in `State::Ground` at a valid UTF-8 scalar boundary (never inside `Utf8Pending` or any active control sequence).
- An initial checkpoint is recorded at `initial_offset`.
- Whenever `feed` returns to `State::Ground` after completing a top-level event, the ring records a checkpoint at that offset (updating in place if a checkpoint already exists at that offset).
- **Eviction:**
  - Any checkpoint with `cp.offset < earliest_retained` is evicted immediately on ring wrap.
  - If recording a new checkpoint would exceed `max_checkpoints`, evict the oldest retained checkpoint so retained checkpoints never exceed `max_checkpoints`.
- The library **never** infers a proven ground boundary by scanning an arbitrary retained suffix without a retained checkpoint.
- `mark_gap()` resets the decoder to `State::Ground`, sets all tracked modes (`MOD-05`) and keyboard stacks (`KBD-02`) to `unknown`, and records a ground-state checkpoint at `current_offset`.

### 2.3 Positioned Resize Inputs (`RNG-03`)

- `resize(cols: u16, rows: u16)` validates `cols >= 1 && rows >= 1` (else returns `invalid_dimensions` without mutating state).
- Records `{ offset: current_offset, cols, rows }` (replacing any existing record at `current_offset` per `DLIM-03`).
- If distinct-offset resize records exceed `max_resizes`, evict the oldest record while retaining a single `dimensions_before_earliest: Option<Dimensions>` anchor so the effective dimensions at any retained checkpoint remain exact.
- Initial dimensions are supplied explicitly at construction as `Option<Dimensions>` (`Known { cols, rows }` or `Unknown`).

---

## 3. Snapshot, Continuity, Display-Family Replay, and Handoff (`SNP-*`)

### 3.1 Snapshot Inputs and Generation Check (`SNP-01`)

`snapshot(generation, requested_cursor, viewer_dims, policy)` returns a `SnapshotResult`:
- `generation`: session's actual `u64` generation
- `earliest_retained`: `u64`
- `continuity`: `"complete"` | `"gap"` | `"resync_required"` | `"stale_generation"`
- `selected_interval`: `Option<[start, end)>`
- `lost_interval`: `Option<[start, end)>`
- `modes_at_start`: `Option<ModeState>`
- `modes_at_end`: `ModeState`
- `keyboard_at_start`: `Option<KeyboardState>`
- `keyboard_at_end`: `KeyboardState`
- `replay_bytes`: `Vec<u8>` (hex in JSON)
- `reconciliation_bytes`: `Vec<u8>` (hex in JSON)
- `next_cursor`: `u64`
- `pending_suffix_start`: `Option<u64>`
- `repaint_required`: `bool`
- `repaint_reasons`: ordered, deduplicated list of canonical repaint reason codes
- `discarded_ranges`: non-overlapping sorted list of `{ start, end, reason }` in original stream offsets
- `reason_counts`: non-zero counts per discard reason

If `generation != session.generation`:
- Return immediately with `continuity = "stale_generation"`, `repaint_required = true`, `repaint_reasons = ["stale_generation"]`, `selected_interval = None`, `lost_interval = None`, `modes_at_start = None`, `keyboard_at_start = None`, `replay_bytes = ""`, `reconciliation_bytes = ""`, `next_cursor = hwm`, `pending_suffix_start = current_pending_start`.

### 3.2 High-Water Mark, Proven Start, Pending Suffix, and Continuity (`SNP-02`)

- **High-water mark (`hwm`):** If the decoder is currently in `State::Ground`, `hwm = current_offset` and `pending_suffix_start = None`. If an unfinished UTF-8 scalar or control sequence is in progress starting at `unit_start`, `hwm = unit_start` and `pending_suffix_start = Some(unit_start)`.
  - **Handoff guarantee:** Bytes in `[hwm, current_offset)` are **never** emitted in `replay_bytes`. When that unfinished unit later completes during live feeding, its start offset `< hwm` identifies it as pre-attach, so historical effect suppression applies to the entire completed unit.
- **Invalid future cursor:** If `requested_cursor > current_offset`, return `continuity = "resync_required"`, `repaint_required = true`, `repaint_reasons = ["no_proven_boundary"]`, `selected_interval = None`, `lost_interval = None`, `replay_bytes = ""`, `next_cursor = hwm`.
- **Selecting `selected_start`:**
  - Let `floor = max(requested_cursor, earliest_retained)`.
  - If a retained checkpoint `cp` exists with `cp.offset <= floor` and `cp.offset >= earliest_retained`: scan forward from the latest such `cp` through retained ring bytes up to `hwm` to find the **first proven ground boundary `b >= floor`** (`b <= hwm`).
  - Otherwise, if a retained checkpoint `cp` exists with `floor < cp.offset <= hwm`: let `selected_start = cp.offset` (the earliest retained checkpoint in `(floor, hwm]`).
  - Otherwise (no retained checkpoint at or before `hwm`, e.g., ring evicted inside an unfinished control string or all checkpoints evicted): return `continuity = "resync_required"`, `repaint_required = true`, `repaint_reasons = ["no_proven_boundary"]`, `selected_interval = None`, `lost_interval = Some([requested_cursor, hwm))`, `replay_bytes = ""`, `next_cursor = hwm`.
- **Continuity and `lost_interval`:**
  - If `requested_cursor < selected_start`: `continuity = "gap"`, `lost_interval = Some([requested_cursor, selected_start))`.
  - If `requested_cursor == selected_start`: `continuity = "complete"`, `lost_interval = None`.

### 3.3 Dimension Match and Repaint Precedence (`SNP-03`)

Canonical `repaint_reasons` priority order:
1. `stale_generation`
2. `no_proven_boundary`
3. `size_mismatch`
4. `history_gap`
5. `alternate_screen`
6. `unsupported_state_change`

- **Dimension check (`size_mismatch`):** Historical replay of `[selected_start, hwm)` is offered **only** when `dimensions_at(selected_start) == Some(viewer_dims)` AND no resize occurred strictly within `(selected_start, hwm]` with different dimensions.
  - If dimensions at `selected_start` are `Unknown`, differ from `viewer_dims`, or changed within `(selected_start, hwm]`: add `size_mismatch` to `repaint_reasons`, set `repaint_required = true`, `replay_bytes = ""`, `selected_interval = None`, `next_cursor = hwm`.
- If `continuity == "gap"`: add `history_gap` and set `repaint_required = true` (replay of `[selected_start, hwm)` is still emitted when dimensions match so the viewer sees the retained tail plus explicit gap!).
- If `modes_at_start.alternate_screen == Known(true)` or `modes_at_end.alternate_screen == Known(true)`: add `alternate_screen` and set `repaint_required = true`.

### 3.4 Display-Family Replay Grammar and End Reconciliation (`SNP-04`)

When replay is offered for `[selected_start, hwm)`:
- **Admitted display family (emitted verbatim from original source bytes):**
  - Valid UTF-8 text (excluding C1 scalars `U+0080..=U+009F`, and excluding bidi overrides when `policy.strip_bidi == true`)
  - Display C0 controls in `ground`: `\t` (`0x09`), `\n` (`0x0A`), `\r` (`0x0D`), and `BS` (`0x08`)
  - Clean SGR (`CSI <params> m`, no private marker, no intermediates, `had_embedded_c0_or_del == false`)
  - Clean cursor movement & positioning (`had_embedded_c0_or_del == false`, no private marker, no intermediates): `CSI` finals `A` (`CUU`), `B` (`CUD`), `C` (`CUF`), `D` (`CUB`), `E` (`CNL`), `F` (`CPL`), `G` (`CHA`), `H` (`CUP`), `d` (`VPA`), `f` (`HVP`), `s` (`SCOSC`), `u` (`SCORC`), plus `ESC 7` (`DECSC`) and `ESC 8` (`DECRC`)
  - Clean erase & edit (`had_embedded_c0_or_del == false`, no private marker, no intermediates): `CSI` finals `J` (`ED`), `K` (`EL`), `X` (`ECH`), `@` (`ICH`), `P` (`DCH`), `L` (`IL`), `M` (`DL`)
  - Character-set selection (`had_embedded_c0_or_del == false`): `ESC ( X` and `ESC ) X` where `X` in `{ 'B', '0', 'A' }`
- **Suppressed effects (0 bytes emitted, recorded in `discarded_ranges` & `reason_counts`):**
  - Every `QRY-01` query -> `suppressed_query`
  - `OSC 52` clipboard writes -> `suppressed_clipboard`
  - `OSC 0` / `OSC 2` historical titles -> `suppressed_title`
  - `BEL` (`0x07`) -> `suppressed_bell`
  - `DECSET`/`DECRST`/`RIS`/`DECSTR` and Kitty keyboard / `modifyOtherKeys` sequences -> `suppressed_mode_change` (applied through `modes_at_start` / `modes_at_end` and `reconciliation_bytes`, never passed raw!)
  - All other unsupported controls -> `suppressed_control` (and adds `unsupported_state_change` to `repaint_reasons` if it is a state-changing CSI/ESC/DCS/OSC outside the display family)
  - Invalid/incomplete UTF-8 and overflow/malformed diagnostics follow `PRJ-05` non-overlapping ownership.
- **End-state reconciliation (`reconciliation_bytes`):**
  - Generated deterministically in canonical `MOD-01` order for modes whose `modes_at_end` value is `Known` and differs from `modes_at_start` (or if `modes_at_end.sync_output == Known(true)`, **always** emits `\x1b[?2026l` so a reattaching viewer never stalls in synchronized output!).
  - `reconciliation_bytes` never contains queries, clipboard ops, bells, or titles.

---

## 4. Keyboard Protocol State (`KBD-*`)

### 4.1 Per-Screen Kitty Flag Stacks and `modifyOtherKeys` (`KBD-01`)

- Maintain two independent stacks: `main_stack` and `alt_stack`, plus `modify_other_keys: TriStateLevel` (`unknown` | `known(0 | 1 | 2)` with `source_offset`).
- Each stack is either `{ "status": "unknown" }` or `{ "status": "known", "entries": [u8, ...], "overflowed": bool }`.
  - Under `FreshTerminal`: `main_stack = known([], false)`, `alt_stack = known([], false)`, `modify_other_keys = known(0)`.
  - Under `LateAttach`: `main_stack = unknown`, `alt_stack = unknown`, `modify_other_keys = unknown`.
- Active screen is `alt_stack` when `modes.alternate_screen == Known(true)`, `main_stack` when `Known(false)`. If `alternate_screen == Unknown`, any Kitty stack sequence sets **both** `main_stack` and `alt_stack` to `unknown`.
- Recognized sequences (`had_embedded_c0_or_del == false`, no intermediates, no subparameters):
  - **Push (`CSI > flags u`):** 0 params (`flags = 0`) or 1 clean param `flags <= 31`. If stack is `known`: if `entries.len() == max_keyboard_stack_depth`, drop `entries[0]` and set `overflowed = true`; push `flags`.
  - **Pop (`CSI < count u`):** 0 params or `count == 0` -> `count = 1`; 1 clean param `count`. If stack is `known`: if `count > entries.len()` and `overflowed == true`, transition stack to `unknown` (underflow past evicted history); otherwise pop `min(count, entries.len())` entries.
  - **Set/Modify (`CSI = flags ; mode u`):** 1 or 2 clean params (`flags <= 31`, `mode` omitted -> `1`, else `mode` in `{1, 2, 3}`). If stack is `known`: if `entries.is_empty()`, push `0`; let `top = entries.last_mut()`:
    - `mode == 1`: `*top = flags`
    - `mode == 2`: `*top |= flags`
    - `mode == 3`: `*top &= !flags`
  - **`modifyOtherKeys` (`CSI > 4 ; level m` or `CSI > 4 m`):** `level` omitted -> `0`, else `level` in `{0, 1, 2}`. Sets `modify_other_keys = known(level)` with `source_offset = Some(seq_start)`.

### 4.2 Gap and Reset Semantics (`KBD-02`)

- `mark_gap()`: sets `main_stack`, `alt_stack`, and `modify_other_keys` to `unknown` (`source_offset = Some(current_offset)`).
- `RIS` (`ESC c`, clean): resets `main_stack = known([], false)`, `alt_stack = known([], false)`, `modify_other_keys = known(0)`.
- `DECSTR` (`CSI ! p`, clean): resets the active screen's stack (or both stacks if `alternate_screen == unknown`) to `known([], false)` and `modify_other_keys = known(0)`.

---

## 5. Title Extraction and Per-Viewer Coalescing (`TTL-*`)

### 5.1 Bounded Plain-Text Title Extraction (`TTL-01`)

- Triggered on complete `OSC 0` or `OSC 2` events (`code` in `{0, 2}`).
- Sanitization: decode UTF-8 strictly (replacing maximal ill-formed subparts with `U+FFFD`); strip all C0 (`0x00..=0x1F`), `DEL` (`0x7F`), UTF-8 C1 (`U+0080..=U+009F`), and bidi override scalars (`U+202A..=U+202E`, `U+2066..=U+2069`, `U+200E`, `U+200F`, `U+061C`).
- Truncation: keep the longest prefix of valid UTF-8 scalars whose total byte length is `<= limits.max_title_bytes`. Set `truncated = true` iff any surviving scalar was dropped to satisfy `max_title_bytes`.

### 5.2 Per-Viewer Coalescer (`TTL-02`)

- `register_viewer(viewer_id: String, min_interval_ms: u64)`:
  - Validates `min_interval_ms <= MAX_SAFE_CAPACITY` (`invalid_clock`), non-empty `viewer_id`, not already registered (`duplicate_viewer`), and active viewers `< limits.max_viewers` (`viewer_limit_exceeded`).
- `unregister_viewer(viewer_id: &str)`: removes viewer state (no-op or `unknown_viewer` error -> returns `unknown_viewer` if absent).
- **Backward clock refusal:** Each viewer tracks `last_clock_ms: Option<u64>`. Any `on_title(viewer_id, title, now_ms)` or `tick(viewer_id, now_ms)` with `now_ms < last_clock_ms` returns `backward_clock` atomically without mutating any viewer state.
- **Delivery and coalescing:**
  - Let `due = last_sent_ms.is_none() || (now_ms - last_sent_ms >= min_interval_ms)` (inclusive due time!).
  - On `on_title(viewer_id, title, now_ms)`:
    - Advance `last_clock_ms = Some(now_ms)`.
    - If `last_delivered.as_ref() == Some(&title)`: clear `pending = None`, emit `delivered = None` (deduplicate consecutive identical titles).
    - Else if `due`: emit `delivered = Some(title)`, set `last_delivered = Some(title)`, `last_sent_ms = Some(now_ms)`, `pending = None`.
    - Else: store `pending = Some(title)`, emit `delivered = None`.
  - On `tick(viewer_id, now_ms)`:
    - Advance `last_clock_ms = Some(now_ms)`.
    - If `pending` is `Some(t)` and `due`:
      - If `last_delivered.as_ref() == Some(&t)`: clear `pending = None`, emit `delivered = None`.
      - Else: emit `delivered = Some(t)`, set `last_delivered = Some(t)`, `last_sent_ms = Some(now_ms)`, `pending = None`.
    - Else: emit `delivered = None`.
  - Both return `{ delivered: Option<TitleUpdate>, next_due_ms: Option<u64> }` where `next_due_ms` is computed per `DLIM-02` only when `pending.is_some()`.

---

## 6. Inbound Bracketed-Paste Splitter (`INB-*`)

### 6.1 Independent Offset Domain (`INB-01`)

- `InboundSplitter` tracks its own `u64` byte offset starting at `initial_offset` (default `0`), completely independent of outbound PTY stream offsets.
- Obeys `CNT-04` (`offset_overflow` is call-atomic and excluded from chunk-partition invariance) and `DEC-14`/`DEC-15` (empty `feed(&[])` is a no-op; `finish()` is idempotent; `feed()` after `finish()` returns `stream_finished`).

### 6.2 Marker Recognition, Prefix Buffering, Nesting, Cap, and EOF (`INB-02`)

- Recognizes exact 6-byte markers:
  - Start marker: `ESC [ 200 ~` (`1b 5b 32 30 30 7e`)
  - End marker: `ESC [ 201 ~` (`1b 5b 32 30 31 7e`)
- **Outside an active paste (`Keystroke` state):**
  - Retains at most a 5-byte prefix matching a strict prefix of either marker (`\x1b`, `\x1b[`, `\x1b[2`, `\x1b[20`, `\x1b[200`, `\x1b[201`) across chunk boundaries.
  - Non-marker bytes (and mismatched buffered prefixes) emit `InboundEvent::Keystrokes { range, bytes }` (adjacent contiguous keystroke spans may coalesce within one `feed()`).
  - Complete `ESC [ 200 ~` enters `InPaste` with `frame_start = marker_start`.
  - Complete `ESC [ 201 ~` outside a paste emits `InboundEvent::UnmatchedPasteEnd { range: [marker_start, marker_end) }` and stays in `Keystroke` state.
- **Inside an active paste (`InPaste` / `InPasteDiscard` state):**
  - Buffers at most a 5-byte marker prefix across chunk boundaries.
  - Complete `ESC [ 200 ~` inside `InPaste`: sets `had_nested_start = true` and appends those 6 bytes to payload (subject to `max_inbound_paste_bytes`; if appending exceeds the cap, transitions to `InPasteDiscard`).
  - Complete `ESC [ 201 ~`:
    - From `InPaste`: emits `InboundEvent::BracketedPaste { range: [frame_start, marker_end), payload, had_nested_start }` and returns to `Keystroke` state.
    - From `InPasteDiscard`: emits `InboundEvent::PasteOverflow { range: [frame_start, marker_end) }` and returns to `Keystroke` state (subsequent bytes immediately parse as ordinary keystrokes).
  - Payload bytes exceeding `limits.max_inbound_paste_bytes`: clear retained payload buffer immediately and enter `InPasteDiscard` (`O(1)` memory until `ESC [ 201 ~` or `finish()`).
- **EOF (`finish()`):**
  - In `Keystroke` state: if a 1–5 byte incomplete marker prefix is buffered, flush it as `InboundEvent::Keystrokes { range, bytes }`.
  - In `InPaste` or `InPasteDiscard`: emit `InboundEvent::IncompletePaste { range: [frame_start, eof), overflowed }` (no `BracketedPaste` event is emitted) and reset to `Keystroke` state.
