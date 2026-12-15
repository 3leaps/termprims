<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims for TypeScript

Synchronous ES2022 modules with no runtime dependencies. Supply terminal
bytes as `Uint8Array`. A stream position is a `bigint` and every range
is half-open.

```ts
import { Observer, assessPaste, preparePaste } from "@3leaps/termprims";

const terminal = new Observer({ initial_knowledge: "LateAttach" });
terminal.feed(new TextEncoder().encode("\x1b[?2004h"));
const currentMode = () => ({
  bracketed_paste: terminal.modes.bracketed_paste.value,
});
const bytes = new TextEncoder().encode("first\nsecond");
const preview = assessPaste(bytes, {}, currentMode());
if (preview.decision === "allow") {
  const result = preparePaste(bytes, {}, currentMode());
  // Only a non-null result.plan contains bytes eligible for writing.
}
```

Use `FreshTerminal` only for a known fresh stream. The default is
`LateAttach`. Call `markGap()` after missing bytes and `finish()` at EOF.
`Decoder` emits raw tokens. `Observer` additionally tracks modes and
substitutes typed queries for recognized controls. Neither writes replies.

For confirmation, bind the original bytes, target generation, writer lease,
policy and mode revisions in the host. Serialize writes and reassess with
the current mode. A confirmation carries only the expected decision,
framing and ordered reasons. It cannot establish content identity.

Use `sanitizeBuffer` for a complete buffer with a known origin. It preserves
clean SGR by default. `projectPlainText` suppresses SGR as well. Both return
discard ranges and counts without exposing historical query events.
Invalid limits, invalid origins, offset exhaustion, feeding a finished stream
and oversized projection inputs throw `TerminalError` with a contract code.

## Verification

Run `npm ci` and `npm test` here. Serve this directory over HTTP and open
`test/browser.html` to check synchronous preview in a browser. The page
displays PASS on success. From the repository root run the shared suite with

```sh
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
  --adapter 'typescript=bindings/typescript/test/adapter.mjs'
```

## Detached sessions

`SessionRing` retains a capped byte history and tracks terminal and keyboard
state. Set the generation in the host and use the same generation and source
offset domain on reconnect. For example, given a fresh 80×24 terminal,

```ts
import { SessionRing, filterLiveHandoff } from "@3leaps/termprims";

const size = { cols: 80, rows: 24 };
const session = new SessionRing({
  generation: 1n,
  initial_dimensions: size,
  initial_knowledge: "FreshTerminal",
});
const encode = (s: string) => new TextEncoder().encode(s);
session.feed(encode("hello\x1b[6"));
const view = session.snapshot(1n, 0n, size);
const { units } = session.feedByte(0x6e);
const handoff = filterLiveHandoff(units[0]!, encode("\x1b[6n"), view.attach_offset);
// view.replay_bytes contains "hello". The split query is suppressed.
```

Check continuity, repaint reasons and the selected interval before applying
replay and reconciliation. A snapshot cannot reconstruct a screen. Call
`resize(cols, rows)` at the input position of each resize and `markGap()`
after lost input. Use `feedByte(byte)` at the handoff to observe completed units
without accumulating a whole chunk of mode snapshots. Supply their exact original spans to the handoff filter. Pass null
when those bytes are unavailable, including after eviction.

Title extraction runs during ingestion. Register each viewer with its own
`TitleCoalescer` interval and supply monotonic millisecond timestamps to
`onTitle` and `tick`. The host schedules delivery. `InboundSplitter` uses a
separate input offset and recognizes bracketed paste frames. Assess each
complete paste before preparing a write. Never forward an overflow or
incomplete paste as ordinary keys.

Run the detached-session suite separately from the repository root with

```sh
uv run --with jsonschema python3 conformance/runner/termprims_conformance.py \
  --schema-revision v2 check --adapter 'typescript=bindings/typescript/test/adapter.mjs'
```
