// SPDX-License-Identifier: MIT OR Apache-2.0

import assert from "node:assert/strict";
import test from "node:test";
import { InboundSplitter, MAX_OFFSET } from "../dist/index.js";

const bytes = (hex) =>
  Uint8Array.from(
    hex.match(/../g)?.map((pair) => Number.parseInt(pair, 16)) ?? [],
  );

test("recognizes a frame over arbitrary legal input partitions", () => {
  const source = bytes("611b5b3230307e78791b5b3230317e62");
  const expected = new InboundSplitter().feed(source);
  for (let split = 0; split <= source.length; split += 1) {
    const splitter = new InboundSplitter();
    const actual = [
      ...splitter.feed(source.subarray(0, split)),
      ...splitter.feed(source.subarray(split)),
    ];
    assert.deepEqual(actual, expected, `split ${split}`);
  }
  assert.deepEqual(expected, [
    { type: "keystrokes", range: [0n, 1n], bytes_hex: "61" },
    {
      type: "bracketed_paste",
      range: [1n, 15n],
      payload_hex: "7879",
      had_nested_start: false,
    },
    { type: "keystrokes", range: [15n, 16n], bytes_hex: "62" },
  ]);
});

test("retains the longest marker prefix and preserves nested markers", () => {
  const splitter = new InboundSplitter();
  assert.deepEqual(
    splitter.feed(bytes("1b1b5b3230307e1b5b3230307e781b5b3230317e")),
    [
      { type: "keystrokes", range: [0n, 1n], bytes_hex: "1b" },
      {
        type: "bracketed_paste",
        range: [1n, 20n],
        payload_hex: "1b5b3230307e78",
        had_nested_start: true,
      },
    ],
  );
});

test("discard mode reports one overflow and resumes ordinary parsing", () => {
  const splitter = new InboundSplitter({
    detached_limits: { max_inbound_paste_bytes: 1 },
  });
  assert.deepEqual(
    splitter.feed(
      bytes("1b5b3230307e41421b5b3230317e431b5b3230307e441b5b3230317e45"),
    ),
    [
      { type: "paste_overflow", range: [0n, 14n] },
      { type: "keystrokes", range: [14n, 15n], bytes_hex: "43" },
      {
        type: "bracketed_paste",
        range: [15n, 28n],
        payload_hex: "44",
        had_nested_start: false,
      },
      { type: "keystrokes", range: [28n, 29n], bytes_hex: "45" },
    ],
  );
});

test("EOF accounts for a pending marker prefix and is idempotent", () => {
  const splitter = new InboundSplitter({
    detached_limits: { max_inbound_paste_bytes: 4 },
  });
  assert.deepEqual(splitter.feed(bytes("1b5b3230307e61621b5b32")), []);
  assert.deepEqual(splitter.finish(), [
    { type: "incomplete_paste", range: [0n, 11n], overflowed: true },
  ]);
  assert.deepEqual(splitter.finish(), []);
  assert.throws(() => splitter.feed(bytes("41")), { code: "stream_finished" });
});

test("offset exhaustion refuses a whole call atomically", () => {
  const splitter = new InboundSplitter({ initial_offset: MAX_OFFSET - 1n });
  assert.throws(() => splitter.feed(bytes("4142")), {
    code: "offset_overflow",
    current_offset: MAX_OFFSET - 1n,
    attempted_bytes: 2,
  });
  assert.equal(splitter.offset, MAX_OFFSET - 1n);
  assert.deepEqual(splitter.feed(bytes("ff")), [
    {
      type: "keystrokes",
      range: [MAX_OFFSET - 1n, MAX_OFFSET],
      bytes_hex: "ff",
    },
  ]);
});

test("large payload at the cap survives; excess discards until end marker", () => {
  const splitter = new InboundSplitter({
    detached_limits: { max_inbound_paste_bytes: 65536 },
  });
  const start = bytes("1b5b3230307e"),
    end = bytes("1b5b3230317e");
  for (const n of [65536, 65537]) {
    splitter.feed(start);
    splitter.feed(new Uint8Array(n).fill(97));
    const [frame, keys] = splitter.feed(Uint8Array.of(...end, 65));
    if (n === 65536) assert.equal(frame.payload_hex, "61".repeat(n));
    else assert.equal(frame.type, "paste_overflow");
    assert.equal(keys.bytes_hex, "41");
  }
});
