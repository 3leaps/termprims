<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims Conformance Suite

Language-neutral conformance cases, schemas, manifest, and cross-tree runner
for `termprims`.

## Layout

- `schema/v1/` — closed JSON schemas for cases, requests, responses, and manifest
- `cases/<family>/<id>.json` — independently authored synthetic cases with expected observations
- `manifest.json` — reviewed index with SHA-256 digests of exact case bytes
- `runner/` — independent catalog validation, chunk partitioning, and structural comparison
- `discrepancies.md` — discrepancy log and controlling-clause rulings

## Rules

- Expectations are derived exclusively from `docs/spec/` and independent witnesses,
  never from adapter output.
- Empty catalogs are valid only for the initial repository bootstrap smoke check.
- Raw operator terminal captures never enter this directory.

## One request, no terminal

The unit under test is a public library call. The test adapter decodes a
request, calls that library, and serializes the observations. It never opens a
terminal, writes a plan, answers a query, consults the clipboard or applies its
own paste policy. A browser can call the same TypeScript adapter function
without the process wrapper. Keep all process I/O in test tooling.

A case contains a request and an independently written array of expected
observations. Only the request and an opaque run ID go to an adapter. The
adapter starts fresh and returns that ID with an ordered observations array.
An ordinary policy refusal is a successful invocation with a null plan.
Unexpected process failures are test failures.

### Wire conventions

- Use UTF-8 JSON, lowercase hex without separators for all byte strings
  (including `proposed_content`, `plan.bytes` and `output_bytes`), integer byte
  values for scalar fields, and decimal strings for source positions.
  Event ranges are half-open pairs. Discard and assessment ranges have
  `start`, `end` and `reason` fields. Omit zero entries from reason counts.
- The initial offset, knowledge and C1 setting configure the stream.
  Whole-buffer operations have independent origins. Paste operations supply
  their own observed mode. Confirmations are literal inputs. Never construct
  them from the implementation's previous answer.
- Return one observation per logical operation. For an invalid constructor,
  the operation list is empty and the sole observation contains the error.
  Stream observations include ordered events, the resulting absolute offset
  and the finished flag. Include the complete mode map on the last stream
  observation when `observe_modes` is true.
- A feed normally has `bytes_hex`. The runner may substitute `chunks_hex`
  with the same bytes in order. Call feed once per chunk and concatenate
  events into one logical observation. Preserve all errors. Never repartition
  a feed rejected for offset overflow. A shorter prefix could succeed.
- Only adjacent contiguous text in one observation can be joined. Keep order,
  multiplicity, field presence, source gaps and all other event boundaries.
  Compare each tree separately with the reviewed result.

### Requester coverage

A direct preparation with null confirmation exercises the host decision
without a preview. A script can also assess and then prepare with a changed
mode. The primitive sees only decision, framing and reason codes in a
confirmation. Two different byte strings may share all three. The embedding
host must separately test original content, target generation, lease and
policy and mode revisions with a recording writer. A null plan alone cannot
prove that a host performed zero writes.

### Property tests

Use native generators on public calls in each tree. Vary stream partitions,
UTF-8 boundaries, parameter and payload limits, cancellation, gaps, resets
and explicit finish. Vary whole paste buffers, framing, confirmation and
line endings without dividing a paste into separate requests. Check bounded
progress, source accounting, no plan on refusal and historical suppression.
Keep the JSON wrapper outside the mutation loop. Reduce failures and review
the controlling clause before adding a regression. Agreement between two
implementations does not settle a discrepancy.
