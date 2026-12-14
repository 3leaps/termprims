// SPDX-License-Identifier: MIT OR Apache-2.0

import assert from "node:assert/strict";
import test from "node:test";
import { extractTitle, TitleCoalescer } from "../dist/titles.js";
import { DEFAULT_DETACHED_LIMITS } from "../dist/detached.js";

function osc(payload_hex, code = 2, start = 0n) {
  return {
    type: "osc",
    code,
    payload_hex,
    range: [start, start + 1n],
    terminator: "bel",
  };
}

test("title extraction strips terminal controls and replaces invalid UTF-8", () => {
  const title = extractTitle(
    osc("61007fc280e280aef562"),
    DEFAULT_DETACHED_LIMITS,
  );
  assert.deepEqual(title, {
    text_bytes: Uint8Array.of(0x61, 0xef, 0xbf, 0xbd, 0x62),
    truncated: false,
    source_offset: 0n,
  });
  assert.equal(extractTitle(osc("61", 52), DEFAULT_DETACHED_LIMITS), null);
});

test("title extraction preserves UTF-8 scalar boundaries at the cap", () => {
  const title = extractTitle(osc("61c3a962f09f988063"), {
    ...DEFAULT_DETACHED_LIMITS,
    max_title_bytes: 4,
  });
  assert.deepEqual(title?.text_bytes, Uint8Array.of(0x61, 0xc3, 0xa9, 0x62));
  assert.equal(title?.truncated, true);
});

test("viewer coalescing is monotonic, inclusive, and ignores title source offsets", () => {
  const coalescer = new TitleCoalescer();
  assert.deepEqual(coalescer.registerViewer("viewer", 10), { ok: true });
  const a = {
    text_bytes: Uint8Array.of(0x41),
    truncated: false,
    source_offset: 1n,
  };
  const b = {
    text_bytes: Uint8Array.of(0x42),
    truncated: false,
    source_offset: 2n,
  };
  assert.deepEqual(coalescer.onTitle("viewer", a, 0), {
    delivered: a,
    next_due_ms: null,
  });
  assert.deepEqual(coalescer.onTitle("viewer", b, 1), {
    delivered: null,
    next_due_ms: 10,
  });
  assert.deepEqual(
    coalescer.onTitle("viewer", { ...a, source_offset: 99n }, 2),
    { delivered: null, next_due_ms: null },
  );
  assert.deepEqual(coalescer.onTitle("viewer", b, 9), {
    delivered: null,
    next_due_ms: 10,
  });
  assert.deepEqual(coalescer.tick("viewer", 10), {
    delivered: b,
    next_due_ms: null,
  });
  assert.throws(() => coalescer.tick("viewer", 9), { code: "backward_clock" });
});

test("viewer and direct-title validation are atomic", () => {
  const coalescer = new TitleCoalescer({ max_viewers: 1 });
  assert.throws(() => coalescer.registerViewer("\ud800", 0), {
    code: "invalid_viewer_id",
  });
  assert.throws(() => coalescer.registerViewer("a".repeat(129), 0), {
    code: "invalid_viewer_id",
  });
  coalescer.registerViewer("a", 1);
  assert.throws(() => coalescer.registerViewer("a", 1), {
    code: "duplicate_viewer",
  });
  assert.throws(() => coalescer.registerViewer("b", 1), {
    code: "viewer_limit_exceeded",
  });
  assert.throws(
    () =>
      coalescer.onTitle(
        "a",
        {
          text_bytes: Uint8Array.of(0xf5),
          truncated: false,
          source_offset: 0n,
        },
        0,
      ),
    { code: "invalid_title" },
  );
  assert.deepEqual(
    coalescer.onTitle(
      "a",
      { text_bytes: Uint8Array.of(0x41), truncated: false, source_offset: 0n },
      0,
    ),
    {
      delivered: {
        text_bytes: Uint8Array.of(0x41),
        truncated: false,
        source_offset: 0n,
      },
      next_due_ms: null,
    },
  );
  assert.deepEqual(coalescer.unregisterViewer("a"), { ok: true });
  assert.throws(() => coalescer.tick("a", 1), { code: "unknown_viewer" });
});

test("overflow-safe deadlines stay null while pending work is retained", () => {
  const coalescer = new TitleCoalescer();
  coalescer.registerViewer("v", 1);
  const a = {
    text_bytes: Uint8Array.of(0x41),
    truncated: false,
    source_offset: 0n,
  };
  const b = {
    text_bytes: Uint8Array.of(0x42),
    truncated: false,
    source_offset: 1n,
  };
  assert.deepEqual(coalescer.onTitle("v", a, 9007199254740991), {
    delivered: a,
    next_due_ms: null,
  });
  assert.deepEqual(coalescer.onTitle("v", b, 9007199254740991), {
    delivered: null,
    next_due_ms: null,
  });
  assert.deepEqual(coalescer.tick("v", 9007199254740991), {
    delivered: null,
    next_due_ms: null,
  });
});

test("title validation, delivery and deduplication use one private snapshot", () => {
  const c = new TitleCoalescer();
  c.registerViewer("v", 1);
  const source = new Uint8Array(new SharedArrayBuffer(1));
  source[0] = 65;
  let reads = 0;
  const title = {
    get text_bytes() {
      reads++;
      return reads === 1 ? source : Uint8Array.of(255);
    },
    source_offset: 0n,
    truncated: false,
  };
  const delivered = c.onTitle("v", title, 0).delivered;
  assert.equal(reads, 1);
  source[0] = 255;
  assert.deepEqual(delivered.text_bytes, Uint8Array.of(65));
  delivered.text_bytes[0] = 66;
  assert.equal(
    c.onTitle(
      "v",
      { text_bytes: Uint8Array.of(65), source_offset: 1n, truncated: false },
      1,
    ).delivered,
    null,
  );
});
