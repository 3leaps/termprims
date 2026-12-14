<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims for TypeScript

Synchronous ES2022 modules with no runtime dependencies. Supply terminal
bytes as `Uint8Array`. A stream position is a `bigint` and every range
is half-open.

```ts
import { Observer, assessPaste, preparePaste } from "termprims";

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
