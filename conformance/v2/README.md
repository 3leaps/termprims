<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Detached-session catalog

This catalog extends the [first suite](../README.md) with independent scripts
for [detached sessions](../../docs/spec/slice-2.md). Run both suites. The v1
manifest still identifies exactly the original v1 files.

From the repository root, validate the v2 catalog and replay one case with a
built test adapter.

```sh
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 validate
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 check \
  --case session-mode-handoff --adapter 'local=path/to/adapter'
```

## Adapter contract

Use the [runner protocol](../runner/README.md). Select the detached-session
function by `request.contract_revision`. Decode bytes from hex. All offsets,
generation IDs, cursors and range endpoints are decimal strings. Clock values,
intervals, dimensions and limits are JSON integers. A null initial dimension
means unknown. Each request starts fresh. Instantiate the session, inbound
splitter and coalescer using the supplied settings. Initial offsets are
independent. An invalid constructor has no operations and one error result.

One result corresponds to each logical operation in array order. A caller
error produces only `{"error":{"code":"..."}}`, with the three additional
CNT-04 fields inside `error` for offset overflow. Record the attempted byte
count as an integer. Preserve the reference state for the next call.

| Operation | Result |
| --- | --- |
| `feed` | Absolute outbound `offset` and ordered `titles` extracted from complete units during this operation. No automatic viewer notification. |
| `resize`, `mark_gap`, `register_viewer`, `unregister_viewer` | `{"ok":true}` on success |
| `snapshot` | Full SNP-01 result, including empty and early-exit fields. Keep the returned attachment offset and request policy for handoff. |
| `filter_live_handoff` | Full SNP-02 result for the single completed top-level unit in the preceding logical feed. Supply the literal original bytes or null for an unavailable span. Use that unit's pre/post modes and keyboard state. |
| `keyboard` | Current keyboard state directly, without a wrapper |
| `on_title`, `tick` | Per-viewer `delivered` and `next_due_ms`, with explicit null for absence. The caller supplies a literal title on delivery attempts. |
| `inbound_feed`, `inbound_finish` | Absolute `inbound_offset`, ordered `events` and `finished`. Event types use lower snake case. Keystrokes use `bytes_hex` and bracketed payloads use `payload_hex`. |

A feed may replace `bytes_hex` with an ordered `chunks_hex` array. Submit each
chunk separately and return the final offset, concatenating observations in
order. Never move snapshots, resizes, clock calls, gaps or input boundaries.
Keystrokes are arbitrary bytes. Joining adjacent keystroke spans is valid only
within one logical observation when source endpoints meet. Snapshot ranges
and discarded reasons are compared exactly. Use zero entries only where the
schema requires them. In particular, omit zero-valued reason counts.

The handoff scripts use a single complete unit per post-attach feed. Capture
the unit during decoding even if its first bytes arrived before attachment.
A missing span is represented explicitly by null. Do not substitute whatever
suffix remains in the ring. The test adapter never writes replay or
reconciliation bytes to a terminal.
