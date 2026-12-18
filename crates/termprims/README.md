<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims

Portable terminal primitives for Rust and browser-safe TypeScript.

Build terminal applications that decode incremental byte streams, explain paste
decisions before writing, filter captured output with exact discard accounting,
and prepare bounded replay when a viewer reconnects to a detached session.

`termprims` operates purely on bytes, policies, limits, and caller-supplied
clock values. Your application controls terminal I/O, rendering, user
confirmation, and scheduling.

## What you can do with `termprims`

| Developer goal | Rust (`crates/termprims`) | TypeScript (`bindings/typescript`) |
| --- | --- | --- |
| Decode incremental VT500/UTF-8 terminal output | `StreamDecoder` | `Decoder` |
| Track terminal modes and classify terminal queries | `StreamObserver` | `Observer` |
| Preview paste safety and prepare framed write bytes | `assess_paste` / `prepare_paste` | `assessPaste` / `preparePaste` |
| Produce restricted terminal output or plain text | `sanitize_buffer` / `project_plain_text` | `sanitizeBuffer` / `projectPlainText` |
| Retain bounded history and prepare reconnect replay | `SessionRing`, `filter_live_handoff` | `SessionRing`, `filterLiveHandoff` |
| Track Kitty keyboard stacks and `modifyOtherKeys` | `KeyboardTracker` | `KeyboardTracker` |
| Extract and rate-limit window titles per viewer | `extract_title`, `TitleCoalescer` | `extractTitle`, `TitleCoalescer` |
| Split inbound terminal input into keystrokes and pastes | `InboundSplitter` | `InboundSplitter` |

## Why `termprims`

- **Zero runtime dependencies** in both Rust and TypeScript.
- **Memory-safe Rust** with `#![forbid(unsafe_code)]`.
- **Pure ES2022 ESM for browsers**, with no Node globals or runtime polyfills required.
- **Shared deterministic contract** verified against **158** independently authored conformance cases (100 core cases and 58 detached-session cases) checking decisions, source byte ranges, and emitted bytes across both implementations.

## Quickstart

### Rust

Add `termprims` to `Cargo.toml`:

```toml
[dependencies]
termprims = "0.1.0"
```

```rust
use termprims::{
    assess_paste, prepare_paste, project_plain_text, C1Mode, InitialKnowledge, Limits,
    ObservedPasteMode, PasteDecision, PastePolicy, PreparePasteResult, StreamObserver,
};

fn main() -> Result<(), termprims::Error> {
    let limits = Limits::default();
    let policy = PastePolicy::default();
    let mut terminal = StreamObserver::new(
        C1Mode::Utf8Only,
        InitialKnowledge::LateAttach,
        true,
        limits,
    )?;

    // Feed terminal output; here bracketed paste mode is enabled.
    terminal.feed(b"\x1b[?2004h")?;
    let current_mode = || ObservedPasteMode {
        bracketed_paste: terminal.modes().bracketed_paste.value,
    };

    let original = b"first\nsecond";
    let preview = assess_paste(original, policy, current_mode(), limits)?;
    assert_eq!(preview.decision, PasteDecision::Allow);
    assert_eq!(preview.proposed_content.as_deref(), Some(&original[..]));

    match prepare_paste(original, policy, current_mode(), None, limits)? {
        PreparePasteResult::Admitted { plan, .. } => {
            assert_eq!(plan.bytes, b"\x1b[200~first\nsecond\x1b[201~");
            // Your application decides when to write plan.bytes to the PTY.
        }
        PreparePasteResult::Refused { code, .. } => {
            eprintln!("Paste refused: {code:?}");
        }
    }

    let text = project_plain_text(b"A\x1b[31mB\x1b[0m\x07", limits)?;
    assert_eq!(text.output_bytes, b"AB");
    assert_eq!(text.discarded_ranges.len(), 3);
    Ok(())
}
```

### Browser-safe TypeScript / ESM

Install `@3leaps/termprims` (or build from a checkout with `npm --prefix bindings/typescript ci --ignore-scripts && npm --prefix bindings/typescript run build`):

```sh
npm install @3leaps/termprims
```

Import directly in a browser module, bundler, or Node:

```ts
import {
  Observer,
  assessPaste,
  preparePaste,
  projectPlainText,
} from "@3leaps/termprims";

const encode = (text: string) => new TextEncoder().encode(text);
const terminal = new Observer({ initial_knowledge: "LateAttach" });

terminal.feed(encode("\x1b[?2004h"));
const currentMode = () => ({
  bracketed_paste: terminal.modes.bracketed_paste.value,
});

const original = encode("first\nsecond");
const preview = assessPaste(original, {}, currentMode());
console.assert(preview.decision === "allow");

const result = preparePaste(original, {}, currentMode());
if (result.plan !== null) {
  console.assert(
    new TextDecoder().decode(result.plan.bytes) ===
      "\x1b[200~first\nsecond\x1b[201~",
  );
}

const text = projectPlainText(encode("A\x1b[31mB\x1b[0m\x07"));
console.assert(new TextDecoder().decode(text.output_bytes) === "AB");
```

**Integration notes:**
- Feed actual terminal output to the observer; use `FreshTerminal` only when the initial terminal state is known.
- TypeScript source offsets are `bigint`; Rust uses `u64`.
- Rust returns `Result` for contract errors; TypeScript throws `TerminalError`, while ordinary paste refusals are returned outcomes.

## Paste safety and output projection

Paste handling is two-stage: `assess_paste` previews the decision and its
reasons, while `prepare_paste` reassesses the original bytes against the
current observed terminal mode and returns a write plan only when admissible.
Neither function writes to a terminal or mutates the original bytes in place.

- **Original vs. proposed bytes:** For allowed or confirmable input, `proposed_content` is a fresh, byte-identical copy of the original bytes; rejected input returns `None` / `null` and no framing. Every offending span is reported in `affected_ranges` using half-open UTF-8 byte offsets `[start, end)` into the original buffer.
- **Output projection (`sanitize_buffer` / `project_plain_text`):** Produces a separate `output_bytes` buffer while leaving the input unchanged, alongside sorted, non-overlapping `discarded_ranges`, `reason_counts`, and `had_incomplete_tail`. `sanitize_buffer` preserves clean SGR styling by default; `project_plain_text` strips SGR too. Both suppress terminal queries, clipboard writes, titles, and disallowed controls.

See the [Paste Safety and Output Projection Guide](docs/paste-safety.md) for the
full policy matrix, confirmation binding checklist, and examples.

## Detached sessions and reconnect replay

`SessionRing` retains a bounded byte history with ingest-time ground-state
checkpoints, positioned resize records, per-screen Kitty keyboard stacks,
`modifyOtherKeys` state, and bounded title extraction. When a viewer reconnects,
`snapshot` returns continuity status, repaint signals, filtered historical
`replay_bytes`, and canonical `reconciliation_bytes`, while `filter_live_handoff`
handles any unit straddling the attachment boundary.

See the [Detached Sessions and Reconnect Replay Guide](docs/detached-sessions.md).

## Guides, specifications, and verification

- [Paste Safety and Output Projection Guide](docs/paste-safety.md)
- [Detached Sessions and Reconnect Replay Guide](docs/detached-sessions.md)
- [Core Contract Specification](docs/spec/slice-1.md) (`v1-draft-07`) and [Decoder Transition Table](docs/spec/decoder-transitions.json)
- [Detached-Session Contract Specification](docs/spec/slice-2.md) (`v2-draft-05`)
- [Conformance Catalogs](conformance/README.md) ([v2 detached-session catalog](conformance/v2/README.md))
- [Security Policy](SECURITY.md) and [Release Signing and Verification](docs/security/README.md)

## Status

Shipped `v0.1.x` releases: Rust (`termprims` on crates.io, `crates/termprims`)
and browser-safe TypeScript ESM (`@3leaps/termprims` on npm,
`bindings/typescript`). Pure Go (`github.com/3leaps/termprims`, `CGO_ENABLED=0`)
and pure Python (`termprims` on PyPI, `py3-none-any`) implementations are
planned on the same conformance contract.

## License

Dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your
option. See [NOTICE](NOTICE).
