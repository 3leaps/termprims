// SPDX-License-Identifier: MIT OR Apache-2.0
import test from "node:test";
import assert from "node:assert/strict";
import {
  Decoder,
  Observer,
  MAX_OFFSET,
  projectPlainText,
  sanitizeBuffer,
} from "../dist/index.js";
const bytes = (s) => new TextEncoder().encode(s);

test("overflow preserves a pending scalar and permits a shorter retry", () => {
  const d = new Decoder({ initial_offset: MAX_OFFSET - 2n });
  assert.deepEqual(d.feed(Uint8Array.of(0xc2)), []);
  assert.throws(() => d.feed(Uint8Array.of(0x80, 0x41)), {
    code: "offset_overflow",
    current_offset: MAX_OFFSET - 1n,
    attempted_bytes: 2,
  });
  assert.deepEqual(d.feed(Uint8Array.of(0x80)), [
    { type: "c1_scalar", range: [MAX_OFFSET - 2n, MAX_OFFSET], codepoint: 128 },
  ]);
  d.finish();
  assert.deepEqual(d.finish(), []);
  assert.throws(() => d.feed(new Uint8Array()), { code: "stream_finished" });
});

test("returned changes and snapshots cannot mutate live modes", () => {
  const o = new Observer();
  const [, change] = o.feed(bytes("\x1b[?2004h"));
  change.value.enabled = false;
  o.modes.bracketed_paste.value.enabled = false;
  assert.equal(o.modes.bracketed_paste.value.enabled, true);
  o.feed(bytes("\x1b[?25"));
  o.markGap();
  assert.equal(o.feed(bytes("l"))[0].type, "text");
  assert.equal(o.modes.cursor_visible.value.status, "unknown");
});

test("live query and historical projection preserve source position", () => {
  const data = bytes("a\x1b[6nb");
  assert.equal(new Decoder().feed(data)[1].type, "csi");
  assert.equal(new Observer().feed(data)[1].kind, "dsr_cpr");
  assert.deepEqual(projectPlainText(data), {
    output_bytes: bytes("ab"),
    discarded_ranges: [{ start: 1n, end: 5n, reason: "suppressed_query" }],
    reason_counts: { suppressed_query: 1 },
    had_incomplete_tail: false,
  });
});

test("dirty SGR and overflowing strings each own one discard span", () => {
  const data = bytes("\x1b[3\n1mX\x1b]123456");
  const result = sanitizeBuffer(data, {}, { max_control_string_bytes: 2 });
  assert.deepEqual(result.output_bytes, bytes("X"));
  assert.deepEqual(result.reason_counts, {
    suppressed_control: 1,
    control_overflow: 1,
  });
  assert.equal(result.had_incomplete_tail, true);
});

test("seeded partition fuzz across raw C1, UTF-8, controls, and tiny limits", () => {
  let seed = 0x5374726d;
  const rand = (n) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return (seed >>> 8) % n;
  };
  const fragments = [
    "\x1b[?2004h",
    "\x1b[?1000;1002h",
    "\x1bP$q",
    "\x1b]52;c;?",
    "\x1b\\",
    "\x1b[1:2::4m",
    "\x1b\x1b",
    "\x18",
    "\x1b[6n",
    "界",
    "🙂",
    "\x07",
    "\x1b[!p",
  ].map(bytes);
  for (let i = 0; i < 1000; i++) {
    const data = [];
    for (let k = 0; k < 20; k++) {
      if (rand(2)) data.push(...fragments[rand(fragments.length)]);
      else data.push(rand(256));
    }
    const input = Uint8Array.from(data);
    const options = {
      c1_mode: i % 2 ? "utf8_only" : "raw_8bit_c1",
      limits: {
        max_control_string_bytes: 1 + rand(15),
        max_csi_params: 1 + rand(3),
        max_csi_subparams: 1 + rand(3),
      },
    };
    const a = new Observer(options),
      b = new Observer(options);
    const actual = [];
    for (let j = 0; j < input.length;) {
      const n = 1 + rand(9);
      actual.push(
        ...b.feed(input.subarray(j, j + n)),
        ...b.feed(new Uint8Array()),
      );
      j += n;
    }
    actual.push(...b.finish());
    assert.deepEqual(actual, [...a.feed(input), ...a.finish()], String(i));
    assert.deepEqual(b.modes, a.modes);
    assert.equal(b.offset, BigInt(input.length));
  }
});

test("limits and origins reject invalid numbers before consumption", () => {
  for (const n of [0, NaN, 1.5, 65, Infinity]) {
    assert.throws(() => new Decoder({ limits: { max_csi_params: n } }), {
      code: "invalid_limits",
    });
  }
  for (const initial_offset of [-1n, MAX_OFFSET + 1n, 0]) {
    assert.throws(() => new Observer({ initial_offset }), {
      code: "invalid_origin",
    });
  }
});

test("overlong payload stays in discard through split termination", () => {
  const o = new Observer({ limits: { max_control_string_bytes: 4 } });
  assert.deepEqual(o.feed(bytes("\x1b]52;abc")), []);
  assert.deepEqual(o.feed(new Uint8Array(100000).fill(65)), []);
  assert.deepEqual(o.feed(Uint8Array.of(27)), []);
  assert.deepEqual(o.feed(Uint8Array.of(92)), [
    { type: "diagnostic", code: "control_overflow", range: [0n, 100010n] },
  ]);
});
