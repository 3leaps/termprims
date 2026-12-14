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
