<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Paste Safety and Output Projection

`termprims` separates **inbound paste safety** (`assess_paste` / `prepare_paste`)
from **outbound buffer projection** (`sanitize_buffer` / `project_plain_text`).
Neither surface mutates caller-owned input buffers or performs terminal I/O.

---

## 1. Original vs. Proposed Paste Content

Paste handling uses two stages so a UI can preview risk and obtain explicit user
confirmation before any bytes are written to a terminal:

1. **`assess_paste` / `assessPaste`** inspects the original byte slice without
   modifying it and returns:
   - `decision`: `allow`, `confirm`, or `reject` (aggregated as `reject > confirm > allow`).
   - `reasons`: deduplicated reason codes in canonical priority order.
   - `affected_ranges`: every offending span as half-open UTF-8 **byte** offsets `[start, end)` into the original input, sorted by `(start, end, priority)`.
   - `line_count`, `line_break_count`, and `has_trailing_newline` (treating `\r\n`, `\n`, and `\r` as single line breaks).
   - `framing`: `bracketed` (only when `decision != reject` and bracketed paste mode is `known(true)`), `unframed`, or `none` (when rejected).
   - `proposed_content`: a **newly owned, byte-identical copy** of the original bytes when `decision` is `allow` or `confirm`, or `None` / `null` when `reject`.
2. **`prepare_paste` / `preparePaste`** reassesses the original bytes against the
   **current** observed terminal mode and an optional `PasteConfirmation`:
   - If admitted, it returns a `PasteWritePlan` whose `bytes` contain the payload verbatim, wrapped exactly once in `\x1b[200~ ... \x1b[201~` when `framing == bracketed`.
   - If refused, Rust returns `PreparePasteResult::Refused { assessment, code }` and TypeScript returns `{ assessment, plan: null, code }` with one of `rejected`, `confirmation_required`, `confirmation_stale`, or `mode_changed`.

`termprims` never silently strips controls from a paste and concatenates the
surrounding text, because silent stripping can alter shell commands. If your
application offers a user-editable "clean" candidate, preserve the original
buffer separately and pass the edited candidate through `assess_paste` as a new
paste — its `affected_ranges` will reference the candidate's byte offsets.

### Default Paste Policy

| Condition | Default decision | Reason code |
| --- | --- | --- |
| Input exceeds `limits.max_paste_bytes` (default 1 MiB) | `reject` | `paste_oversize` |
| Ill-formed UTF-8 | `reject` | `invalid_utf8` |
| Embedded `\x1b[200~`, `\x1b[201~`, `\x9b200~`, `\x9b201~`, or UTF-8 C1 equivalent | `reject` | `embedded_bracketed_paste_marker` |
| C0 control other than `\t`, `\n`, `\r`, or `DEL` (`0x7F`) | `reject` | `forbidden_c0_control` |
| Raw or UTF-8 C1 control (`U+0080..=U+009F`) | `reject` | `forbidden_c1_control` |
| Unknown bracketed-paste mode with multiline input or trailing newline | `reject` | `multiline_unknown_mode` |
| Known disabled bracketed-paste mode with multiline input | `confirm` | `multiline_unbracketed` |
| Known disabled bracketed-paste mode with trailing newline | `confirm` | `trailing_newline_unbracketed` |
| Bidi override scalars (`U+202A..=U+202E`, `U+2066..=U+2069`, `U+200E`, `U+200F`, `U+061C`) | `confirm` | `bidi_override` |
| Invisible formatting scalars (`U+200B..=U+200D`, `U+2060..=U+2064`, `U+00AD`, or `U+FEFF` after byte 0) | `confirm` | `invisible_format_char` |
| Known enabled bracketed-paste mode with multiline input or trailing newline | `allow` | `multiline_bracketed` |

### Confirmation Workflow

`PasteConfirmation` carries only `expected_decision`, `expected_framing`, and
ordered `expected_reasons`; it does not identify the payload or destination on
its own. Hosts handling a `confirm` decision should:

1. Retain the exact original bytes while presenting `reasons` and `affected_ranges` to the user.
2. Bind the user's approval to the original bytes, target session/generation, writer lease, and serialized write operation.
3. Re-read the current observed `bracketed_paste` mode from `StreamObserver` / `Observer` immediately before writing.
4. Call `prepare_paste` with that current mode and the `PasteConfirmation` derived from the previewed assessment.
5. Write `plan.bytes` only on admission; if `mode_changed` or `confirmation_stale` is returned, re-prompt with the fresh `assessment`.

---

## 2. Output Projection and Discard Accounting

`sanitize_buffer` and `project_plain_text` produce a **separate** `output_bytes`
buffer from a complete, ground-state terminal output buffer (up to
`limits.max_buffer_bytes`, default 16 MiB) while leaving the input untouched:

- **`sanitize_buffer`** admits valid UTF-8 text, `\t`, `\n`, `\r`, and (when `allow_sgr: true`) clean SGR sequences (`CSI ... m` without embedded C0/DEL). Bidi overrides are stripped when `strip_bidi: true`; ill-formed UTF-8 is replaced with `U+FFFD` (`replace`) or dropped (`omit`).
- **`project_plain_text`** suppresses SGR sequences as well, returning plain text only.
- **Both** suppress every terminal query (`DA`, `DSR`, `DECRQM`, `OSC 4/10/11/12/52` queries, `XTGETTCAP`, `DECRQSS`, window ops), clipboard writes, window titles, `BEL`, non-display C0/C1 controls, and malformed/overflowed controls.

Every suppressed span is recorded in:

- `discarded_ranges`: sorted, non-overlapping half-open byte ranges `[start, end)` into the original input buffer, each tagged with its `reason`.
- `reason_counts`: count of recorded discard ranges per reason (counting ranges, not bytes).
- `had_incomplete_tail`: `true` if the buffer ended mid-UTF-8 scalar or mid-control sequence.

Removed controls do not insert synthetic spaces or newlines; surrounding text
concatenates. Whole-buffer projection assumes the buffer starts in ground state;
for arbitrary retained suffixes of a live PTY stream, use `SessionRing::snapshot`
(see the [Detached Sessions Guide](detached-sessions.md)).

For normative rules, see the [Core Contract Specification](spec/slice-1.md)
(`PST-*` and `PRJ-*`).
