// SPDX-License-Identifier: MIT OR Apache-2.0

import assert from "node:assert/strict";
import test from "node:test";
import { assessPaste, preparePaste } from "../dist/paste.js";

const unbracketed = { bracketed_paste: { status: "known", enabled: false } };
const bracketed = { bracketed_paste: { status: "known", enabled: true } };

test("paste preserves line and source byte semantics", () => {
  const assessment = assessPaste(
    new Uint8Array([0x61, 0x0d, 0x0a, 0x62, 0x0d, 0x63, 0x0a]),
    {},
    bracketed,
  );
  assert.equal(assessment.decision, "allow");
  assert.deepEqual(assessment.reasons, ["multiline_bracketed"]);
  assert.deepEqual(
    assessment.affected_ranges.map((range) => [range.start, range.end]),
    [
      [1n, 3n],
      [4n, 5n],
      [6n, 7n],
    ],
  );
  assert.equal(assessment.line_count, 3);
});

test("paste uses current framing when preparing", () => {
  const bytes = new TextEncoder().encode("a\nb");
  const prepared = preparePaste(bytes, {}, bracketed, null);
  assert.ok(prepared.plan);
  assert.deepEqual(
    [...prepared.plan.bytes],
    [...new TextEncoder().encode("\x1b[200~a\nb\x1b[201~")],
  );
  const stale = preparePaste(bytes, {}, unbracketed, {
    expected_decision: "allow",
    expected_framing: "bracketed",
    expected_reasons: ["multiline_bracketed"],
  });
  assert.equal(stale.code, "mode_changed");
});

test("paste classifies bidi and invisible scalars by their UTF-8 byte spans", () => {
  const assessment = assessPaste(
    new Uint8Array([0x61, 0xe2, 0x80, 0xae, 0xe2, 0x80, 0x8b]),
    {},
    unbracketed,
  );
  assert.equal(assessment.decision, "confirm");
  assert.deepEqual(assessment.reasons, [
    "bidi_override",
    "invisible_format_char",
  ]);
  assert.deepEqual(
    assessment.affected_ranges.map((range) => [
      range.start,
      range.end,
      range.reason,
    ]),
    [
      [1n, 4n, "bidi_override"],
      [4n, 7n, "invisible_format_char"],
    ],
  );
});

test("paste does not mistake a non-CSI escape sequence for bracketed paste", () => {
  const assessment = assessPaste(
    new Uint8Array([0x1b, 0x58, 0x32, 0x30, 0x30, 0x7e]),
    {},
    unbracketed,
  );
  assert.equal(assessment.decision, "reject");
  assert.deepEqual(assessment.reasons, ["forbidden_c0_control"]);
  assert.deepEqual(
    assessment.affected_ranges.map((range) => [
      range.start,
      range.end,
      range.reason,
    ]),
    [[0n, 1n, "forbidden_c0_control"]],
  );
});

test("the plan and the assessed bytes are independent snapshots", () => {
  const bytes = new TextEncoder().encode("hello");
  const result = preparePaste(bytes, {}, unbracketed);
  bytes.fill(0);
  assert.equal(
    new TextDecoder().decode(result.assessment.proposed_content),
    "hello",
  );
  result.assessment.proposed_content.fill(0);
  assert.equal(new TextDecoder().decode(result.plan.bytes), "hello");
});
