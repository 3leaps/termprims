<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# `termprims` Slice 1 Contract Specification

**Contract revision:** `v1-draft-07`
**Default profile:** `unix-pty-xterm-v1`
**Status:** Draft for architecture and security review (Step 0)

This specification defines the normative behavior for Slice 1 of `termprims`:

1. Byte, offset, and limit model (`CNT-*`, `LIM-*`)
2. Incremental UTF-8-aware terminal stream decoder (`DEC-*`) and transition table (`decoder-transitions.json`)
3. Mode observation (`MOD-*`)
4. Typed query classification and historical query suppression (`QRY-*`)
5. Paste assessment and write-plan preparation (`PST-*`)
6. Whole-buffer sanitization and plain-text projection (`PRJ-*`)

All operating language trees (Rust, browser-safe TypeScript ESM, and later Go and Python) must satisfy every normative clause identically against the shared conformance suite.

---

## 1. Byte Model, Counters, and Limits

### 1.1 Authoritative Bytes (`CNT-01`)

- All core operations operate on raw byte sequences (`&[u8]` in Rust, `Uint8Array` in TypeScript, `[]byte` in Go, `bytes` in Python).
- Optional text convenience wrappers must encode strictly to UTF-8 and must reject unpaired UTF-16 surrogates before invoking byte-level operations.
- Source byte ranges are zero-based and half-open: `[start, end)` with `0 <= start <= end`.
- Suppression, filtering, or replacement never renumbers subsequent source byte offsets.

### 1.2 Offset Counter Bounds, Origin, and Exhaustion (`CNT-02`..`CNT-05`)

- **`CNT-02` (Maximum stream offset):** The stream byte offset counter is an exact unsigned integer with contract maximum `MAX_OFFSET = 18446744073709551615` (`2^64 - 1`).
  - Implementations must use exact integer arithmetic (`u64` in Rust/Go, `BigInt` in TypeScript, `int` in Python).
  - In JSON representations, wide unsigned offsets are encoded as canonical decimal strings matching `^(0|[1-9][0-9]*)$` with magnitude `<= MAX_OFFSET`.
- **`CNT-03` (Capacity and clock bounds):** Capacity limits and monotonic clock values are exact unsigned integers in `0 ..= 9007199254740991` (`2^53 - 1`, IEEE 754 safe integer bound).
- **`CNT-04` (Atomic overflow refusal and partition exclusion):** Before consuming any byte in `feed(chunk)`, the decoder checks `chunk.len() <= MAX_OFFSET - current_offset`.
  - If the check fails, `feed` consumes **0 bytes**, mutates **no** internal decoder or mode state, leaves `current_offset` unchanged, and returns an `offset_overflow` error carrying `{ current_offset, attempted_bytes, max_offset }`.
  - After an `offset_overflow` error, the decoder remains in a valid observable state at `current_offset`. The caller may inspect state, call `finish()`, feed a smaller chunk that fits within `MAX_OFFSET - current_offset`, or start a new stream generation.
  - Because `offset_overflow` is call-atomic, any logical `feed` call that fails with `offset_overflow` is excluded from chunk-partition invariance (splitting a too-long feed into smaller physical calls can legally allow an earlier prefix to fit and advance state).
- **`CNT-05` (Explicit stream origin):** Stream decoder and observer constructors accept an explicit `initial_offset` (default `0`, exact unsigned integer). Values outside `0 ..= MAX_OFFSET` are rejected immediately with `invalid_origin` before processing any input.

### 1.3 Explicit Resource Limits (`LIM-01`..`LIM-03`)

- **`LIM-01` (Explicit limits):** Every public entry point accepts an explicit `Limits` struct/object. No operation may allocate memory proportional to a declared control sequence length.
- **`LIM-02` (Default and ceiling values):**

| Limit field | Default | Hard ceiling | Meaning |
| --- | ---: | ---: | --- |
| `max_csi_params` | 16 | 64 | Maximum numeric parameters in one CSI or DCS sequence |
| `max_csi_subparams` | 16 | 64 | Maximum colon-separated subparameters per CSI parameter |
| `max_intermediates` | 4 | 16 | Maximum intermediate bytes (`0x20..=0x2F`) per ESC/CSI/DCS |
| `max_control_string_bytes` | 4096 | 65536 | Maximum retained payload bytes for OSC, DCS, SOS, PM, or APC |
| `max_paste_bytes` | 1048576 | 16777216 | Maximum byte length accepted by `assess_paste` / `prepare_paste` |
| `max_buffer_bytes` | 16777216 | 67108864 | Maximum byte length accepted by whole-buffer `sanitize_buffer` / `project_plain_text` |

- **`LIM-03` (Invalid limits):** A `Limits` value with any field equal to `0` or exceeding its hard ceiling is rejected immediately with an `invalid_limits` error before processing any input bytes.

---

## 2. Incremental Decoder (`DEC-*`)

The machine-readable state transition table in [`decoder-transitions.json`](decoder-transitions.json) is normative alongside this section.

- **Transition match rule (`first_match_wins`):** Within each state's transition array in `decoder-transitions.json`, rows are evaluated strictly in listed order and the **first row whose byte class AND `when` guard both match wins**.
  - `any_other` matches the complement of all earlier rows in that state across `0x00..=0xFF`.
  - Named-class complements (`c1_raw_other`, `esc_final_other`) match **only their named base class (`c1_raw` = `0x80..=0x9F`, `esc_final` = `0x30..=0x7E`) MINUS earlier matched rows** in that state — they never consume bytes outside their base class (so `0xA0..=0xBF` / `0xF5..=0xFF` in `ground` under `raw_8bit_c1`, and `0x80..=0xFF` in `escape`, always fall through to their dedicated rows).
  - For `osc_string`, `dcs_passthrough`, and `sos_pm_apc_string`, `any_other_within_limit` and `any_other_exceeds_limit` share the complement of earlier rows and are partitioned by their `when` guard: `payload_len < max_control_string_bytes` vs `payload_len >= max_control_string_bytes` (`DEC-10`).
  - **Overflow guard partitions (`DEC-12`):** The two-row pairs on `intermediate` and `param_digit_sep` share their byte class and are partitioned strictly by mutually exclusive boolean predicates:
    - `intermediates_within_limit`: `intermediates_len < max_intermediates` (retaining the incoming intermediate byte will not exceed `max_intermediates`).
    - `intermediates_exceed_limit`: `intermediates_len >= max_intermediates` (exact negation of `intermediates_within_limit`).
    - `param_within_limits`: let `next_slot_count` be the slot count after applying the incoming `param_digit_sep` byte (`if byte == ';' { if params_len == 0 { 2 } else { params_len + 1 } } else if params_len == 0 { 1 } else { params_len }`), and let `next_subparam_count` be the subparameter count of the active slot after applying the byte (`if byte == ':' { current_subparams_len + 1 } else if byte == ';' { 0 } else { current_subparams_len }`). `param_within_limits` holds iff `next_slot_count <= max_csi_params && next_subparam_count <= max_csi_subparams`.
    - `param_exceeds_limits`: `next_slot_count > max_csi_params || next_subparam_count > max_csi_subparams` (exact negation of `param_within_limits`). For `max_csi_params = 1`, the `;` in `CSI 1;2m` or entry-state `CSI ;m` yields `next_slot_count = 2 > 1` and takes `param_exceeds_limits`. For `max_csi_subparams = 1`, the second `:` in `CSI 4:1:2m` yields `next_subparam_count = 2 > 1` and takes `param_exceeds_limits`.

### 2.1 Profile and C1 Mode (`DEC-01`..`DEC-02`)

- **`DEC-01` (Profile `unix-pty-xterm-v1`):** The default profile targets UTF-8 Unix PTY streams from xterm-family programs. Its default `c1_mode` is `utf8_only`.
- **`DEC-02` (C1 interpretation):**
  - When `c1_mode = "utf8_only"`:
    - Raw bytes `0x80..=0x9F` encountered in `ground` are ill-formed UTF-8 bytes and emit `diagnostic { code: "invalid_utf8", range: [pos, pos + 1) }`. They do **not** initiate C1 control sequences.
    - Valid UTF-8-encoded C1 scalars `U+0080..=U+009F` (`\xC2\x80`..`\xC2\x9F`) decode in `utf8_pending` and emit `c1_scalar { range: [start, end), codepoint }`, returning to `ground`. They do **not** initiate CSI/OSC/DCS in `utf8_only` stream decoding.
  - When `c1_mode = "raw_8bit_c1"`:
    - Only in `ground` (never inside `utf8_pending`):
      - `0x9B` enters `csi_entry` (`seq_start = pos`).
      - `0x9D` enters `osc_string` (`seq_start = pos`).
      - `0x90` enters `dcs_entry` (`seq_start = pos`).
      - `0x98`, `0x9E`, `0x9F` enter `sos_pm_apc_string` (`kind = "sos" | "pm" | "apc"`, `seq_start = pos`).
      - Other `0x80..=0x9F` bytes (including stray `0x9C` ST) emit `c1_raw { range: [pos, pos + 1), byte }` and stay in `ground`.
    - Inside `osc_string`, `osc_discard`, `dcs_passthrough`, `dcs_discard`, `dcs_ignore`, `sos_pm_apc_string`, or `sos_pm_apc_discard`: `0x9C` (`ST`) terminates the control string cleanly with `terminator = "c1_st"` and returns to `ground`.

### 2.2 UTF-8 Decoding and Error Recovery (`DEC-03`..`DEC-05`)

- **`DEC-03` (Valid UTF-8 scalar grammar):** In `ground`, ASCII printable bytes `0x20..=0x7E` emit `text`. Lead bytes `0xC2..=0xF4` enter `utf8_pending` and accumulate continuation bytes `0x80..=0xBF` strictly per Unicode Standard §3.9:
  - 2-byte: `0xC2..=0xDF`, `0x80..=0xBF`
  - 3-byte: `0xE0` + `0xA0..=0xBF` + `0x80..=0xBF`; `0xE1..=0xEC` + `0x80..=0xBF` + `0x80..=0xBF`; `0xED` + `0x80..=0x9F` + `0x80..=0xBF` (surrogates rejected); `0xEE..=0xEF` + `0x80..=0xBF` + `0x80..=0xBF`
  - 4-byte: `0xF0` + `0x90..=0xBF` + 2×`0x80..=0xBF`; `0xF1..=0xF3` + 3×`0x80..=0xBF`; `0xF4` + `0x80..=0x8F` + 2×`0x80..=0xBF`
- **`DEC-04` (Continuation-byte protection):** A continuation byte `0x80..=0xBF` consumed inside a valid multibyte scalar in `utf8_pending` never independently triggers a C1 control transition, even when `c1_mode = "raw_8bit_c1"`.
- **`DEC-05` (Maximal subpart consumption and reprocessing):**
  - If a byte `b` in `utf8_pending` is not a valid next continuation byte for the buffered prefix, the decoder emits `diagnostic { code: "invalid_utf8", range: [pending_start, pos) }` covering the maximal ill-formed prefix, clears `utf8_pending`, returns to `ground`, and **immediately reprocesses byte `b` in `ground`**.
  - In `ground`, an invalid UTF-8 lead byte (`0xC0`, `0xC1`, `0xF5..=0xFF`, or `0xA0..=0xBF`, or `0x80..=0x9F` under `utf8_only`) emits `diagnostic { code: "invalid_utf8", range: [pos, pos + 1) }` and stays in `ground`.

### 2.3 Control Sequence States, Cancellation, and Split Terminators (`DEC-06`..`DEC-09`)

- **`DEC-06` (C0 controls and DEL):**
  - In `ground`: `0x00..=0x17`, `0x19`, `0x1C..=0x1F`, `0x7F`, `0x18`, `0x1A` emit `c0 { range: [pos, pos + 1), byte }`. `0x1B` (`ESC`) enters `escape` (`seq_start = pos`).
  - Inside `escape`, `escape_intermediate`, `csi_entry`, `csi_param`, `csi_intermediate`, `csi_ignore`, `dcs_entry`, `dcs_param`, `dcs_intermediate`: C0 bytes `0x00..=0x17`, `0x19`, `0x1C..=0x1F` execute immediately as `c0 { range: [pos, pos + 1), byte }` without leaving the active control state (and set `had_embedded_c0_or_del = true` on the active control sequence); `0x7F` (`DEL`) is ignored (and sets `had_embedded_c0_or_del = true`).
- **`DEC-07` (Cancellation via `CAN` / `SUB`):**
  - `0x18` (`CAN`) or `0x1A` (`SUB`) in any non-ground control state (`escape*`, `csi_*`, `osc_*`, `dcs_*`, `sos_pm_apc_*`) cancels the active sequence, emits a single `diagnostic { code: "cancelled_control", range: [seq_start, pos + 1) }`, clears sequence state, and returns to `ground`.
  - In `utf8_pending`, `CAN`/`SUB` triggers `DEC-05` (`invalid_utf8` for `[pending_start, pos)`) then emits `c0` for `[pos, pos + 1)`.
- **`DEC-08` (`ESC` restart outside string states):**
  - `0x1B` (`ESC`) inside `escape`, `escape_intermediate`, `csi_entry`, `csi_param`, `csi_intermediate`, `csi_ignore`, `dcs_entry`, `dcs_param`, or `dcs_intermediate` aborts the unfinished sequence by emitting any pending ignore cause (`param_overflow` or `malformed_control`) followed by `diagnostic { code: "incomplete_control", range: [seq_start, pos) }`, clears sequence state, and enters `escape` with `seq_start = pos`.
- **`DEC-09` (String terminators and split `ST`):**
  - `osc_string` and `osc_discard` terminate cleanly on `0x07` (`BEL`, `terminator = "bel"`) or `ESC \` (`0x1B 0x5C`, `terminator = "st"`), or `0x9C` under `raw_8bit_c1` (`terminator = "c1_st"`).
  - `dcs_passthrough`, `dcs_discard`, `dcs_ignore`, `sos_pm_apc_string`, and `sos_pm_apc_discard` terminate cleanly on `ESC \` (`terminator = "st"`), or `0x9C` under `raw_8bit_c1` (`terminator = "c1_st"`). `BEL` is payload (not a terminator) in DCS/SOS/PM/APC.
  - When `0x1B` (`ESC`) is seen in any string, discard, or `dcs_ignore` state, the decoder records `esc_pos = pos` and enters the corresponding `*_esc` state:
    - Next byte `0x5C` (`\`): terminates cleanly with `range = [seq_start, pos + 1)` and `terminator = "st"`, returning to `ground`. Behavior is identical whether `0x1B` and `0x5C` arrive in one `feed` call or across separate `feed` calls.
    - Next byte `0x18` (`CAN`) or `0x1A` (`SUB`): cancels the string (`diagnostic { code: "cancelled_control", range: [seq_start, pos + 1) }`), returning to `ground`.
    - Next byte `0x1B` (`ESC`): emits any pending discard/ignore cause (`control_overflow` / `param_overflow` / `malformed_control`) for `[seq_start, esc_pos)`, emits `diagnostic { code: "incomplete_control", range: [seq_start, esc_pos) }`, emits `diagnostic { code: "incomplete_control", range: [esc_pos, pos) }`, and enters `escape` with `seq_start = pos`.
    - Any other byte `b`: emits any pending discard/ignore cause for `[seq_start, esc_pos)`, emits `diagnostic { code: "incomplete_control", range: [seq_start, esc_pos) }`, sets `seq_start = esc_pos`, enters `escape`, and immediately processes `b` in `escape`.

### 2.4 Bounded Discard, Parameter Overflow, and Malformed Ignore (`DEC-10`..`DEC-12`)

- **`DEC-10` (Control string payload limit):** When appending a payload byte to `osc_string`, `dcs_passthrough`, or `sos_pm_apc_string` would exceed `limits.max_control_string_bytes`, the decoder clears the retained payload buffer and transitions to the corresponding discard state (`osc_discard`, `dcs_discard`, or `sos_pm_apc_discard`).
  - A limit breach never establishes a `ground` boundary. Bytes continue to be consumed in `O(1)` work and `O(1)` memory until a recognized terminator, `CAN`/`SUB`, `ESC` restart, or `finish()`.
- **`DEC-11` (Discard termination):**
  - When `osc_discard`, `dcs_discard`, or `sos_pm_apc_discard` reaches a clean terminator (`ST`, `c1_st`, or `BEL` for OSC), it emits `diagnostic { code: "control_overflow", range: [seq_start, pos + 1) }` and returns to `ground`. No `osc`/`dcs`/`control_string` event is emitted for an overflowed sequence.
  - When a discard state is terminated by `finish()`, it emits `diagnostic { code: "control_overflow", range: [seq_start, offset) }` followed by `diagnostic { code: "incomplete_control", range: [seq_start, offset) }` and returns to `ground`.
- **`DEC-12` (Parameter overflow vs malformed ignore):**
  - Numeric CSI/DCS parameter accumulation saturates at `65535` (`u16::MAX`).
  - `csi_ignore` and `dcs_ignore` track their exact entry cause:
    - `ignore_cause = "param_overflow"` when `limits.max_csi_params`, `limits.max_csi_subparams`, or `limits.max_intermediates` is exceeded (including intermediate overflow in `escape_intermediate`).
    - `ignore_cause = "malformed_control"` when an illegal byte order occurs (e.g., private marker after parameter digit, or parameter byte after intermediate byte).
  - On clean termination (final byte for `csi_ignore` / `escape_intermediate`; `ST` / `c1_st` for `dcs_ignore`), the decoder emits `diagnostic { code: ignore_cause, range: [seq_start, pos + 1) }` (`param_overflow` or `malformed_control`) and returns to `ground`.
  - On `finish()` while in `csi_ignore`, `dcs_ignore`, or overflowed `escape_intermediate`, the decoder emits `diagnostic { code: ignore_cause, range: [seq_start, offset) }` followed by `diagnostic { code: "incomplete_control", range: [seq_start, offset) }` and returns to `ground`.

### 2.5 Reporting Position, Empty Feeds, EOF, and Canonical Events (`DEC-13`..`DEC-17`)

- **`DEC-13` (Reporting position and lookahead diagnostics):**
  - Every event is returned by the `feed()` call that receives its terminating byte (or by `finish()` for incomplete trailing sequences). Its `range` is always `[seq_start, seq_end)` in the original stream byte domain, even when `seq_start` occurred in an earlier `feed()` call.
  - A diagnostic whose span ends before the lookahead byte that detects it (such as `invalid_utf8` emitted when a non-continuation byte arrives in `utf8_pending`, or `incomplete_control` emitted when `ESC` or `0x80..=0xFF` aborts a control sequence) is reported by the `feed()` call that receives that lookahead byte, with `range = [start, lookahead_pos)`.
- **`DEC-14` (Empty feed):** `feed(&[])` is a no-op that returns zero events, changes no state, and does not imply EOF.
- **`DEC-15` (EOF and repeated `finish()`):**
  - Calling `finish()` when in `ground` emits zero events and marks the stream `finished = true`.
  - Calling `finish()` when in `utf8_pending` emits `diagnostic { code: "incomplete_utf8", range: [pending_start, offset) }`, clears pending bytes, returns to `ground`, and marks `finished = true`.
  - Calling `finish()` when in any active control state emits any pending ignore/discard cause per `DEC-11`/`DEC-12` followed by `diagnostic { code: "incomplete_control", range: [seq_start, offset) }`, resets to `ground`, and marks `finished = true`.
  - Calling `finish()` repeatedly after `finished == true` is idempotent: it emits zero events and leaves offset and state unchanged.
  - Calling `feed(...)` after `finished == true` returns a `stream_finished` error without mutating state.
- **`DEC-16` (Canonical event types and fields):**

| Event `type` | Required fields |
| --- | --- |
| `text` | `range`, `bytes_hex` |
| `c0` | `range`, `byte` (integer `0..=31` or `127`) |
| `c1_scalar` | `range`, `codepoint` (integer `128..=159`) |
| `c1_raw` | `range`, `byte` (integer `128..=159`) |
| `esc` | `range`, `intermediates_hex`, `final_byte`, `had_embedded_c0_or_del` |
| `csi` | `range`, `private_marker` (nullable byte), `params` (array of `{ value: nullable u16, subparams: Array<nullable u16> }`), `intermediates_hex`, `final_byte`, `had_embedded_c0_or_del` |
| `osc` | `range`, `code` (nullable u16), `payload_hex`, `terminator` (`"bel"` \| `"st"` \| `"c1_st"`) |
| `dcs` | `range`, `private_marker` (nullable byte), `params` (same slot representation as `csi`), `intermediates_hex`, `final_byte`, `payload_hex`, `terminator` (`"st"` \| `"c1_st"`) |
| `control_string` | `range`, `kind` (`"sos"` \| `"pm"` \| `"apc"`), `payload_hex`, `terminator` (`"st"` \| `"c1_st"`) |
| `query` | `range`, `kind`, `params` (object) |
| `mode_change` | `range`, `mode`, `previous` (tri-state), `value` (tri-state), `source` (`"dec_private"` \| `"reset"`) |
| `diagnostic` | `range`, `code` (`"invalid_utf8"` \| `"incomplete_utf8"` \| `"incomplete_control"` \| `"cancelled_control"` \| `"control_overflow"` \| `"param_overflow"` \| `"malformed_control"`) |

- **`DEC-17` (CSI/DCS parameter slots and OSC body/code rules):**
  - **CSI/DCS `params`:** If no parameter bytes (`0x30..=0x3B`) appear, `params = []`. Otherwise, `;` separates parameter slots and `:` separates subparameters within the current slot; any omitted digit run (leading, interior, or trailing `;` / `:`) is represented explicitly as `null` (e.g., `CSI ; 1 m` -> `[{ value: null, subparams: [] }, { value: 1, subparams: [] }]`; `CSI 1 ; m` -> `[{ value: 1, subparams: [] }, { value: null, subparams: [] }]`; `CSI 38:2::255 m` -> `[{ value: 38, subparams: [2, null, 255] }]`; `CSI 4: m` -> `[{ value: 4, subparams: [null] }]`).
  - **OSC byte limit (`max_control_string_bytes`):** Counts **all raw bytes between the OSC introducer (`ESC ]` or `0x9D`) and the terminator (`BEL`, `ESC \`, or `0x9C`)**, including the code digits and the `;` separator, so an unbounded digit prefix triggers `control_overflow` in `O(1)` memory.
  - **OSC `code` and `payload_hex`:** Let `body` be the raw bytes between introducer and terminator, and let `head` be the bytes before the first `;` (`0x3B`) (or all of `body` if no `;` is present). `code` is parsed as an exact unsigned integer iff `head` is non-empty, consists solely of ASCII digits `0x30..=0x39`, and its value is `<= 65535`.
    - When `code` is valid (`Some(u16)`): `payload_hex` encodes the raw bytes strictly **after** the first `;` (or `""` if no `;` is present).
    - When `head` is empty, contains any non-digit byte, or exceeds `65535`: `code = null` (no saturation) and `payload_hex` encodes the entire raw `body` verbatim.

---

## 3. Mode Observation (`MOD-*`)

### 3.1 Mode Set and Representation (`MOD-01`..`MOD-02`)

- **`MOD-01` (Tracked modes in Slice 1, in canonical table order):**

| Mode ID | DEC Private Parameter(s) | `FreshTerminal` default |
| --- | --- | --- |
| `bracketed_paste` | `?2004` | `known(false)` |
| `alternate_screen` | `?1049`, `?1047`, `?47` | `known(false)` |
| `cursor_visible` | `?25` | `known(true)` |
| `focus_reporting` | `?1004` | `known(false)` |
| `sync_output` | `?2026` | `known(false)` |
| `mouse_x10_normal` | `?1000` | `known(false)` |
| `mouse_button_event` | `?1002` | `known(false)` |
| `mouse_any_event` | `?1003` | `known(false)` |
| `mouse_sgr` | `?1006` | `known(false)` |

- **`MOD-02` (Value and provenance):** Each mode observation holds:
  - `value`: tagged tri-state — `{ "status": "known", "enabled": true|false }` or `{ "status": "unknown" }`.
  - `source_offset`: nullable decimal offset string (`None` at initialization; `Some(seq_start)` when set by a sequence, reset, or gap).
  - Under `InitialKnowledge::FreshTerminal`, modes start with the defaults in `MOD-01` and `source_offset = None`.
  - Under `InitialKnowledge::LateAttach`, all modes start as `unknown` with `source_offset = None`.

### 3.2 Updates, Ordering, Mutual Exclusion, Gaps, and Resets (`MOD-03`..`MOD-06`)

- **`MOD-03` (DECSET / DECRST eligibility, event ordering, and repeated settings):**
  - `CSI ? P1 ; P2 ; ... h` (`DECSET`) and `CSI ? P1 ; P2 ; ... l` (`DECRST`) emit the `csi` event **first**.
  - A `CSI ? ... h/l` sequence is eligible to update modes **only** when `intermediates_hex == ""` AND `had_embedded_c0_or_del == false`. If `had_embedded_c0_or_del == true`, no mode updates are applied.
  - Within an eligible sequence, parameter slots are evaluated independently left-to-right. A slot is eligible **only** when `value` is non-null AND `subparams == []`; slots with `value == null` or non-empty `subparams` (e.g., `CSI ? 2004:1 h`) are ignored without preventing clean sibling slots in the same sequence from applying.
  - For each eligible recognized parameter, the observer updates the mode's `value` to `known(true)` (`h`) or `known(false)` (`l`), sets `source_offset = Some(seq_start)`, and emits `mode_change { range: [seq_start, seq_end), mode, previous, value, source: "dec_private" }`.
  - Setting a mode to the value it already holds still updates `source_offset` to `seq_start` and still emits `mode_change` with `previous == value`.
- **`MOD-04` (Mouse tracking mutual exclusion):** When a parameter enables one of `mouse_x10_normal` (`?1000`), `mouse_button_event` (`?1002`), or `mouse_any_event` (`?1003`), the observer emits that parameter's `mode_change` first, immediately followed by `mode_change` events (in canonical `MOD-01` table order) disabling each of the other two whose current state is not already `known(false)`, with `source: "dec_private"` and `range: [seq_start, seq_end)`.
- **`MOD-05` (Ingestion gap):** `mark_gap()` (at the current stream offset) resets the decoder to `ground` (discarding any unfinished prefix without emitting an `incomplete_*` diagnostic) and sets every tracked mode to `unknown` with `source_offset = Some(current_offset)`.
- **`MOD-06` (Resets):**
  - `RIS` (`ESC c`, empty intermediates, `had_embedded_c0_or_del == false`): emits the `esc` event **first**, then sets all modes in `MOD-01` to their `FreshTerminal` defaults with `source_offset = Some(seq_start)`, emitting `mode_change` events in canonical `MOD-01` table order with `source: "reset"` for every mode whose `value` changed (including `unknown -> known`).
  - `DECSTR` (`CSI ! p`, no private marker, `params == []`, intermediate `!`, `had_embedded_c0_or_del == false`): emits the `csi` event **first**, then resets `cursor_visible = known(true)`, `focus_reporting = known(false)`, `sync_output = known(false)`, `mouse_x10_normal = known(false)`, `mouse_button_event = known(false)`, `mouse_any_event = known(false)`, and `mouse_sgr = known(false)` (leaving `bracketed_paste` and `alternate_screen` unchanged). Emits `mode_change` events in canonical `MOD-01` table order with `source: "reset"` for each reset mode whose `value` changed.

---

## 4. Typed Query Classification and Historical Suppression (`QRY-*`)

### 4.1 Live Query Events (`QRY-01`)

The library classifies terminal queries into typed `query` events so a host can answer or route them. The library **never** synthesizes terminal query replies.

**Exact grammar requirement (`QRY-01`):** A sequence matches a query row **only** when every field matches the row's exact grammar:
- No private marker except where the row explicitly specifies one (`>`, `=`, `?`).
- No intermediate bytes except where the row explicitly specifies one (`$`, `+`).
- Exact parameter slot count (no extra parameter slots), no subparameters (`subparams == []` on every slot), and `had_embedded_c0_or_del == false`.
- Any sequence that carries extra parameters, subparameters, unexpected private markers/intermediates, or a non-query payload does **not** match a query row (it remains a regular `csi`/`osc`/`dcs` event, or a clipboard write for non-query `OSC 52`).

| Query `kind` | Exact recognized grammar | Structured `params` |
| --- | --- | --- |
| `da1` | `CSI` final `c`, no private marker, no intermediates, `params` is `[]` or `[{ value: null\|0, subparams: [] }]` | `{}` |
| `da2` | `CSI` final `c`, private `>`, no intermediates, `params` is `[]` or `[{ value: null\|0, subparams: [] }]` | `{}` |
| `da3` | `CSI` final `c`, private `=`, no intermediates, `params` is `[]` or `[{ value: null\|0, subparams: [] }]` | `{}` |
| `dsr_status` | `CSI` final `n`, no private marker, no intermediates, exact 1 param `{ value: 5, subparams: [] }` | `{}` |
| `dsr_cpr` | `CSI` final `n`, no private marker, no intermediates, exact 1 param `{ value: 6, subparams: [] }` | `{}` |
| `decxcpr` | `CSI` final `n`, private `?`, no intermediates, exact 1 param `{ value: 6, subparams: [] }` | `{}` |
| `decrqm` | `CSI` final `p`, private `null` or `?`, exact intermediate `$`, exact 1 param `{ value: Some(p), subparams: [] }` | `{ "private": bool, "param": u16 }` |
| `xtversion` | `CSI` final `q`, private `>`, no intermediates, `params` is `[]` or `[{ value: null\|0, subparams: [] }]` | `{}` |
| `kitty_keyboard_query` | `CSI` final `u`, private `?`, no intermediates, `params == []` | `{}` |
| `osc_color_query` | `OSC` `code` in `{10, 11, 12}` with exact 1-byte raw payload `?` (`0x3F`, no `;`); OR `OSC` `code == 4` with raw payload containing **exact one** `;` separating `idx` (non-empty ASCII digits `<= 65535`) and final field exact 1-byte `?` (`0x3F`) | `{ "osc_code": u16, "color_index": nullable u16 }` |
| `osc_clipboard_query` | `OSC` `code == 52` with raw payload containing **exact one** `;` separating `selection` (0 or more non-`;` bytes) and final field exact 1-byte `?` (`0x3F`). Any other `OSC 52` payload is a clipboard write, never a query. | `{ "selection_hex": string }` |
| `xtgettcap` | `DCS` final `q`, no private marker, `params == []`, exact intermediate `+` | `{ "payload_hex": string }` |
| `decrqss` | `DCS` final `q`, no private marker, `params == []`, exact intermediate `$` | `{ "payload_hex": string }` |
| `window_ops_query` | `CSI` final `t`, no private marker, no intermediates, exact 1 param `{ value: op, subparams: [] }` where `op` in `{14, 16, 18, 19, 20, 21}` | `{ "op": u16 }` |

In the stream observer, a recognized query emits its typed `query` event **instead of** the generic `csi`/`osc`/`dcs` token for that span so source ranges do not duplicate.

### 4.2 Historical Visibility and Consumed Position (`QRY-02`..`QRY-03`)

- **`QRY-02` (Suppression and caller-visible result):** Under historical or restricted display policies (observed in Slice 1 via `sanitize_buffer` and `project_plain_text`, and extended in Slice 2 to ring-backed `snapshot` historical replay):
  - Every recognized `query` event emits **0 bytes** to output, records `{ start, end, reason: "suppressed_query" }` in `discarded_ranges`, and increments `reason_counts["suppressed_query"]`.
  - The caller-visible result of `sanitize_buffer` and `project_plain_text` is strictly `{ output_bytes, discarded_ranges, reason_counts, had_incomplete_tail }` and **never** returns any `query` event object (nor any suppressed query payload bytes), so a host cannot answer a historical query from projection output.
- **`QRY-03` (Cursor advancement):** Consumed source position advances to `seq_end` regardless of suppression. Text immediately following a suppressed query retains its original source offsets.

---

## 5. Paste Assessment and Preparation (`PST-*`)

### 5.1 Line Counting (`PST-01`)

- A line break is `\r\n` (CRLF, counted as **one** line break), standalone `\n` (LF), or standalone `\r` (CR).
- For empty input (`len == 0`): `line_count = 0`, `line_break_count = 0`, `has_trailing_newline = false`.
- For non-empty input:
  - `has_trailing_newline` is `true` iff the final byte is `0x0A` (`\n`) or `0x0D` (`\r`).
  - If `line_break_count == 0`: `line_count = 1`.
  - If `line_break_count >= 1` and `has_trailing_newline == true`: `line_count = line_break_count`.
  - If `line_break_count >= 1` and `has_trailing_newline == false`: `line_count = line_break_count + 1`.

### 5.2 Assessment Policy and Reason Priority (`PST-02`..`PST-05`)

- **`PST-02` (Policy fields and defaults):**
  - `unknown_mode_multiline`: `"reject"` (default) | `"confirm"`
  - `allow_unbracketed_multiline`: `true` (default) | `false` (`true` -> `confirm`; `false` -> `reject`)
  - `confirm_multiline_bracketed`: `false` (default) | `true` (`false` -> `allow`; `true` -> `confirm`)
  - `bidi_policy`: `"confirm"` (default) | `"reject"` | `"allow"`
  - `invisible_format_policy`: `"confirm"` (default) | `"reject"` | `"allow"`
- **`PST-03` (Oversize short-circuit):** If `bytes.len() > limits.max_paste_bytes`, `assess_paste` returns immediately without scanning payload:
  - `decision = "reject"`
  - `reasons = ["paste_oversize"]`
  - `affected_ranges = [{ start: 0, end: bytes.len(), reason: "paste_oversize" }]`
  - `line_count = 0`, `line_break_count = 0`, `has_trailing_newline = false`, `proposed_content = null`, `framing = "none"`.
- **`PST-04` (Single-pass UTF-8-aware scan, non-overlapping classification, and canonical reason priority):**
  - Decision aggregation: `reject` > `confirm` > `allow`.
  - `reasons` contains each triggered reason code **at most once**, ordered strictly in the canonical priority order below.
  - `affected_ranges` contains **every** offending span, ordered by `(start, end, reason_priority)`.
  - Scanning walks left-to-right decoding UTF-8 scalars first:
    - A bracketed paste marker **never** starts inside a valid multibyte UTF-8 scalar (a continuation byte `0x9B` inside a valid scalar cannot start a raw `0x9B 200~` marker).
    - `ESC [ 200 ~` / `ESC [ 201 ~` (6 bytes), UTF-8 `\xC2\x9B 200 ~` / `\xC2\x9B 201 ~` (6 bytes), and raw ill-formed `0x9B 200 ~` / `0x9B 201 ~` (5 bytes) are classified solely as `embedded_bracketed_paste_marker` (never double-counted as `forbidden_c0_control`, `forbidden_c1_control`, or `invalid_utf8`).
    - Any other raw byte in `0x80..=0x9F` outside a valid UTF-8 scalar is classified solely as `forbidden_c1_control` (1 byte; never double-counted as `invalid_utf8`).
    - All other maximal ill-formed UTF-8 subparts (`0xA0..=0xC1`, `0xF5..=0xFF`, truncated/overlong/surrogate UTF-8) are classified as `invalid_utf8`.
  - Line-break span attribution:
    - `multiline_unknown_mode`, `multiline_unbracketed`, and `multiline_bracketed` attach to **every** line break span (`\r\n`, `\n`, or `\r`) in the buffer.
    - `trailing_newline_unbracketed` attaches **only to the final** line break span at the end of the buffer.

| Priority | Reason code | Default decision | Trigger |
| ---: | --- | --- | --- |
| 1 | `paste_oversize` | `reject` | `bytes.len() > limits.max_paste_bytes` |
| 2 | `invalid_utf8` | `reject` | Maximal ill-formed UTF-8 byte span (excluding raw `0x80..=0x9F` handled by priorities 3 & 5) |
| 3 | `embedded_bracketed_paste_marker` | `reject` | `ESC [ 200 ~`, `ESC [ 201 ~`, raw `0x9B 200 ~` / `0x9B 201 ~`, or UTF-8 `\xC2\x9B 200 ~` / `\xC2\x9B 201 ~` |
| 4 | `forbidden_c0_control` | `reject` | Any byte in `0x00..=0x08`, `0x0B..=0x0C`, `0x0E..=0x1F`, or `0x7F` (`DEL`) (only `\t` `0x09`, `\n` `0x0A`, and `\r` `0x0D` are permitted) |
| 5 | `forbidden_c1_control` | `reject` | Any raw byte `0x80..=0x9F` (outside valid UTF-8 and priority 3) or UTF-8 scalar `U+0080..=U+009F` (`\xC2\x80`..`\xC2\x9F`, outside priority 3) |
| 6 | `multiline_unknown_mode` | `policy.unknown_mode_multiline` (`reject`) | `observed_mode.bracketed_paste == unknown` and (`line_count > 1` or `has_trailing_newline`) |
| 7 | `multiline_unbracketed` | `confirm` if `allow_unbracketed_multiline` else `reject` | `observed_mode.bracketed_paste == known(false)` and `line_count > 1` |
| 8 | `trailing_newline_unbracketed` | `confirm` if `allow_unbracketed_multiline` else `reject` | `observed_mode.bracketed_paste == known(false)` and `has_trailing_newline` |
| 9 | `bidi_override` | `policy.bidi_policy` (`confirm`) | `U+202A..=U+202E`, `U+2066..=U+2069`, `U+200E`, `U+200F`, `U+061C` |
| 10 | `invisible_format_char` | `policy.invisible_format_policy` (`confirm`) | `U+200B..=U+200D`, `U+2060..=U+2064`, `U+00AD`, or `U+FEFF` at `start > 0` |
| 11 | `multiline_bracketed` | `confirm` if `confirm_multiline_bracketed` else `allow` | `observed_mode.bracketed_paste == known(true)` and (`line_count > 1` or `has_trailing_newline`) |

- **`PST-05` (Proposed content and framing):**
  - When `decision == "reject"`: `proposed_content = null`, `framing = "none"`.
  - When `decision` is `"allow"` or `"confirm"`: `proposed_content` equals the exact input bytes verbatim (never silently concatenating across removed controls).
  - `framing = "bracketed"` iff `decision != "reject"` and `observed_mode.bracketed_paste == known(true)`; otherwise `framing = "unframed"` when `decision != "reject"`. Unknown mode never produces `"bracketed"`.

### 5.3 Write-Plan Preparation and Confirmation Binding (`PST-06`..`PST-08`)

- **`PST-06` (Authoritative reassessment and direct preparation):** `prepare_paste(bytes, policy, observed_mode, confirmation, limits)` always re-runs `assess_paste` using the host's current `observed_mode`. It may be called directly without a prior preview by passing `confirmation = null`:
  - If `assessment.decision == "allow"`, it returns the write plan directly.
  - If `assessment.decision == "confirm"`, it returns `refusal { code: "confirmation_required", assessment, plan: null }`.
  - If `assessment.decision == "reject"`, it returns `refusal { code: "rejected", assessment, plan: null }`.
- **`PST-07` (Admissible confirmation and mode-change invalidation):**
  - `confirmation` (optional) carries only primitive-observable fields: `{ expected_decision, expected_framing, expected_reasons }`. Hosts integrating `prepare_paste` **must** bind user confirmation to the exact original `bytes` alongside writer lease, target generation, policy/mode revision numbers, and write serialization, because two distinct paste payloads can share identical `(decision, framing, reasons)`. No host token or content digest is required inside the primitive itself.
  - If `assessment.decision == "reject"`: return `refusal { code: "rejected", assessment, plan: null }`.
  - If `assessment.decision == "confirm"`:
    - If `confirmation` is absent: return `refusal { code: "confirmation_required", assessment, plan: null }`.
    - If `confirmation.expected_framing != assessment.framing`: return `refusal { code: "mode_changed", assessment, plan: null }`.
    - If `confirmation.expected_decision != "confirm"` or `confirmation.expected_reasons != assessment.reasons`: return `refusal { code: "confirmation_stale", assessment, plan: null }`.
  - If `assessment.decision == "allow"` and `confirmation` is present:
    - If `confirmation.expected_framing != assessment.framing`: return `refusal { code: "mode_changed", assessment, plan: null }`.
    - If `confirmation.expected_decision != "allow"` or `confirmation.expected_reasons != assessment.reasons`: return `refusal { code: "confirmation_stale", assessment, plan: null }`.
- **`PST-08` (Single framing):** When admitted:
  - If `assessment.framing == "bracketed"`: `plan.bytes = "\x1b[200~" || bytes || "\x1b[201~"` (framed exactly once).
  - If `assessment.framing == "unframed"`: `plan.bytes = bytes` verbatim.
  - Returns `{ plan: { bytes, framing }, assessment }`.

---

## 6. Whole-Buffer Sanitization and Plain-Text Projection (`PRJ-*`)

### 6.1 Origin, End, and Buffer Bound (`PRJ-01`..`PRJ-02`)

- **`PRJ-01` (Proven origin and explicit end):** `sanitize_buffer(bytes, policy, limits)` and `project_plain_text(bytes, limits)` start at byte offset `0` in `ground` state with `c1_mode = "utf8_only"` and invoke `finish()` at `bytes.len()`.
- **`PRJ-02` (Buffer limit):** If `bytes.len() > limits.max_buffer_bytes`, refuse atomically with `buffer_oversize`.

### 6.2 Policy, Replacement, Ownership, and Separation (`PRJ-03`..`PRJ-06`)

- **`PRJ-03` (Sanitize policy defaults):**
  - `allow_sgr`: `true` (for `sanitize_buffer`); `false` (fixed for `project_plain_text`).
  - `invalid_utf8_mode`: `"replace"` (emit UTF-8 `U+FFFD` = `\xEF\xBF\xBD`, default) | `"omit"`.
  - `strip_bidi`: `true` (default) | `false`.
- **`PRJ-04` (Admitted output):**
  - Valid UTF-8 text (excluding C1 scalars `U+0080..=U+009F`, and excluding bidi overrides `U+202A..=U+202E`, `U+2066..=U+2069`, `U+200E`, `U+200F`, `U+061C` when `strip_bidi == true`) is emitted verbatim.
  - Explicit whitespace C0 bytes `\t` (`0x09`), `\n` (`0x0A`), and `\r` (`0x0D`) in `ground` are emitted verbatim.
  - When `allow_sgr == true`, valid `CSI <params> m` sequences with no private marker, no intermediates, no parameter overflow, and **`had_embedded_c0_or_del == false`** are emitted verbatim from their original source bytes. An SGR sequence containing any embedded C0 or DEL byte is **not** admitted verbatim and is suppressed as `suppressed_control`.
- **`PRJ-05` (Suppressed spans, non-overlapping ownership, and EOF behavior):**
  - `discarded_ranges: [{ start, end, reason }]` is strictly non-overlapping and sorted in ascending `start` order. Discarded payload bytes are never copied into diagnostics.
  - **Enclosing ownership:** When a control sequence `[seq_start, seq_end)` is suppressed, the enclosing sequence owns all bytes in `[seq_start, seq_end)` as a single `discarded_ranges` entry; any embedded C0/DEL bytes inside that suppressed control sequence are neither emitted as whitespace nor reported as separate nested `discarded_ranges` entries.
  - **Single primary-cause entry on two-diagnostic spans (mid-stream and EOF):** Whenever an overflowed or malformed control sequence `[seq_start, end)` produces two diagnostics on the same span (`control_overflow`, `param_overflow`, or `malformed_control` followed by `incomplete_control` — whether due to a mid-stream `ESC` restart, `0x80..=0xFF` abort, or `finish()` at EOF), projection records **one** `discarded_ranges` entry for `[seq_start, end)` carrying the primary cause (`control_overflow`, `param_overflow`, or `malformed_control`) and increments its `reason_counts` entry by 1. `had_incomplete_tail = true` is set only when terminated by `finish()` (EOF).
  - **Incomplete UTF-8 at EOF:** A trailing incomplete UTF-8 span `[pending_start, eof)` at EOF emits UTF-8 `U+FFFD` (`\xEF\xBF\xBD`) when `invalid_utf8_mode == "replace"` (or 0 bytes when `"omit"`), records `{ start: pending_start, end: eof, reason: "incomplete_utf8" }` in `discarded_ranges`, increments `reason_counts["incomplete_utf8"]`, and sets `had_incomplete_tail = true`.
  - Canonical projection discard reasons:
    - `suppressed_query` (any recognized `QRY-01` query)
    - `suppressed_clipboard` (`OSC 52` non-query clipboard writes)
    - `suppressed_title` (`OSC 0` / `OSC 2`)
    - `suppressed_bell` (`0x07` BEL in `ground`)
    - `suppressed_c0` (other C0 controls and `DEL` in `ground`)
    - `suppressed_c1` (UTF-8 C1 scalars `U+0080..=U+009F`)
    - `suppressed_bidi` (bidi override scalars when `strip_bidi == true`)
    - `suppressed_control` (all other ESC, CSI, OSC, DCS, SOS/PM/APC sequences, including SGR when `allow_sgr == false` or when `had_embedded_c0_or_del == true`)
    - `invalid_utf8` (maximal ill-formed UTF-8 subparts; emitted as `U+FFFD` if `invalid_utf8_mode == "replace"`)
    - `incomplete_utf8` (trailing incomplete UTF-8 at EOF; sets `had_incomplete_tail = true`)
    - `incomplete_control` (incomplete or cancelled control; sets `had_incomplete_tail = true` if at EOF)
    - `control_overflow`, `param_overflow`, `malformed_control` (discarded overlong, overflowed, or malformed controls)
- **`PRJ-06` (No synthetic separation):** Suppressing a control sequence between two emitted text spans never inserts synthetic spaces or line breaks; emitted bytes are concatenated directly.
