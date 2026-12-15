<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Detached Sessions and Reconnect Replay

When a terminal session stays alive while viewers detach and reattach, replaying
raw PTY bytes blindly can leak stale terminal queries, trigger clipboard writes,
paint alternate-screen frames onto the main screen, or leave keyboard and mouse
modes out of sync.

`termprims` provides bounded, deterministic primitives for detached-session
hosts without requiring a full screen-buffer emulator inside the library.

---

## 1. Bounded Ring, Checkpoints, and Generations

`SessionRing` stores at most `ring_capacity_bytes` of recent outbound PTY bytes
alongside:

- **Ingest-time ground-state checkpoints** (bounded by `max_checkpoints`), recording exact mode state, keyboard state, and dimensions at proven ground boundaries.
- **Positioned resize history** (bounded by `max_resizes`), entered explicitly via `resize(cols, rows)`.
- **Monotonic generation ID**, allowing callers to distinguish a restarted session from a prior one.
- **Explicit gap marking** (`mark_gap()`), which transitions tracked modes and keyboard state to `unknown` at the current offset when upstream PTY bytes were lost.

All offsets and cursors are monotonic `u64` (Rust) / `bigint` (TypeScript)
positions from the session origin; offset overflow is refused atomically without
mutating state.

---

## 2. Snapshots, Continuity, and Repaint Signals

Calling `snapshot(generation, requested_cursor, viewer_dims, policy)` does not
reconstruct a terminal screen. Instead, it plans safe historical replay from a
proven ground boundary up to the high-water mark (`hwm`, excluding any pending
incomplete sequence at the tail):

- **`continuity`:**
  - `complete`: full history from `requested_cursor` is retained and replayable.
  - `gap`: earlier bytes were evicted; `lost_interval` reports the missing range and `repaint_reasons` includes `history_gap`.
  - `resync_required`: no proven ground boundary exists (e.g., cursor ahead of `hwm` or ring holds only an incomplete sequence).
  - `stale_generation`: caller's generation does not match the session.
- **`repaint_required` and `repaint_reasons`:**
  - `stale_generation`, `no_proven_boundary`, and `size_mismatch` clear `replay_bytes` and `reconciliation_bytes` and require the host to trigger a full application repaint (e.g., `SIGWINCH`).
  - `history_gap`, `alternate_screen`, and `unsupported_state_change` retain filtered `replay_bytes` while still signaling `repaint_required = true`.
- **`replay_bytes` vs. `reconciliation_bytes`:**
  - `replay_bytes` contains only admitted display-family units (text, `\t`/`\n`/`\r`/`BS`, clean SGR, cursor movement, erase/edit, character-set selection) with queries, clipboard writes, titles, bells, mode changes, and transient alternate-screen frames suppressed and accounted for in `discarded_ranges` and `reason_counts`.
  - `reconciliation_bytes` is a canonical, fixed-order sequence that brings the attaching viewer from `modes_at_start` / `keyboard_at_start` to `modes_at_end` / `keyboard_at_end` — including forcing `sync_output` (`CSI ? 2026 l`) off so a viewer never stalls in synchronized output.

---

## 3. Live Handoff Across the Attachment Boundary

If a multi-byte UTF-8 scalar or control sequence started before `attach_offset`
and finishes in a post-attach `feed`, `snapshot` leaves `pending_suffix_start`
set and stops `next_cursor` at `hwm`. When that straddling unit completes,
`filter_live_handoff` / `filterLiveHandoff` classifies it using the same replay
and reconciliation rules (or requests a repaint with `no_proven_boundary` if the
original span bytes are unavailable). Units starting at or after `attach_offset`
pass through untouched.

---

## 4. Keyboard State, Titles, and Inbound Paste Splitting

- **Keyboard protocol tracking (`KeyboardTracker`):** Tracks independent main-screen and alternate-screen Kitty keyboard flag stacks (up to `max_keyboard_stack_depth`, ceiling 64, with overflow/underflow semantics) plus xterm `modifyOtherKeys` (`0..=2`), handling `RIS`, `DECSTR`, and `mark_gap()`.
- **Bounded title extraction and coalescing (`extract_title`, `TitleCoalescer`):** Extracts UTF-8 plain text from `OSC 0` / `OSC 2` (stripping C0/DEL/C1/bidi and stopping at the first scalar exceeding `max_title_bytes`) and rate-limits / deduplicates deliveries per viewer using caller-supplied monotonic millisecond clocks.
- **Inbound bracketed-paste splitting (`InboundSplitter`):** Splits native attach client input into `keystrokes`, `bracketed_paste` (reporting `had_nested_start`), `paste_overflow`, `unmatched_paste_end`, and `incomplete_paste` across arbitrary chunk boundaries. Hosts must handle overflowed or incomplete pastes explicitly rather than forwarding truncated input.

For normative rules, see the [Detached-Session Contract Specification](spec/slice-2.md).
