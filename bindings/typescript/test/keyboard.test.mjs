// SPDX-License-Identifier: MIT OR Apache-2.0
import assert from "node:assert/strict";
import test from "node:test";
import {
  initialKeyboard,
  reconcile,
  updateKeyboard,
} from "../dist/keyboard.js";
import { initialModes } from "../dist/modes.js";

const csi = (
  private_marker,
  params,
  final_byte,
  offset = 0n,
  intermediates_hex = "",
) => ({
  type: "csi",
  range: [offset, offset + 1n],
  private_marker,
  params: params.map((value) => ({ value, subparams: [] })),
  intermediates_hex,
  final_byte,
  had_embedded_c0_or_del: false,
});
const esc = (final_byte, offset = 0n) => ({
  type: "esc",
  range: [offset, offset + 1n],
  final_byte,
  intermediates_hex: "",
  had_embedded_c0_or_del: false,
});
const hex = (bytes) => Buffer.from(bytes).toString("hex");

test("tracks push, modify, and pop on the main screen", () => {
  const modes = initialModes(true),
    keyboard = initialKeyboard(true);
  assert.equal(updateKeyboard(keyboard, modes, csi(0x3e, [5], 0x75), 2), true);
  assert.equal(
    updateKeyboard(keyboard, modes, csi(0x3d, [3, 2], 0x75, 5n), 2),
    true,
  );
  assert.deepEqual(keyboard.main_stack.entries, [7]);
  assert.equal(
    updateKeyboard(keyboard, modes, csi(0x3c, [1], 0x75, 12n), 2),
    true,
  );
  assert.deepEqual(keyboard.main_stack.entries, []);
});

test("unknown screen invalidates both stacks and reset restores both", () => {
  const modes = initialModes(false),
    keyboard = initialKeyboard(true);
  assert.equal(
    updateKeyboard(keyboard, modes, csi(0x3e, [4], 0x75, 3n), 16),
    true,
  );
  assert.equal(keyboard.main_stack.status, "unknown");
  assert.equal(keyboard.alt_stack.status, "unknown");
  assert.equal(updateKeyboard(keyboard, modes, esc(0x63, 7n), 16), true);
  assert.deepEqual(keyboard.main_stack, {
    status: "known",
    entries: [],
    overflowed: false,
    source_offset: 7n,
  });
});

test("reconciliation emits canonical mode, sync, modifyOtherKeys, and stack order", () => {
  const start = { modes: initialModes(true), keyboard: initialKeyboard(true) };
  const end = { modes: initialModes(true), keyboard: initialKeyboard(true) };
  end.modes.bracketed_paste.value = { status: "known", enabled: true };
  end.modes.sync_output.value = { status: "known", enabled: true };
  end.keyboard.modify_other_keys.value = { status: "known", level: 2 };
  end.keyboard.main_stack.entries = [3, 7];
  const result = reconcile(start, end);
  assert.equal(
    hex(result.bytes),
    "1b5b3f32303034681b5b3f323032366c1b5b3e343b326d1b5b3c3634751b5b3e33751b5b3e3775",
  );
  assert.equal(result.unsupported, false);
});

test("overflowed and unknown end stacks request repaint", () => {
  const start = { modes: initialModes(true), keyboard: initialKeyboard(true) };
  const end = { modes: initialModes(true), keyboard: initialKeyboard(true) };
  end.keyboard.main_stack = {
    status: "known",
    entries: [2],
    overflowed: true,
    source_offset: 1n,
  };
  assert.deepEqual(reconcile(start, end), {
    bytes: new Uint8Array(),
    unsupported: true,
  });
});
