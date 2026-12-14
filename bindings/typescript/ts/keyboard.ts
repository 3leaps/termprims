// SPDX-License-Identifier: MIT OR Apache-2.0
import type { Csi, Esc, TriState } from "./model.js";
import type { Modes } from "./modes.js";

export type KeyboardStack =
  | {
      status: "known";
      entries: number[];
      overflowed: boolean;
      source_offset: bigint | null;
    }
  | { status: "unknown"; source_offset: bigint | null };

export interface Keyboard {
  main_stack: KeyboardStack;
  alt_stack: KeyboardStack;
  modify_other_keys: {
    value: { status: "known"; level: 0 | 1 | 2 } | { status: "unknown" };
    source_offset: bigint | null;
  };
}

const modeParams: readonly [keyof Modes, number][] = [
  ["bracketed_paste", 2004],
  ["alternate_screen", 1049],
  ["cursor_visible", 25],
  ["focus_reporting", 1004],
  ["mouse_x10_normal", 1000],
  ["mouse_button_event", 1002],
  ["mouse_any_event", 1003],
  ["mouse_sgr", 1006],
];

function knownStack(source_offset: bigint | null): KeyboardStack {
  return { status: "known", entries: [], overflowed: false, source_offset };
}

function unknownStack(source_offset: bigint | null): KeyboardStack {
  return { status: "unknown", source_offset };
}

function isCleanParams(event: Csi): boolean {
  return (
    event.intermediates_hex === "" &&
    event.params.every((p) => p.subparams.length === 0)
  );
}

function stackEqual(a: KeyboardStack, b: KeyboardStack): boolean {
  if (a.status !== b.status) return false;
  if (a.status === "unknown" || b.status === "unknown") return true;
  return (
    a.overflowed === b.overflowed &&
    a.entries.length === b.entries.length &&
    a.entries.every((value, index) => value === b.entries[index])
  );
}

function triEqual(a: TriState, b: TriState): boolean {
  return (
    a.status === b.status &&
    (a.status === "unknown" ||
      a.enabled === (b as { enabled: boolean }).enabled)
  );
}

function keyboardLevelEqual(
  a: Keyboard["modify_other_keys"]["value"],
  b: Keyboard["modify_other_keys"]["value"],
): boolean {
  return (
    a.status === b.status &&
    (a.status === "unknown" || a.level === (b as { level: number }).level)
  );
}

function csi(bytes: string): number[] {
  return Array.from(bytes, (character) => character.charCodeAt(0));
}

function activeKey(modes: Modes): "main_stack" | "alt_stack" | null {
  const mode = modes.alternate_screen.value;
  if (mode.status === "unknown") return null;
  return mode.enabled ? "alt_stack" : "main_stack";
}

function resetStack(
  keyboard: Keyboard,
  key: "main_stack" | "alt_stack",
  offset: bigint,
): void {
  keyboard[key] = knownStack(offset);
}

/** Creates the Slice 2 keyboard state for a fresh terminal or late attach. */
export function initialKeyboard(
  fresh: boolean,
  source_offset: bigint | null = null,
): Keyboard {
  return {
    main_stack: fresh ? knownStack(source_offset) : unknownStack(source_offset),
    alt_stack: fresh ? knownStack(source_offset) : unknownStack(source_offset),
    modify_other_keys: fresh
      ? { value: { status: "known", level: 0 }, source_offset }
      : { value: { status: "unknown" }, source_offset },
  };
}

/** Applies a clean Slice 2 keyboard sequence. `modes` are the pre-token modes. */
export function updateKeyboard(
  keyboard: Keyboard,
  modes: Modes,
  token: Esc | Csi,
  depth: number,
): boolean {
  if (token.had_embedded_c0_or_del) return false;
  const offset = token.range[0];
  if (token.type === "esc") {
    if (token.intermediates_hex !== "" || token.final_byte !== 0x63)
      return false;
    keyboard.main_stack = knownStack(offset);
    keyboard.alt_stack = knownStack(offset);
    keyboard.modify_other_keys = {
      value: { status: "known", level: 0 },
      source_offset: offset,
    };
    return true;
  }
  if (
    token.intermediates_hex === "21" &&
    token.private_marker === null &&
    token.final_byte === 0x70 &&
    token.params.length === 0
  ) {
    const active = activeKey(modes);
    if (active === null) {
      keyboard.main_stack = knownStack(offset);
      keyboard.alt_stack = knownStack(offset);
    } else resetStack(keyboard, active, offset);
    keyboard.modify_other_keys = {
      value: { status: "known", level: 0 },
      source_offset: offset,
    };
    return true;
  }
  if (!isCleanParams(token)) return false;
  const params = token.params.map((param) => param.value);
  if (
    token.private_marker === 0x3e &&
    token.final_byte === 0x6d &&
    (params.length === 1 || params.length === 2) &&
    params[0] === 4 &&
    (params.length === 1 ||
      params[1] === 0 ||
      params[1] === 1 ||
      params[1] === 2)
  ) {
    keyboard.modify_other_keys = {
      value: { status: "known", level: (params[1] ?? 0) as 0 | 1 | 2 },
      source_offset: offset,
    };
    return true;
  }
  if (token.final_byte !== 0x75 || params.some((param) => param === null))
    return false;
  const valid = (count: number, maximum: number) =>
    params.length <= maximum && params.length >= count;
  let command: "push" | "pop" | "set" | null = null;
  let first = 0;
  let second = 1;
  if (
    token.private_marker === 0x3e &&
    valid(0, 1) &&
    (params.length === 0 || (params[0] as number) <= 31)
  ) {
    command = "push";
    first = (params[0] ?? 0) as number;
  }
  if (token.private_marker === 0x3c && valid(0, 1)) {
    command = "pop";
    first = ((params[0] ?? 1) as number) || 1;
  }
  if (
    token.private_marker === 0x3d &&
    valid(1, 2) &&
    (params[0] as number) <= 31 &&
    (params.length === 1 ||
      params[1] === 1 ||
      params[1] === 2 ||
      params[1] === 3)
  ) {
    command = "set";
    first = params[0] as number;
    second = (params[1] ?? 1) as number;
  }
  if (command === null) return false;
  const active = activeKey(modes);
  if (active === null) {
    keyboard.main_stack = unknownStack(offset);
    keyboard.alt_stack = unknownStack(offset);
    return true;
  }
  const stack = keyboard[active];
  if (stack.status === "unknown") return true;
  if (command === "push") {
    if (stack.entries.length === depth) {
      stack.entries.shift();
      stack.overflowed = true;
    }
    stack.entries.push(first);
  } else if (command === "pop") {
    if (first > stack.entries.length && stack.overflowed)
      keyboard[active] = unknownStack(offset);
    else stack.entries.splice(Math.max(0, stack.entries.length - first));
  } else {
    if (stack.entries.length === 0) stack.entries.push(0);
    const index = stack.entries.length - 1;
    const current = stack.entries[index] as number;
    stack.entries[index] =
      second === 1 ? first : second === 2 ? current | first : current & ~first;
  }
  if (keyboard[active].status === "known")
    keyboard[active].source_offset = offset;
  return true;
}

function modeBytes(start: Modes, end: Modes): number[] {
  const result: number[] = [];
  for (const [mode, parameter] of modeParams) {
    const target = end[mode].value;
    if (target.status === "known" && !triEqual(start[mode].value, target))
      result.push(...csi(`\x1b[?${parameter}${target.enabled ? "h" : "l"}`));
  }
  if (
    !triEqual(start.sync_output.value, { status: "known", enabled: false }) ||
    !triEqual(end.sync_output.value, { status: "known", enabled: false })
  )
    result.push(...csi("\x1b[?2026l"));
  return result;
}

/** Reconciles safely observable mode and keyboard state for a reattaching viewer. */
export function reconcile(
  start: { modes: Modes; keyboard: Keyboard },
  end: { modes: Modes; keyboard: Keyboard },
): { bytes: Uint8Array; unsupported: boolean } {
  const output = modeBytes(start.modes, end.modes);
  let unsupported = false;
  const endMok = end.keyboard.modify_other_keys.value;
  if (
    endMok.status === "known" &&
    !keyboardLevelEqual(start.keyboard.modify_other_keys.value, endMok)
  )
    output.push(...csi(`\x1b[>4;${endMok.level}m`));
  const active = activeKey(end.modes);
  if (active === null) {
    unsupported =
      !stackEqual(start.keyboard.main_stack, end.keyboard.main_stack) ||
      !stackEqual(start.keyboard.alt_stack, end.keyboard.alt_stack);
  } else {
    const before = start.keyboard[active];
    const after = end.keyboard[active];
    if (!stackEqual(before, after)) {
      if (after.status === "known" && !after.overflowed) {
        output.push(...csi("\x1b[<64u"));
        for (const flags of after.entries)
          output.push(...csi(`\x1b[>${flags}u`));
      } else unsupported = true;
    }
  }
  return { bytes: Uint8Array.from(output), unsupported };
}
