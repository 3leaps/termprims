<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Conformance runner

This runner validates the reviewed catalog, starts a fresh adapter process for
each request, applies the prescribed feed partitions, and structurally compares
the normalized observations with the frozen expected result. It does not parse
terminal bytes and it never creates expectations from an adapter.

## Adapter protocol

The runner writes exactly one UTF-8 JSON line to an adapter's standard input.
The request has a fresh `run_id` and a `request` object. The adapter writes
exactly one UTF-8 JSON line to standard output with these exact fields:

```json
{"run_id":"the request id","observations":[{"events":[],"offset":"0","finished":false}]}
```

The adapter process handles one request and exits. A test launcher may wrap a
browser-safe TypeScript function, but process I/O belongs only in that launcher.
`chunks_hex` replaces `bytes_hex` when the runner asks an adapter to carry out
one logical `feed` through several physical input calls. The response still has
one observation for that logical operation. Slice 2 applies the same protocol
to `inbound_feed`. It can merge adjacent `keystrokes` events with contiguous
source ranges, even when their bytes are not valid UTF-8.

## Commands

The checked-in schemas are validated with the Python `jsonschema` package.
It is tooling only. Use `uv` without changing a language package dependency:

```sh
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py validate
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py \
  --schema-revision v2 validate
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py invoke \
  --adapter 'rust=path/to/rust-adapter' < request.json
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
  --adapter 'rust=path/to/rust-adapter' \
  --adapter 'typescript=path/to/typescript-adapter'
uv run --with jsonschema python3 -m unittest conformance.runner.test_runner
```

`--schema-revision` must appear before `validate`, `invoke`, or `check`. It
defaults to `v1`, preserving the original catalog at `conformance/`. `v2`
selects `conformance/v2/`, including its separate manifest and schemas. An
explicit `--conformance-root` overrides the selected default location.

`check` validates every catalog file and its SHA-256 before it starts any
adapter. It rejects duplicate JSON keys, missing or unlisted case files,
manifest digest drift, malformed adapter responses, nonzero adapter exits,
timeouts, and mismatched run identifiers.

Adjacent `text` events may be joined only inside one logical observation when
their source intervals meet and every other event attribute matches. The runner
does not normalize any other event, ordering, reason, range, status, or field.

Use `check --case paste-confirmation-reassessment` with the same adapter
arguments to replay just the preview and preparation script. To extract a
single request for `invoke`, use the following from the repository root.

```sh
jq '.request' conformance/cases/paste/paste-empty-direct-prepare.json > request.json
```

Run only trusted local adapters. The launcher passes PATH and PYTHONUTF8, with
no shell interpolation. It provides no filesystem or network isolation.
