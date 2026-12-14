// SPDX-License-Identifier: MIT OR Apache-2.0
import test from "node:test";
import assert from "node:assert/strict";
import {
  SessionRing,
  filterLiveHandoff,
  MAX_OFFSET,
  InboundSplitter,
  TitleCoalescer,
} from "../dist/index.js";
const dims = { cols: 80, rows: 24 };
const bytes = (s) => new TextEncoder().encode(s);
const opts = {
  generation: 9n,
  initial_dimensions: dims,
  initial_knowledge: "FreshTerminal",
};
const snap = (ring, cursor = 0n) => ring.snapshot(9n, cursor, dims);

test("wide origins, wrap, and snapshot scans agree across 1000 seeded partitions", () => {
  let seed = 0xf175eeda;
  const rand = (n) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return (seed >>> 8) % n;
  };
  const units = [
    "abc",
    "\x1b[?1049h",
    "\x1b[?1049l",
    "\x1b[?2004h",
    "\x1b[>3u",
    "\x1b[<u",
    "\x1b[6n",
    "\x1b[3;1H",
    "\x1b]0;Hi\x07",
    "\x1bP+qabc",
    "\x1b\\",
    "\x1b\x1b",
    "🦊",
    "\x1b[31m",
    "\x1b[2J",
    "\x1b[?2026h",
    "\x18",
  ].map(bytes);
  const origin = 2n ** 55n + 9n;
  for (let t = 0; t < 1000; t++) {
    const options = {
      ...opts,
      initial_offset: origin,
      c1_mode: t % 2 ? "raw_8bit_c1" : "utf8_only",
      limits: { max_control_string_bytes: 5 },
    };
    const cap = 1 + rand(55);
    const ring = new SessionRing({
      ...options,
      detached_limits: {
        ring_capacity_bytes: cap,
        max_checkpoints: 1 + rand(10),
      },
    });
    const reference = new SessionRing({
      ...options,
      detached_limits: { ring_capacity_bytes: 512, max_checkpoints: 1 },
    });
    const data = [];
    for (let k = 0; k < 20; k++)
      if (rand(4)) data.push(...units[rand(units.length)]);
      else data.push(rand(256));
    const input = Uint8Array.from(data);
    const expected = reference.feed(input);
    const titles = [];
    for (let i = 0; i < input.length;) {
      const n = 1 + rand(9);
      titles.push(...ring.feed(input.subarray(i, i + n)).titles);
      if (rand(2)) snap(ring, origin);
      i += n;
    }
    assert.deepEqual(titles, expected.titles);
    const earliest = origin + BigInt(Math.max(0, data.length - cap));
    assert.equal(ring.earliestRetained, earliest);
    const cursor = earliest + BigInt(rand(Number(ring.offset - earliest) + 1));
    const actual = snap(ring, cursor);
    const want = snap(reference, cursor);
    want.earliest_retained = earliest;
    assert.deepEqual(actual, want, "trial " + t);
  }
});

test("a split pre-attach query is suppressed once, live text still passes", () => {
  const ring = new SessionRing(opts);
  ring.feed(bytes("\x1b[6"));
  const snapshot = snap(ring);
  const units = [...ring.feedByte(110).units, ...ring.feedByte(90).units];
  const query = filterLiveHandoff(
    units[0],
    bytes("\x1b[6n"),
    snapshot.attach_offset,
  );
  assert.equal(query.discarded_range.reason, "suppressed_query");
  assert.deepEqual(query.emit_bytes, new Uint8Array());
  assert.deepEqual(
    filterLiveHandoff(units[1], bytes("Z"), snapshot.attach_offset).emit_bytes,
    bytes("Z"),
  );
  assert.equal(
    filterLiveHandoff(units[0], bytes("n"), snapshot.attach_offset)
      .repaint_required,
    true,
  );
});

test("offset exhaustion is atomic with an unfinished mode change", () => {
  const start = MAX_OFFSET - 8n;
  const ring = new SessionRing({ ...opts, initial_offset: start });
  ring.feed(bytes("\x1b[?2004"));
  const before = snap(ring, start);
  assert.throws(() => ring.feed(bytes("h!")), { code: "offset_overflow" });
  assert.deepEqual(snap(ring, start), before);
  ring.feed(bytes("h"));
  assert.equal(ring.modes.bracketed_paste.value.enabled, true);
});

test("snapshots and handoff results cannot mutate retained state", () => {
  const ring = new SessionRing(opts);
  ring.feed(bytes("\x1b[>3"));
  const { units } = ring.feedByte(117);
  const s = snap(ring);
  units[0].after.keyboard.main_stack.entries.push(4);
  s.keyboard_at_end.main_stack.entries.length = 0;
  s.modes_at_start.cursor_visible.value.enabled = false;
  assert.deepEqual(ring.keyboard.main_stack.entries, [3]);
  assert.equal(snap(ring).modes_at_start.cursor_visible.value.enabled, true);
});

test("evicted string content is never replayed without a proven boundary", () => {
  const ring = new SessionRing({
    ...opts,
    detached_limits: { ring_capacity_bytes: 4, max_checkpoints: 1 },
  });
  ring.feed(bytes("\x1b]0;" + "a".repeat(16384)));
  assert.equal(snap(ring).continuity, "resync_required");
  ring.feed(bytes("\x07abc"));
  assert.deepEqual(snap(ring).replay_bytes, bytes("abc"));
  ring.markGap();
  assert.equal(snap(ring).replay_bytes.length, 0);
  assert.equal(ring.modes.cursor_visible.value.status, "unknown");
});

test("same-position resize replaces, lost resize history requires repaint", () => {
  const ring = new SessionRing({
    ...opts,
    detached_limits: { max_resizes: 1 },
  });
  ring.resize(120, 40);
  ring.resize(80, 24);
  ring.feed(bytes("ABC"));
  assert.deepEqual(snap(ring).replay_bytes, bytes("ABC"));
  ring.resize(80, 24);
  assert.deepEqual(snap(ring).repaint_reasons, ["size_mismatch"]);
  assert.deepEqual(snap(ring, 1n).replay_bytes, bytes("BC"));
});

test("lookahead identifies the real high-water mark during pending input", () => {
  const ring = new SessionRing(opts);
  ring.feed(Uint8Array.of(0xe2, 0x82, 0xc2));
  const s = snap(ring);
  assert.equal(s.pending_suffix_start, 2n);
  assert.deepEqual(s.discarded_ranges, [
    { start: 0n, end: 2n, reason: "invalid_utf8" },
  ]);
  assert.deepEqual(s.replay_bytes, bytes("�"));
});

test("live handoff reports both lookahead units with bounded output", () => {
  const ring = new SessionRing(opts);
  assert.equal("units" in ring.feed(new Uint8Array(20000).fill(65)), false);
  ring.feed(Uint8Array.of(0xe2));
  const { units } = ring.feedByte(65);
  assert.deepEqual(
    units.map((u) => u.token.type),
    ["diagnostic", "text"],
  );
  assert.throws(() => ring.feedByte(256), RangeError);
});

test("each detached component validates its own limits", () => {
  for (const detached_limits of [
    { max_keyboard_stack_depth: 0 },
    { max_keyboard_stack_depth: 65 },
    { max_title_bytes: 4097 },
    { max_viewers: 0 },
    { max_inbound_paste_bytes: 16777217 },
  ]) {
    assert.throws(() => new SessionRing({ ...opts, detached_limits }), {
      code: "invalid_limits",
    });
    assert.throws(() => new InboundSplitter({ detached_limits }), {
      code: "invalid_limits",
    });
    assert.throws(() => new TitleCoalescer(detached_limits), {
      code: "invalid_limits",
    });
  }
});

test("unknown or dirty private mode slots repaint without losing clean siblings", () => {
  for (const parameters of ["1005", "25;1005", "25;2004:1", "25;", ""]) {
    const ring = new SessionRing(opts);
    const raw = bytes("\x1b[?" + parameters + "l");
    ring.feed(raw.subarray(0, -1));
    const attach = snap(ring).attach_offset;
    const [unit] = ring.feedByte(108).units;
    const view = snap(ring);
    const handoff = filterLiveHandoff(unit, raw, attach);
    assert.deepEqual(view.reason_counts, { suppressed_control: 1 });
    assert.equal(handoff.discarded_range.reason, "suppressed_control");
    for (const result of [view, handoff]) {
      assert.deepEqual(result.repaint_reasons, ["unsupported_state_change"]);
      assert.deepEqual(
        result.reconciliation_bytes,
        bytes(parameters.startsWith("25;") ? "\x1b[?25l" : ""),
      );
    }
  }
});

test("mixed alternate screen activation keeps canonical repaint order", () => {
  const ring = new SessionRing(opts);
  const raw = bytes("\x1b[?1049;1005h");
  ring.feed(raw.subarray(0, -1));
  const attach = snap(ring).attach_offset;
  const [unit] = ring.feedByte(104).units;
  for (const result of [snap(ring), filterLiveHandoff(unit, raw, attach)]) {
    assert.deepEqual(result.repaint_reasons, [
      "alternate_screen",
      "unsupported_state_change",
    ]);
    assert.deepEqual(result.reconciliation_bytes, bytes("\x1b[?1049h"));
  }
});
